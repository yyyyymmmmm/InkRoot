part of 'app_provider.dart';

/// Note create/update/delete domain of AppProvider.
///
/// Split out of the AppProvider god class as an extension part file:
/// same library, so private state access and notifyListeners timing
/// are unchanged and every existing call site keeps working.
extension AppProviderNotesCrud on AppProvider {
  Future<Note> createNote(
    String content, {
    DateTime? createdAt,
    DateTime? updatedAt,
  }) async {
    debugPrint('AppProvider: 开始创建笔记');
    try {
      // 提取标签
      final tags = extractTags(content);
      debugPrint('AppProvider: 提取标签: $tags');

      // 时间戳（如果未提供则使用当前时间）
      final now = DateTime.now();
      final noteCreatedAt = createdAt ?? now;
      final noteUpdatedAt = updatedAt ?? now;

      // 创建笔记对象
      final note = Note(
        id: const Uuid().v4(),
        content: content,
        tags: tags,
        createdAt: noteCreatedAt,
        updatedAt: noteUpdatedAt,
      );

      // 本地优先保存。在线发布由后台同步完成，避免弱网阻塞记录动作。
      debugPrint('AppProvider: 本地优先保存');
      await _databaseService.saveNote(note);

      // 添加到内存列表
      _notes.insert(0, note); // 添加到列表顶部而不是末尾

      // 🔧 修复：处理引用关系
      await _processNoteReferences(note);

      // 确保置顶笔记仍在最前面
      _applyCurrentSort();

      notifyListeners();
      _scheduleWidgetSnapshotUpdate(delay: Duration.zero);

      // 🚀 自动同步到 Notion（异步执行，不阻塞UI）
      unawaited(_autoSyncToNotion());

      if (!_appConfig.isLocalMode && isLoggedIn && _memosApiService != null) {
        unawaited(
          Future.microtask(() async {
            try {
              await syncNotesWithServer();
            } on Object catch (e) {
              debugPrint('AppProvider: 后台同步新笔记失败: $e');
            }
          }),
        );
      }

      return note;
    } on Object catch (e) {
      debugPrint('AppProvider: 创建笔记失败: $e');
      throw Exception('创建笔记失败: $e');
    }
  }

  // 应用当前排序规则
  void _applyCurrentSort() {
    final currentOrder = _getCurrentSortOrder();
    sortNotes(currentOrder);
  }

  // 更新笔记
  Future<bool> updateNote(Note note, String newContent) async {
    debugPrint('AppProvider: 开始更新笔记 ID: ${note.id}');
    try {
      // 更新内容
      debugPrint('AppProvider: 创建更新后的笔记对象');
      final updatedNote = note.copyWith(
        content: newContent,
        updatedAt: DateTime.now(), // 自动更新为当前时间
        isSynced: false,
      );

      debugPrint(
        'AppProvider: updatedAt - 原始: ${note.updatedAt}, 新: ${updatedNote.updatedAt}',
      );

      // 提取标签
      debugPrint('AppProvider: 提取标签');
      final tags = extractTags(newContent);
      debugPrint('AppProvider: 提取到的标签: ${tags.join(', ')}');
      final noteWithTags = updatedNote.copyWith(tags: tags);

      // 更新本地数据库
      debugPrint('AppProvider: 更新本地数据库');
      await _databaseService.updateNote(noteWithTags);

      // ✅ 立即更新内存中的笔记（包含批注）
      final memIndex = _notes.indexWhere((n) => n.id == note.id);
      if (memIndex != -1) {
        _notes[memIndex] = noteWithTags;
      }

      // 如果是在线模式且已登录，尝试同步到服务器
      if (!_appConfig.isLocalMode && isLoggedIn && _memosApiService != null) {
        try {
          debugPrint('AppProvider: 尝试同步到服务器，笔记ID: ${noteWithTags.id}');
          final uploadableNote = await _prepareNoteForMemosUpload(noteWithTags);

          // 使用Memos API更新笔记
          final serverNote = await _memosApiService!.updateMemo(
            uploadableNote.id,
            content: uploadableNote.content,
            visibility: uploadableNote.visibility,
          );

          // 检查返回的笔记ID是否与原笔记ID不同
          if (serverNote.id != uploadableNote.id) {
            debugPrint(
              'AppProvider: 服务器返回了新的笔记ID: ${serverNote.id}，原ID: ${uploadableNote.id}',
            );
            // 删除本地旧笔记
            await _databaseService.deleteNote(uploadableNote.id);

            // 保存新笔记
            final newSyncedNote =
                _mergeServerNoteWithLocalState(serverNote, uploadableNote);
            await _databaseService.saveNote(newSyncedNote);

            // 更新内存中的列表 - 删除旧笔记
            _notes.removeWhere((n) => n.id == uploadableNote.id);
            // 添加新笔记
            _notes.insert(0, newSyncedNote); // 添加到列表顶部

            _applyCurrentSort();
            notifyListeners();
            _scheduleWidgetSnapshotUpdate(delay: Duration.zero);
            debugPrint('AppProvider: 笔记已作为新笔记保存（ID已更改）');
            return true;
          }

          debugPrint('AppProvider: 服务器同步成功，更新同步状态');

          // 🔧 重要修复：保护本地引用关系和批注数据
          // 获取当前内存中的笔记（包含本地引用关系和批注）
          final index = _notes.indexWhere((n) => n.id == note.id);
          var existingRelations = <Map<String, dynamic>>[];
          var existingAnnotations = <Annotation>[]; // ✅ 保护批注

          if (index != -1) {
            existingRelations = _notes[index].relations;
            existingAnnotations = _notes[index].annotations; // ✅ 保护批注
          }

          final syncedNote = _mergeServerNoteWithLocalState(
            serverNote,
            uploadableNote.copyWith(
              tags: tags,
              relations: existingRelations,
              annotations: existingAnnotations,
            ),
          );
          await _databaseService.updateNote(syncedNote);

          // 更新内存中的列表
          if (index != -1) {
            debugPrint('AppProvider: 更新内存中的笔记（保留本地引用关系）');
            _notes[index] = syncedNote;
          }

          // 处理引用关系
          await _processNoteReferences(syncedNote);

          // 应用当前排序并通知UI更新
          _applyCurrentSort();
          notifyListeners();
          _scheduleWidgetSnapshotUpdate(delay: Duration.zero);

          debugPrint('AppProvider: 笔记更新完成（已同步到服务器）');
          return true;
        } on Object catch (e) {
          debugPrint('AppProvider: 同步到服务器失败: $e');
          // 如果同步失败，保持本地更新
          final index = _notes.indexWhere((n) => n.id == note.id);
          if (index != -1) {
            _notes[index] = noteWithTags;
          }

          // 即使服务器同步失败，也要处理引用关系
          await _processNoteReferences(noteWithTags);

          _applyCurrentSort();
          notifyListeners();
          _scheduleWidgetSnapshotUpdate(delay: Duration.zero);
          debugPrint('AppProvider: 笔记更新完成（仅本地更新）');

          // 🚀 自动同步到 Notion（异步执行，不阻塞UI）
          unawaited(_autoSyncToNotion());

          return true;
        }
      } else {
        // 本地模式直接更新内存中的列表
        debugPrint('AppProvider: 本地模式更新');
        final index = _notes.indexWhere((n) => n.id == note.id);
        if (index != -1) {
          debugPrint('AppProvider: 找到笔记在列表中的位置: $index');
          debugPrint('AppProvider: 更新前的updatedAt: ${_notes[index].updatedAt}');
          _notes[index] = noteWithTags;
          debugPrint('AppProvider: 更新后的updatedAt: ${_notes[index].updatedAt}');
        } else {
          debugPrint('AppProvider: ⚠️ 在内存列表中找不到笔记！');
        }

        // 本地模式也要处理引用关系
        await _processNoteReferences(noteWithTags);

        _applyCurrentSort();
        debugPrint('AppProvider: 调用notifyListeners()');
        notifyListeners();
        _scheduleWidgetSnapshotUpdate(delay: Duration.zero);
        debugPrint('AppProvider: 笔记本地更新完成');

        // 🚀 自动同步到 Notion（异步执行，不阻塞UI）
        unawaited(_autoSyncToNotion());

        return true;
      }
    } on Object catch (e) {
      debugPrint('AppProvider: 更新笔记失败: $e');
      return false;
    }
  }

  // 🕐 仅更新本地笔记（不同步到服务器）
  // 用于修改时间等纯本地操作
  Future<bool> updateNoteLocally(Note note) async {
    try {
      debugPrint('AppProvider: 开始本地更新笔记 ID: ${note.id}');

      // 更新本地数据库
      await _databaseService.updateNote(note);
      debugPrint('AppProvider: 本地数据库更新完成');

      // 更新内存中的笔记
      final index = _notes.indexWhere((n) => n.id == note.id);
      if (index != -1) {
        _notes[index] = note;
        debugPrint('AppProvider: 内存更新完成，位置: $index');
      } else {
        debugPrint('AppProvider: ⚠️ 在内存列表中找不到笔记！');
      }

      // 应用排序并通知UI更新
      _applyCurrentSort();
      notifyListeners();
      _scheduleWidgetSnapshotUpdate(delay: Duration.zero);
      debugPrint('AppProvider: 本地更新完成');

      return true;
    } on Object catch (e) {
      debugPrint('AppProvider: 本地更新笔记失败: $e');
      return false;
    }
  }

  Future<Note?> setNoteVisibility(Note note, String visibility) async {
    final normalizedVisibility = visibility.toUpperCase();
    try {
      final uploadableNote = await _prepareNoteForMemosUpload(note);
      final optimisticNote = uploadableNote.copyWith(
        visibility: normalizedVisibility,
        isSynced: false,
      );
      await _databaseService.updateNote(optimisticNote);

      final index = _notes.indexWhere((n) => n.id == note.id);
      if (index != -1) {
        _notes[index] = optimisticNote;
        notifyListeners();
        _scheduleWidgetSnapshotUpdate(delay: Duration.zero);
      }

      if (_appConfig.isLocalMode || !isLoggedIn || _memosApiService == null) {
        return optimisticNote;
      }

      final serverNote = await _memosApiService!.updateMemoVisibility(
        optimisticNote.id,
        content: optimisticNote.content,
        visibility: normalizedVisibility,
      );
      final syncedNote = _mergeServerNoteWithLocalState(
        serverNote,
        optimisticNote,
      ).copyWith(visibility: normalizedVisibility);

      if (syncedNote.id != optimisticNote.id) {
        await _updateReferenceIdsAfterSync(optimisticNote.id, syncedNote.id);
        await _databaseService.deleteNote(optimisticNote.id);
        await _databaseService.saveNote(syncedNote);
        _notes.removeWhere((n) => n.id == optimisticNote.id);
        _notes.insert(0, syncedNote);
        _applyCurrentSort();
        notifyListeners();
        _scheduleWidgetSnapshotUpdate(delay: Duration.zero);
        return syncedNote;
      }

      await _databaseService.updateNote(syncedNote);
      final syncedIndex = _notes.indexWhere((n) => n.id == optimisticNote.id);
      if (syncedIndex != -1) {
        _notes[syncedIndex] = syncedNote;
        notifyListeners();
        _scheduleWidgetSnapshotUpdate(delay: Duration.zero);
      }
      return syncedNote;
    } on Object catch (e) {
      debugPrint('AppProvider: 更新笔记可见性失败: $e');
      return null;
    }
  }

  // 🏷️ 更新笔记标签（用于标签管理操作）
  Future<bool> updateNoteTags(String noteId, List<String> newTags) async {
    try {
      final index = _notes.indexWhere((note) => note.id == noteId);
      if (index == -1) {
        debugPrint('AppProvider: 笔记不存在: $noteId');
        return false;
      }

      final note = _notes[index];
      final updatedNote = note.copyWith(
        tags: newTags,
        updatedAt: DateTime.now(),
        isSynced: false,
      );

      // 更新本地数据库
      await _databaseService.updateNote(updatedNote);

      // 更新内存
      _notes[index] = updatedNote;

      // 如果是在线模式且已登录，尝试同步到服务器
      if (!_appConfig.isLocalMode && isLoggedIn && _memosApiService != null) {
        try {
          await _syncUnsyncedNotesSnapshot([updatedNote]);
        } on Object catch (e) {
          debugPrint('AppProvider: 同步标签到服务器失败: $e');
        }
      }

      notifyListeners();
      _scheduleWidgetSnapshotUpdate(delay: Duration.zero);
      return true;
    } on Object catch (e) {
      debugPrint('AppProvider: 更新笔记标签失败: $e');
      return false;
    }
  }

  // 🚀 乐观删除：立即更新UI，后台异步执行删除操作
  // 删除笔记（本地和服务器） - 使用乐观更新策略
  Future<bool> deleteNote(String id, {bool showSnackBar = false}) async {
    try {
      final deletedIndex = _notes.indexWhere((note) => note.id == id);
      final deletedNote = deletedIndex == -1
          ? await _databaseService.getNoteById(id)
          : _notes[deletedIndex];

      if (deletedNote == null) {
        debugPrint('AppProvider: 笔记不存在: $id');
        return false;
      }

      // 保存删除的笔记和位置，用于撤销
      _lastDeletedNote = deletedNote;
      _lastDeletedIndex = deletedIndex;
      _pendingDeleteIds.add(id);

      // 立即从列表和本地库中隔离，避免刷新/搜索在撤销窗口内把它带回来。
      if (deletedIndex != -1) {
        _notes.removeAt(deletedIndex);
      } else {
        _notes.removeWhere((note) => note.id == id);
      }
      await _databaseService.deleteNote(id);
      await _cleanupReferencesForDeletedNote(id);
      notifyListeners(); // ⚡ UI立即刷新
      _scheduleWidgetSnapshotUpdate(delay: Duration.zero);

      debugPrint('AppProvider: ⚡ UI已更新（笔记已从列表移除）');

      // 2. 等撤销窗口结束后再提交远端删除；撤销时会把本地记录恢复回来。
      _pendingDeleteCommitTimer?.cancel();
      _pendingDeleteCommitTimer = Timer(AppProvider.deleteUndoWindow, () {
        _pendingDeleteCommitTimer = null;
        if (_lastDeletedNote?.id == id) {
          _lastDeletedNote = null;
          _lastDeletedIndex = null;
        }
        unawaited(_performBackgroundDelete(id));
      });

      return true;
    } on Object catch (e) {
      debugPrint('AppProvider: 删除笔记失败: $e');
      return false;
    }
  }

  // 🔄 后台执行删除操作（大厂级批量处理）
  Future<void> _performBackgroundDelete(String id) async {
    // 添加到删除队列
    _deleteQueue.add(id);

    // 取消之前的定时器
    _deleteDebounceTimer?.cancel();

    // 设置新的定时器：500ms内的删除请求会被合并
    _deleteDebounceTimer = Timer(AppProvider._deleteBatchDelay, () {
      if (!_isProcessingDelete) {
        _processDeleteQueue();
      }
    });
  }

  // 📦 处理删除队列（大厂级批量删除，智能协调）
  Future<void> _processDeleteQueue() async {
    if (_isProcessingDelete || _deleteQueue.isEmpty) {
      return;
    }

    _isProcessingDelete = true;

    // 1. 🔒 暂停自动同步，避免冲突
    final wasSyncing = _syncTimer?.isActive ?? false;
    _syncTimer?.cancel();

    // 2. 📦 批量处理本地数据库（一次性事务）
    try {
      final idsToDelete = List<String>.from(_deleteQueue);
      _deleteQueue.clear();

      // 批量删除本地数据
      for (final id in idsToDelete) {
        if (_notes.any((note) => note.id == id)) {
          continue;
        }
        try {
          await _databaseService.deleteNote(id);
          await _cleanupReferencesForDeletedNote(id);
        } on Object {
          // 单个失败不影响其他
        }
      }

      // 3. 🌐 批量同步到服务器（并发请求）
      if (!_appConfig.isLocalMode && isLoggedIn && _memosApiService != null) {
        final deleteFutures = idsToDelete.map((id) async {
          try {
            await _memosApiService!.deleteMemo(id);
          } on Object {
            // 服务器删除失败不影响用户体验
          }
        });

        // 并发执行，但有超时保护
        await Future.wait(deleteFutures).timeout(
          const Duration(seconds: 10),
          onTimeout: () => [],
        );
      }
      _pendingDeleteIds.removeAll(idsToDelete);
    } on Object {
      // 批量处理失败，记录但不影响UI
    }

    // 4. ✅ 恢复自动同步
    if (wasSyncing) {
      startAutoSync();
    }

    _isProcessingDelete = false;

    // 5. 如果队列中又有新的删除请求，继续处理
    if (_deleteQueue.isNotEmpty) {
      await Future.delayed(const Duration(milliseconds: 200));
      unawaited(_processDeleteQueue());
    }
  }

  // 🔙 撤销删除笔记
  Future<bool> restoreNote() async {
    if (_lastDeletedNote == null || _lastDeletedIndex == null) {
      debugPrint('AppProvider: 没有可撤销的删除操作');
      return false;
    }

    try {
      debugPrint('AppProvider: 🔙 开始撤销删除笔记 ID: ${_lastDeletedNote!.id}');
      _pendingDeleteCommitTimer?.cancel();
      _pendingDeleteCommitTimer = null;
      _deleteQueue.remove(_lastDeletedNote!.id);
      _pendingDeleteIds.remove(_lastDeletedNote!.id);

      // 1. 恢复到内存列表。搜索结果删除的笔记可能不在当前分页内，默认恢复到顶部。
      final restoreIndex = _lastDeletedIndex! < 0
          ? 0
          : _lastDeletedIndex!.clamp(0, _notes.length);
      _notes.insert(restoreIndex, _lastDeletedNote!);
      notifyListeners(); // ⚡ UI立即刷新
      _scheduleWidgetSnapshotUpdate(delay: Duration.zero);

      debugPrint('AppProvider: ⚡ UI已更新（笔记已恢复到列表）');

      // 2. 后台恢复到数据库
      await _databaseService.saveNote(_lastDeletedNote!);

      // 3. 清理临时变量
      _lastDeletedNote = null;
      _lastDeletedIndex = null;

      return true;
    } on Object {
      return false;
    }
  }

  // 仅从本地数据库删除笔记
  Future<bool> deleteNoteLocal(String id) async {
    debugPrint('AppProvider: 从本地数据库删除笔记 ID: $id');
    try {
      // 删除本地数据库中的笔记
      _pendingDeleteIds.remove(id);
      await _databaseService.deleteNote(id);

      // 从内存中的列表删除
      _notes.removeWhere((note) => note.id == id);

      // 🔧 新增：立即清理所有相关的引用关系
      await _cleanupReferencesForDeletedNote(id);

      notifyListeners();
      _scheduleWidgetSnapshotUpdate(delay: Duration.zero);

      return true;
    } on Object catch (e) {
      debugPrint('AppProvider: 从本地删除笔记失败: $e');
      throw Exception('删除本地笔记失败: $e');
    }
  }

  /// 🔧 新增：清理被删除笔记的所有相关引用关系
  Future<void> _cleanupReferencesForDeletedNote(String deletedNoteId) async {
    try {
      var hasChanges = false;

      // 遍历所有剩余笔记，清理指向被删除笔记的引用关系
      for (var i = 0; i < _notes.length; i++) {
        final note = _notes[i];
        final originalRelationsCount = note.relations.length;

        // 过滤掉所有与被删除笔记相关的引用关系
        final cleanedRelations = note.relations.where((relation) {
          final memoId = relation['memoId']?.toString();
          final relatedMemoId = relation['relatedMemoId']?.toString();

          // 删除所有涉及被删除笔记的关系
          return memoId != deletedNoteId && relatedMemoId != deletedNoteId;
        }).toList();

        if (cleanedRelations.length != originalRelationsCount) {
          final updatedNote = note.copyWith(relations: cleanedRelations);
          await _databaseService.updateNote(updatedNote);
          _notes[i] = updatedNote;
          hasChanges = true;

          if (kDebugMode) {
            debugPrint(
              'AppProvider: 清理 ${originalRelationsCount - cleanedRelations.length} 条失效引用',
            );
          }
        }
      }

      if (hasChanges) {}
    } on Object catch (_) {
      // Invalid relation cleanup is non-critical maintenance.
    }
  }

  // 仅从服务器删除笔记
  Future<bool> deleteNoteFromServer(String id) async {
    debugPrint('AppProvider: 从服务器删除笔记 ID: $id');
    try {
      if (!isLoggedIn || _memosApiService == null) {
        debugPrint('AppProvider: 未登录或API服务不可用');
        return false;
      }

      // 从服务器删除
      await _memosApiService!.deleteMemo(id);
      return true;
    } on Object catch (e) {
      debugPrint('AppProvider: 从服务器删除笔记失败: $e');
      throw Exception('从服务器删除笔记失败: $e');
    }
  }

  // NOTE: `fetchNotesFromServer` moved to `app_provider_sync.part.dart`.

  /// 快速从服务器刷新（增量同步）。HomeScreen 下拉刷新依赖这个方法。
  ///
  /// Throws when not logged in or the API service cannot be initialized:
}
