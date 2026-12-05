part of 'app_provider.dart';

/// Note loading, pagination, sorting and tag domain of AppProvider.
///
/// Split out of the AppProvider god class as an extension part file:
/// same library, so private state access and notifyListeners timing
/// are unchanged and every existing call site keeps working.
extension AppProviderNotesLoading on AppProvider {
  Future<void> loadNotesFromLocal({bool reset = false}) async {
    // 🚀 大厂标准：性能监控
    await PerformanceTracker().startTrace(
      'load_notes_from_local',
      attributes: {
        'reset': reset.toString(),
      },
    );
    Log.database.debug('Loading notes from local', data: {'reset': reset});

    try {
      // 🔥 修复：完整加载所有笔记（用于刷新场景，如导入后）
      // 这是刷新操作，需要显示最新的完整数据
      _notes = _excludePendingDeletedNotes(await _databaseService.getNotes());

      // 更新总数统计
      _totalNotesCount = _notes.length;
      // Full load: everything is in memory. Leaving hasMoreData=true here
      // made the home footer spin on "加载中..." forever after refresh.
      _pagingState = paging.applyFullLoadResult();

      // 修复失效的图片路径
      await _fixBrokenImagePaths();

      // 重新提取所有笔记的标签
      _refreshAllNoteTags();

      notifyListeners();
      _scheduleWidgetSnapshotUpdate();

      // 🚀 大厂标准：成功监控
      await PerformanceTracker().stopTrace(
        'load_notes_from_local',
        metrics: {'note_count': _notes.length},
      );
      Log.database
          .info('Notes loaded successfully', data: {'count': _notes.length});
    } on Object catch (e, stackTrace) {
      // 🚀 大厂标准：错误监控
      await PerformanceTracker()
          .stopTrace('load_notes_from_local', success: false);
      Log.database.error(
        'Failed to load notes from local',
        error: e,
        stackTrace: stackTrace,
      );
      await ErrorHandler.captureException(
        e,
        stackTrace: stackTrace,
        context: {
          'operation': 'load_notes_from_local',
          'reset': reset,
        },
      );
      _pagingState = _pagingState.copyWith(
        hasMoreData: false,
        loadMoreState: LoadMoreState.failed,
      );
      notifyListeners();
      rethrow;
    }
  }

  /// 🚀 分页加载初始笔记（性能优化 - 大厂最佳实践）
  /// 三阶段加载：极速首屏 → 预加载 → 后台任务
  Future<void> loadInitialNotes() async {
    try {
      _pagingState = paging.initialNotesPaginationState();

      // 用 COUNT 获取总数，避免全量加载仅用于计数
      _totalNotesCount = await _databaseService.getNotesCount();

      // SQLite 本地读取极快（< 10ms），直接加载完整第一页，无需分步延迟
      final firstPage = _excludePendingDeletedNotes(
        await _databaseService.getNotesPaged(),
      );

      _notes = firstPage;
      _pagingState = paging.applyInitialPageResult(
        state: _pagingState,
        loadedCount: _notes.length,
        totalCount: _totalNotesCount,
      );

      notifyListeners();
      _scheduleWidgetSnapshotUpdate();
      if (kDebugMode) {
        debugPrint(
          'AppProvider: ✅ 本地数据加载完成，已加载 ${_notes.length}/$_totalNotesCount 条笔记',
        );
      }
    } on Object catch (e) {
      if (kDebugMode) {
        debugPrint('AppProvider: 加载初始笔记失败: $e');
      }
      rethrow;
    }
  }

  /// 🚀 大厂标准：加载更多笔记（滚动到底部时调用）
  /// 特性：并发控制 + 细粒度状态 + 性能监控
  Future<void> loadMoreNotes() async {
    // 1️⃣ 并发控制：如果正在加载，返回现有的 Future
    if (_loadMoreCompleter != null && !_loadMoreCompleter!.isCompleted) {
      debugPrint('AppProvider: ⚠️ 检测到并发加载请求，返回现有Future');
      return _loadMoreCompleter!.future;
    }

    // 2️⃣ 状态检查：使用细粒度状态判断
    if (!paging.canStartLoadMore(_pagingState)) {
      debugPrint(
        'AppProvider: ⏸️ 无法加载更多 - 状态: ${_pagingState.loadMoreState.description}, 有更多数据: ${_pagingState.hasMoreData}',
      );
      return;
    }

    // 3️⃣ 创建新的 Completer
    _loadMoreCompleter = Completer<void>();

    // 4️⃣ 开始性能监控
    _loadStopwatch.reset();
    _loadStopwatch.start();
    try {
      // 5️⃣ 更新状态为加载中
      _pagingState = paging.beginLoadMore(_pagingState);
      notifyListeners();
      debugPrint(
        'AppProvider: 📄 开始加载第 ${_pagingState.currentPage} 页笔记... (状态: ${_pagingState.loadMoreState.description})',
      );

      // 6️⃣ 执行数据加载
      final moreNotes = _excludePendingDeletedNotes(
        await _databaseService.getNotesPaged(
          page: _pagingState.currentPage,
        ),
      );

      // 7️⃣ 处理加载结果
      if (moreNotes.isNotEmpty) {
        _notes.addAll(moreNotes);
        debugPrint(
          'AppProvider: ✅ 第 ${_pagingState.currentPage} 页加载完成，本页 ${moreNotes.length} 条，总计 ${_notes.length}/$_totalNotesCount 条',
        );
      }
      _pagingState = paging.applyLoadMoreResult(
        state: _pagingState,
        itemCount: moreNotes.length,
        loadedCount: _notes.length,
        totalCount: _totalNotesCount,
      );
      if (moreNotes.isEmpty) {
        debugPrint(
          'AppProvider: ✅ 所有笔记已加载完成，共 ${_notes.length}/$_totalNotesCount 条',
        );
      }

      // 8️⃣ 停止性能监控
      _loadStopwatch.stop();
      _lastLoadTime = DateTime.now();

      // 9️⃣ 性能埋点上报
      _reportLoadPerformance(
        page: _pagingState.currentPage,
        itemCount: moreNotes.length,
        duration: _loadStopwatch.elapsedMilliseconds,
        success: true,
      );

      notifyListeners();

      // 🔟 完成 Completer
      _loadMoreCompleter!.complete();
    } on Object catch (e, stackTrace) {
      // ❌ 错误处理
      _loadStopwatch.stop();
      _pagingState = paging.applyLoadMoreFailure(_pagingState);

      debugPrint(
        'AppProvider: ❌ 加载第 ${_pagingState.currentPage + 1} 页失败: $e',
      );
      if (kDebugMode) {
        debugPrint('AppProvider: 错误堆栈: $stackTrace');
      }

      // 性能埋点上报（失败）
      _reportLoadPerformance(
        page: _pagingState.currentPage + 1,
        itemCount: 0,
        duration: _loadStopwatch.elapsedMilliseconds,
        success: false,
        error: e.toString(),
      );

      notifyListeners();

      // Complete normally: the failure is in loadMoreState for the UI,
      // and completeError here would be an unhandled async error for
      // the common single-caller path (which already gets the rethrow).
      _loadMoreCompleter!.complete();

      rethrow;
    } finally {
      // 重置状态（如果不是 noMore）
      _pagingState = paging.endLoadAttempt(_pagingState);
    }
  }

  /// 🚀 大厂标准：性能监控埋点上报
  void _reportLoadPerformance({
    required int page,
    required int itemCount,
    required int duration,
    required bool success,
    String? error,
  }) {
    try {
      // 构建埋点数据（友盟需要 Map<String, String>）
      final eventData = {
        'page': page.toString(),
        'item_count': itemCount.toString(),
        'total_loaded': _notes.length.toString(),
        'total_in_db': _totalNotesCount.toString(),
        'duration_ms': duration.toString(),
        'success': success.toString(),
        'has_more': _pagingState.hasMoreData.toString(),
        'state': _pagingState.loadMoreState.description,
      };

      if (error != null) {
        eventData['error'] = error;
      }

      // 友盟埋点上报
      UmengAnalyticsService.onEventWithMap('list_load_more', eventData);

      // 性能告警（加载超过1秒）
      if (duration > 1000) {
        debugPrint('⚠️ [性能告警] 列表加载耗时过长: ${duration}ms');
        UmengAnalyticsService.onEventWithMap('performance_warning', {
          'type': 'list_load_slow',
          'duration_ms': duration.toString(),
          'page': page.toString(),
        });
      }

      // Debug模式下打印详细信息
      if (kDebugMode) {
        debugPrint('📊 [性能监控] 加载第$page页: ${success ? '成功' : '失败'} | '
            '耗时${duration}ms | 本页$itemCount条 | 总计${_notes.length}条');
      }
    } on Object catch (e) {
      // 埋点失败不应该影响主流程
      if (kDebugMode) {
        debugPrint('⚠️ 性能埋点上报失败: $e');
      }
    }
  }

  // 重新提取所有笔记的标签
  void _refreshAllNoteTags() {
    // 开始重新提取所有笔记的标签
    for (var i = 0; i < _notes.length; i++) {
      final note = _notes[i];
      final tags = extractTags(note.content);
      if (note_tags.tagsChanged(oldTags: note.tags, newTags: tags)) {
        debugPrint(
          'AppProvider: 更新笔记 ${note.id} 的标签: ${note.tags.join(',')} -> ${tags.join(',')}',
        );
        _notes[i] = note.copyWith(tags: tags);
        // 不需要await，批量更新标签只更新内存中的标签，不更新数据库
      }
    }
  }

  // 扫描所有笔记并更新标签（包括数据库更新）
  Future<void> refreshAllNoteTagsWithDatabase() async {
    // 开始扫描所有笔记并更新标签
    _setLoading(true);
    try {
      for (var i = 0; i < _notes.length; i++) {
        final note = _notes[i];
        final tags = extractTags(note.content);
        if (note_tags.tagsChanged(oldTags: note.tags, newTags: tags)) {
          debugPrint(
            'AppProvider: 更新笔记 ${note.id} 的标签: ${note.tags.join(',')} -> ${tags.join(',')}',
          );
          final updatedNote = note.copyWith(tags: tags);
          _notes[i] = updatedNote;
          await _databaseService.updateNote(updatedNote);
        }
      }
      notifyListeners();
    } on Object catch (e) {
      debugPrint('AppProvider: 更新所有笔记标签失败: $e');
    } finally {
      _setLoading(false);
    }
  }

  // 修复失效的图片路径
  Future<bool> _fixBrokenImagePaths() async {
    var hasUpdates = false;

    try {
      final appDir = await getApplicationDocumentsDirectory();
      final imagesDir = Directory('${appDir.path}/images');

      if (!await imagesDir.exists()) {
        // 图片目录不存在，无需修复
        return false;
      }

      // 获取当前应用目录中的所有图片文件
      final imageFiles = await imagesDir
          .list()
          .where((entity) => entity is File)
          .cast<File>()
          .toList();
      final imageFileNames =
          imageFiles.map((file) => file.path.split('/').last).toSet();

      // 找到图片文件

      for (var i = 0; i < _notes.length; i++) {
        final note = _notes[i];
        final imageRegex = RegExp(r'!\[图片\]\(file://([^)]+)\)');
        final matches = imageRegex.allMatches(note.content);

        if (matches.isEmpty) {
          continue;
        }

        var updatedContent = note.content;
        var noteUpdated = false;

        for (final match in matches) {
          final fullPath = match.group(1)!;
          final fileName = fullPath.split('/').last;

          // 检查文件是否存在
          final file = File(fullPath);
          if (!await file.exists()) {
            // 文件不存在，尝试在当前应用目录中找到同名文件
            if (imageFileNames.contains(fileName)) {
              final newPath = '${imagesDir.path}/$fileName';
              final newImageMarkdown = '![图片](file://$newPath)';
              updatedContent =
                  updatedContent.replaceAll(match.group(0)!, newImageMarkdown);
              noteUpdated = true;
              // 修复图片路径
            } else {
              // 图片文件不存在
            }
          }
        }

        if (noteUpdated) {
          final updatedNote = note.copyWith(content: updatedContent);
          _notes[i] = updatedNote;
          await _databaseService.updateNote(updatedNote);
          hasUpdates = true;
        }
      }

      if (hasUpdates) {
        // 图片路径修复完成，触发UI刷新
        // 立即触发UI刷新，让修复后的图片显示出来
        notifyListeners();

        // 延迟一点时间后再次刷新，确保图片组件重新加载
        Future.delayed(const Duration(milliseconds: 500), () {
          if (_mounted) {
            notifyListeners();
          }
        });
      }
    } on Object {
      // 修复图片路径失败
    }

    return hasUpdates;
  }

  // 计算笔记内容的哈希值
  String _calculateNoteHash(Note note) {
    final content = utf8.encode(note.content);
    final digest = sha256.convert(content);
    return digest.toString();
  }

  Future<Note> _prepareNoteForMemosUpload(Note note) async {
    if (_resourceService == null) {
      return note;
    }

    final imageRegex = RegExp(r'!\[([^\]]*)\]\((file://[^)]+)\)');
    var updatedContent = note.content;
    var changed = false;

    for (final match in imageRegex.allMatches(note.content).toList()) {
      final fullMatch = match.group(0);
      final alt = match.group(1) ?? '图片';
      final localUri = match.group(2);
      if (fullMatch == null || localUri == null) {
        continue;
      }

      final localPath = localUri.replaceFirst('file://', '');
      final imageFile = File(localPath);
      if (!await imageFile.exists()) {
        debugPrint('AppProvider: 本地图片不存在，暂不上传: $localPath');
        continue;
      }

      final uploadResult = await _resourceService!.uploadImage(imageFile);
      final serverMarkdown = MemosResourceService.generateImageMarkdown(
        uploadResult,
        alt: alt.isEmpty ? '图片' : alt,
      );
      updatedContent = updatedContent.replaceAll(fullMatch, serverMarkdown);
      changed = true;
    }

    if (!changed) {
      return note;
    }

    final updatedNote = note.copyWith(
      content: updatedContent,
      isSynced: false,
    );
    await _databaseService.updateNote(updatedNote);
    final index = _notes.indexWhere((n) => n.id == note.id);
    if (index != -1) {
      _notes[index] = updatedNote;
      notifyListeners();
    }
    return updatedNote;
  }

  bool _isLocalOnlyNoteId(String id) => MemosApiServiceFixed.isLocalMemoId(id);

  List<Note> _excludePendingDeletedNotes(List<Note> notes) {
    if (_pendingDeleteIds.isEmpty) {
      return notes;
    }
    return notes.where((note) => !_pendingDeleteIds.contains(note.id)).toList();
  }

  bool _isVisibleNote(Note note) =>
      note.isNormal && !_pendingDeleteIds.contains(note.id);

  bool _isSearchVisibleNote(Note note) =>
      _isVisibleNote(note) &&
      (note.content.trim().isNotEmpty || note.resourceList.isNotEmpty);

  Future<int> _syncUnsyncedNotesSnapshot(List<Note> notes) async {
    var successCount = 0;
    for (final note in notes) {
      if (_pendingDeleteIds.contains(note.id) ||
          _syncingNoteIds.contains(note.id)) {
        continue;
      }
      _syncingNoteIds.add(note.id);
      try {
        await _syncUnsyncedNoteToMemos(note);
        successCount++;
      } finally {
        _syncingNoteIds.remove(note.id);
      }
    }
    return successCount;
  }

  Note _mergeServerNoteWithLocalState(
    Note serverNote,
    Note localNote, {
    bool preserveLocalTimeline = false,
  }) =>
      sync_merge.mergeServerNoteWithLocalState(
        serverNote,
        localNote,
        preserveLocalTimeline: preserveLocalTimeline,
      );

  Future<Note> _syncUnsyncedNoteToMemos(Note note) async {
    if (_memosApiService == null) {
      throw Exception('Memos API 未初始化');
    }
    if (_pendingDeleteIds.contains(note.id)) {
      return note;
    }

    final uploadableNote = await _prepareNoteForMemosUpload(note);
    if (_pendingDeleteIds.contains(uploadableNote.id)) {
      return uploadableNote;
    }
    final oldId = uploadableNote.id;
    final visibility = uploadableNote.visibility.isNotEmpty
        ? uploadableNote.visibility
        : _appConfig.defaultNoteVisibility;

    final Note serverNote;
    if (_isLocalOnlyNoteId(uploadableNote.id)) {
      serverNote = await _memosApiService!.createMemo(
        content: uploadableNote.content,
        visibility: visibility,
      );
    } else {
      serverNote = await _memosApiService!.updateMemo(
        uploadableNote.id,
        content: uploadableNote.content,
        visibility: visibility,
      );
    }

    final syncedNote = _mergeServerNoteWithLocalState(
      serverNote,
      uploadableNote,
      preserveLocalTimeline: true,
    );
    if (oldId != syncedNote.id) {
      await _updateReferenceIdsAfterSync(oldId, syncedNote.id);
      await _databaseService.deleteNote(oldId);
      _notes.removeWhere((n) => n.id == oldId);
    }

    await _databaseService.saveNote(syncedNote);
    final index = _notes.indexWhere((n) => n.id == syncedNote.id);
    if (index != -1) {
      _notes[index] = syncedNote;
    } else {
      _notes.insert(0, syncedNote);
    }
    return syncedNote;
  }

  // 检测本地是否有数据
  Future<bool> hasLocalData() async {
    final notes = await _databaseService.getNotes();
    return notes.isNotEmpty;
  }

  // 检测云端是否有数据
  Future<bool> hasServerData() async {
    if (!isLoggedIn || _memosApiService == null) {
      return false;
    }

    try {
      final response = await _memosApiService!.getMemos();
      final serverNotes = response['memos'] as List<dynamic>;
      return serverNotes.isNotEmpty;
    } on Object catch (e) {
      debugPrint('检查云端数据失败: $e');
      return false;
    }
  }

  // 更新应用配置

  List<String> extractTags(String content) {
    // 使用统一的标签提取逻辑（与Note.extractTagsFromContent一致）
    return note_tags.extractTags(content);
  }

  // 获取所有标签
  Set<String> getAllTags() {
    final tags = <String>{};
    for (final note in _notes) {
      tags.addAll(note.tags);
    }
    return tags;
  }

  // 排序笔记
  void sortNotes(SortOrder order) {
    _notes.sort(noteComparator(order));
    notifyListeners();
  }

  // 切换笔记的置顶状态
  Future<bool> togglePinStatus(Note note) async {
    try {
      // 切换置顶状态
      final updatedNote = note.copyWith(
        isPinned: !note.isPinned,
        updatedAt: DateTime.now(),
      );

      // 更新本地数据库
      await _databaseService.updateNote(updatedNote);

      // 先立即更新内存中的列表，让UI快速响应
      final index = _notes.indexWhere((n) => n.id == note.id);
      if (index != -1) {
        _notes[index] = updatedNote;
      }

      // 立即通知UI更新
      notifyListeners();

      // 如果是在线模式且已登录，尝试同步到服务器
      if (!_appConfig.isLocalMode && isLoggedIn && _memosApiService != null) {
        try {
          // 🔥 使用专门的 memo_organizer API 来更新置顶状态
          final serverNote = await _memosApiService!.updateMemoOrganizer(
            note.id,
            pinned: updatedNote.isPinned,
          );

          final syncedNote = _mergeServerNoteWithLocalState(
            serverNote,
            updatedNote,
            preserveLocalTimeline: true,
          ).copyWith(isPinned: updatedNote.isPinned);
          await _databaseService.updateNote(syncedNote);

          // 更新内存中的列表为服务器返回的数据
          final serverIndex = _notes.indexWhere((n) => n.id == note.id);
          if (serverIndex != -1) {
            _notes[serverIndex] = syncedNote;
          }

          debugPrint('置顶状态已同步到服务器: ${updatedNote.isPinned}');
        } on Object catch (e) {
          // 如果同步失败，本地状态已经更新，不需要额外处理
          debugPrint('同步置顶状态到服务器失败（正常，本地笔记或网络问题）: $e');
        }
      }

      // 重新排序笔记列表
      final currentOrder = _getCurrentSortOrder();
      sortNotes(currentOrder);

      return true;
    } on Object catch (e) {
      debugPrint('切换置顶状态失败: $e');
      return false;
    }
  }

  // 获取当前的排序方式
  SortOrder _getCurrentSortOrder() => inferCurrentSortOrder(_notes);

  // 切换到本地模式
}
