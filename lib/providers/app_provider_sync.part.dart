part of 'app_provider.dart';

extension AppProviderSyncPart on AppProvider {
  String? get _accountCreator =>
      _user == null ? null : 'users/${_user!.id}';

  // 从服务器获取笔记
  Future<SyncResult> fetchNotesFromServer() async {
    _setSyncUi(syncing: true, message: '正在从服务器获取数据...');

    try {
      if (_memosApiService == null) {
        await _ensureApiServiceInitialized();
      }

      _setSyncMessage('备份本地笔记...');
      final localNotes =
          _excludePendingDeletedNotes(await _databaseService.getNotes());
      final unsyncedNotes = _excludePendingDeletedNotes(
        await _databaseService.getUnsyncedNotes(),
      );

      _setSyncMessage('获取远程笔记...');
      final response = await _memosApiService!.getMemos();
      final isRemoteComplete = response['isComplete'] as bool? ?? true;
      final memosList = response['memos'] as List<dynamic>? ?? const [];
      final serverNotes = memosList
          .map((memo) => Note.fromJson(memo as Map<String, dynamic>))
          .where(_isVisibleNote)
          .toList();

      // Empty-but-complete remote while local synced notes exist is a
      // suspicious shape (schema drift, proxy shell, wrong account):
      // keep local data and report failure instead of deleting the
      // library or claiming success.
      final localSyncedCount = localNotes.where((n) => n.isSynced).length;
      if (isRemoteComplete && serverNotes.isEmpty && localSyncedCount > 0) {
        final error = Exception(
          '服务器返回空列表，但本地有 $localSyncedCount 条已同步笔记，已保留本地数据未删除',
        );
        _recordSyncError(error);
        await loadNotesFromLocal();
        return SyncResult.failure(error);
      }

      _setSyncMessage('处理笔记数据...');
      for (var i = 0; i < serverNotes.length; i++) {
        final note = serverNotes[i];
        serverNotes[i] = note.copyWith(
          tags: Note.extractTagsFromContent(note.content),
          isSynced: true,
        );
      }

      _setSyncMessage('智能合并数据...');
      final mergedNotes = <Note>[];
      final serverNoteIds = serverNotes.map((note) => note.id).toSet();
      final serverNoteHashes = serverNotes.map(_calculateNoteHash).toSet();
      final localNotesById = {for (final note in localNotes) note.id: note};

      for (final serverNote in serverNotes) {
        final localNote = localNotesById[serverNote.id];
        mergedNotes.add(
          localNote == null
              ? serverNote
              : _mergeServerNoteWithLocalState(serverNote, localNote),
        );
      }

      var addedUnsyncedCount = 0;
      for (var note in unsyncedNotes) {
        final isDuplicate =
            serverNoteHashes.contains(_calculateNoteHash(note));
        final hasIdConflict =
            serverNoteIds.contains(note.id) && !note.id.startsWith('local_');
        if (!isDuplicate) {
          if (hasIdConflict) {
            note = note.copyWith(
              id: 'local_${DateTime.now().millisecondsSinceEpoch}_$addedUnsyncedCount',
              isSynced: false,
            );
          }
          mergedNotes.add(note);
          addedUnsyncedCount++;
        }
      }

      await _databaseService.saveNotes(mergedNotes);
      var deletedCount = 0;
      if (isRemoteComplete) {
        deletedCount = await _databaseService.deleteSyncedNotesNotIn(
          serverNoteIds.toList(),
          accountCreator: _accountCreator,
          allowEmptyRemote: serverNotes.isEmpty,
        );
      } else {
        debugPrint('AppProvider: 远程分页未完整，跳过本地删除清理');
      }

      _totalNotesCount = mergedNotes.length;
      final dbNotes = _excludePendingDeletedNotes(
        await _databaseService.getNotes(),
      );
      final memoryNotesMap = {for (final note in _notes) note.id: note};
      _notes = dbNotes.map((dbNote) {
        final memoryNote = memoryNotesMap[dbNote.id];
        if (memoryNote != null && memoryNote.annotations.isNotEmpty) {
          return dbNote.copyWith(annotations: memoryNote.annotations);
        }
        return dbNote;
      }).toList();
      _totalNotesCount = _notes.length;
      _pagingState = paging.applyFullLoadResult();

      _clearSyncError();
      _setSyncMessage('同步完成');
      return SyncResult(
        success: true,
        totalNotes: _notes.length,
        newNotes: addedUnsyncedCount,
        updatedNotes: serverNotes.length,
        deletedNotes: deletedCount,
      );
    } on Object catch (e, stackTrace) {
      debugPrint('AppProvider: 从服务器获取数据失败: $e');
      debugPrint('AppProvider: 错误堆栈: $stackTrace');

      final errorString = e.toString();
      if (errorString.contains('Firebase') ||
          errorString.contains('[core/no-app]') ||
          errorString.contains('FirebaseApp')) {
        debugPrint('⚠️ 检测到 Firebase 相关错误，已忽略（项目未使用 Firebase）');
        await loadNotesFromLocal();
        return SyncResult(success: true, totalNotes: _notes.length);
      }

      if (e is TokenExpiredException || sync_status.isTokenExpiredError(e)) {
        _recordSyncError(Exception('登录已过期，请重新登录'));
        await _handleTokenExpired();
        return SyncResult.failure(e);
      }

      _recordSyncError(e);
      if (e.toString().contains('API服务初始化失败')) {
        await logout(force: true);
      }
      await loadNotesFromLocal();
      rethrow;
    } finally {
      // Delayed reset is generation-guarded: it must not clear the
      // state (or message) of a newer sync started meanwhile.
      _scheduleSyncUiReset();
    }
  }

  // 从云端同步数据（上传本地未同步 + 拉取服务器最新）
  Future<SyncResult> syncWithServer() async {
    if (!isLoggedIn || _memosApiService == null) {
      final error = Exception('请先登录您的账号');
      _recordSyncError(error);
      throw error;
    }

    _setSyncUi(syncing: true, message: '准备同步...');
    var uploadedCount = 0;
    var failedCount = 0;
    Object? firstError;
    try {
      _setSyncMessage('上传本地笔记...');
      final unsyncedNotes = _excludePendingDeletedNotes(
        await _databaseService.getUnsyncedNotes(),
      );
      for (final note in unsyncedNotes) {
        try {
          uploadedCount += await _syncUnsyncedNotesSnapshot([note]);
        } on Object catch (e) {
          failedCount++;
          firstError ??= e;
          debugPrint('同步笔记到服务器失败: ${note.id} - $e');
        }
      }

      _setSyncMessage('获取服务器数据...');
      final response = await _memosApiService!.getMemos();
      final isRemoteComplete = response['isComplete'] as bool? ?? true;
      final memosList = response['memos'] as List<dynamic>? ?? const [];
      final serverNotes = memosList
          .map((memo) => Note.fromJson(memo as Map<String, dynamic>))
          .where(_isVisibleNote)
          .toList();
      final localNotes =
          _excludePendingDeletedNotes(await _databaseService.getNotes());
      final localSyncedCount = localNotes.where((n) => n.isSynced).length;
      if (isRemoteComplete && serverNotes.isEmpty && localSyncedCount > 0) {
        final error = Exception(
          '服务器返回空列表，但本地有 $localSyncedCount 条已同步笔记，已保留本地数据未删除',
        );
        _recordSyncError(error);
        return SyncResult(
          success: false,
          uploadedNotes: uploadedCount,
          failedCount: failedCount + 1,
          error: error,
        );
      }
      final localNotesById = {for (final note in localNotes) note.id: note};

      _setSyncMessage('处理笔记数据...');
      for (var i = 0; i < serverNotes.length; i++) {
        final note = serverNotes[i];
        final tags = Note.extractTagsFromContent(note.content);
        if (tags.isNotEmpty) {
          serverNotes[i] = note.copyWith(tags: tags);
        }
      }

      _setSyncMessage('更新本地数据...');
      final mergedServerNotes = serverNotes.map((serverNote) {
        final localNote = localNotesById[serverNote.id];
        return localNote == null
            ? serverNote
            : _mergeServerNoteWithLocalState(serverNote, localNote);
      }).toList();
      await _databaseService.saveNotes(mergedServerNotes);
      var deletedCount = 0;
      if (isRemoteComplete) {
        deletedCount = await _databaseService.deleteSyncedNotesNotIn(
          mergedServerNotes.map((n) => n.id).toList(),
          accountCreator: _accountCreator,
          allowEmptyRemote: serverNotes.isEmpty,
        );
      }

      _notes = _excludePendingDeletedNotes(await _databaseService.getNotes());
      _totalNotesCount = _notes.length;
      _pagingState = paging.applyFullLoadResult();

      if (failedCount == 0) {
        _clearSyncError();
        _setSyncMessage('同步完成');
      } else {
        _recordSyncError(firstError!);
      }
      return SyncResult(
        success: failedCount == 0,
        totalNotes: _notes.length,
        uploadedNotes: uploadedCount,
        updatedNotes: serverNotes.length,
        deletedNotes: deletedCount,
        failedCount: failedCount,
        error: firstError,
      );
    } on Object catch (e) {
      debugPrint('同步失败: $e');
      _recordSyncError(e);
      rethrow;
    } finally {
      _scheduleSyncUiReset(
        delay: const Duration(milliseconds: 1500),
      );
    }
  }
}
