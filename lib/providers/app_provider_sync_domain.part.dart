part of 'app_provider.dart';

/// Sync state machine domain of AppProvider (complements app_provider_sync.part.dart).
///
/// Split out of the AppProvider god class as an extension part file:
/// same library, so private state access and notifyListeners timing
/// are unchanged and every existing call site keeps working.
extension AppProviderSyncDomain on AppProvider {
  void _setSyncUi({bool? syncing, String? message, bool notify = true}) {
    if (syncing != null) {
      if (syncing) {
        _syncGeneration++;
      }
      _isSyncing = syncing;
    }
    // Only overwrite the message when one is supplied: clearing it on
    // every syncing=false swallowed failure reasons before users saw them.
    if (message != null) {
      _syncMessage = message;
    }
    if (notify) {
      notifyListeners();
    }
    _scheduleWidgetSnapshotUpdate();
  }

  /// Schedules turning the syncing flag off after [delay], unless a newer
  /// sync has started in the meantime. The message/error stay visible.
  void _scheduleSyncUiReset({
    Duration delay = const Duration(milliseconds: 500),
  }) {
    final generation = _syncGeneration;
    Future.delayed(delay, () {
      if (mounted && generation == _syncGeneration) {
        _setSyncUi(syncing: false);
      }
    });
  }

  void _recordSyncError(Object error) {
    _lastSyncError = sync_status.syncFailedMessage(error);
    _lastSyncErrorAt = DateTime.now();
    _syncMessage = _lastSyncError;
  }

  void _clearSyncError() {
    _lastSyncError = null;
    _lastSyncErrorAt = null;
  }

  /// Startup background sync: failures land in [lastSyncError] for the UI
  /// instead of being log-only.
  Future<void> _backgroundSyncOnStartup() async {
    try {
      await fetchNotesFromServer();
    } on Object catch (e) {
      _recordSyncError(e);
      debugPrint('AppProvider: 后台获取数据失败: $e');
      final result = await syncLocalDataToServer();
      if (!result.isSuccess) {
        debugPrint('AppProvider: 后台同步失败: ${result.userMessage}');
      }
    }
  }

  void _setSyncMessage(String? message, {bool notify = true}) {
    _syncMessage = message;
    if (notify) {
      notifyListeners();
    }
    _scheduleWidgetSnapshotUpdate();
  }

  Future<void> _initializeNetworkOperationsInBackground() async {
    try {
      // 开始后台网络操作初始化

      // 异步初始化API服务
      if (_user != null &&
          (_user!.serverUrl != null || _appConfig.memosApiUrl != null)) {
        // 后台初始化API服务
        await _initializeApiServiceInBackground();
      }

      // 🚀 完全移除启动时的引用关系扫描（按需加载）
      // 用户打开笔记详情页时才扫描该笔记的引用关系

      // 🚀 大厂级优化：延迟3秒后再进行数据同步（让用户先看到界面）
      // 微信/抖音策略：先显示本地数据，后台静默同步
      Future.delayed(const Duration(seconds: 3), () {
        if (!mounted) {
          return;
        }

        // 如果API服务已初始化，尝试获取服务器数据并同步
        if (_memosApiService != null && !_appConfig.isLocalMode) {
          unawaited(_backgroundSyncOnStartup());
        }
      });

      // 🚀 延迟5秒加载云验证和公告（进一步降低启动负担）
      Future.delayed(const Duration(seconds: 5), () {
        if (mounted && Config.AppConfig.enableCloudVerification) {
          if (kDebugMode) {
            debugPrint('AppProvider: 延迟加载通知和云验证');
          }
          refreshAnnouncements()
              .then((_) => refreshUnreadAnnouncementsCount())
              .catchError((e) {
            if (kDebugMode) {
              debugPrint('AppProvider: 加载通知失败: $e');
            }
          });
        }
      });

      if (kDebugMode) {
        debugPrint('AppProvider: 后台网络操作初始化完成（数据同步已延迟）');
      }
    } on Object catch (e) {
      if (kDebugMode) {
        debugPrint('AppProvider: 后台网络操作失败: $e');
      }
    }
  }

  // 服务器端引用同步
  Future<void> _syncReferenceToServerUnified(
    String sourceId,
    String targetId,
    String action,
  ) async {
    if (!isLoggedIn || _memosApiService == null || _user?.token == null) {
      if (kDebugMode) {
        // 跳过服务器引用同步（未登录或API服务未初始化）
      }
      return;
    }

    try {
      if (kDebugMode) {
        // 同步引用关系到服务器
      }

      var success = false;

      if (action == 'CREATE') {
        // 创建引用关系
        final relation = {
          'relatedMemoId': targetId,
          'type': 'REFERENCE',
        };
        success = await _syncSingleReferenceToServer(sourceId, relation);
      } else if (action == 'DELETE') {
        // 删除引用关系 - 先删除所有关系，然后重新创建需要保留的关系
        success = await _deleteAllReferenceRelations(sourceId);

        if (success) {
          // 重新创建除了要删除的关系之外的所有引用关系
          final sourceNote = _notes.firstWhere(
            (n) => n.id == sourceId,
            orElse: () => Note(
              id: '',
              content: '',
              createdAt: DateTime.now(),
              updatedAt: DateTime.now(),
            ),
          );

          if (sourceNote.id.isNotEmpty) {
            for (final relation in sourceNote.relations) {
              if (relation['type'] == 'REFERENCE' &&
                  relation['memoId']?.toString() == sourceId &&
                  relation['relatedMemoId']?.toString() != targetId) {
                await _syncSingleReferenceToServer(sourceId, relation);
              }
            }
          }
        }
      }

      if (success) {
        // 更新本地关系的同步状态
        await _markRelationAsSynced(sourceId, targetId, action);
      }
    } on Object catch (_) {
      // Reference sync runs in the background and should not block the UI.
    }
  }

  // 标记引用关系为已同步
  Future<void> _markRelationAsSynced(
    String sourceId,
    String targetId,
    String action,
  ) async {
    try {
      // 查找并更新源笔记的关系状态
      final sourceNoteIndex = _notes.indexWhere((n) => n.id == sourceId);
      if (sourceNoteIndex != -1) {
        final sourceNote = _notes[sourceNoteIndex];
        final updatedRelations = sourceNote.relations.map((rel) {
          if (rel['type'] == 'REFERENCE' &&
              rel['memoId']?.toString() == sourceId &&
              rel['relatedMemoId']?.toString() == targetId) {
            return {...rel, 'synced': true};
          }
          return rel;
        }).toList();

        final updatedSourceNote =
            sourceNote.copyWith(relations: updatedRelations);
        await _databaseService.updateNote(updatedSourceNote);
        _notes[sourceNoteIndex] = updatedSourceNote;
      }

      // 查找并更新目标笔记的关系状态
      final targetNoteIndex = _notes.indexWhere((n) => n.id == targetId);
      if (targetNoteIndex != -1) {
        final targetNote = _notes[targetNoteIndex];
        final updatedRelations = targetNote.relations.map((rel) {
          if (rel['type'] == 'REFERENCED_BY' &&
              rel['memoId']?.toString() == sourceId &&
              rel['relatedMemoId']?.toString() == targetId) {
            return {...rel, 'synced': true};
          }
          return rel;
        }).toList();

        final updatedTargetNote =
            targetNote.copyWith(relations: updatedRelations);
        await _databaseService.updateNote(updatedTargetNote);
        _notes[targetNoteIndex] = updatedTargetNote;
      }

      // 刷新UI
      notifyListeners();
    } on Object catch (_) {
      // Local sync markers are best-effort; relations remain usable offline.
    }
  }

  // 在后台加载剩余数据
  // 已废弃的 _loadRemainingData 方法，功能已合并到 initializeApp 和 _initializeNetworkOperationsInBackground 中

  // 设置加载状态
  void _setLoading(bool loading) {
    _isLoading = loading;
    notifyListeners();
  }

  // 从本地数据库加载笔记

  Future<SyncResult> syncLocalToServer() async {
    if (!isLoggedIn || _memosApiService == null) {
      final error = Exception('未登录或API服务未初始化，无法同步');
      _recordSyncError(error);
      return SyncResult.failure(error);
    }

    _setLoading(true);
    var syncedCount = 0;
    var failedCount = 0;
    Object? firstError;
    try {
      final localNotes =
          _excludePendingDeletedNotes(await _databaseService.getNotes());
      if (localNotes.isEmpty) {
        _clearSyncError();
        return const SyncResult(success: true);
      }

      final response = await _memosApiService!.getMemos();
      final serverNotes = (response['memos'] as List<dynamic>? ?? const [])
          .map((m) => Note.fromJson(m as Map<String, dynamic>))
          .toList();
      final serverHashes = serverNotes.map(_calculateNoteHash).toSet();

      for (final note in localNotes) {
        if (note.isSynced) {
          continue;
        }
        if (serverHashes.contains(_calculateNoteHash(note))) {
          note.isSynced = true;
          await _databaseService.updateNote(note);
          continue;
        }
        try {
          syncedCount += await _syncUnsyncedNotesSnapshot([note]);
        } on Object catch (e) {
          failedCount++;
          firstError ??= e;
          debugPrint('同步笔记失败: ${note.id} - $e');
        }
      }

      await loadNotesFromLocal();
      if (failedCount == 0) {
        _clearSyncError();
      } else {
        _recordSyncError(firstError!);
      }
      return SyncResult(
        success: failedCount == 0,
        uploadedNotes: syncedCount,
        failedCount: failedCount,
        error: firstError,
      );
    } on Object catch (e) {
      debugPrint('同步本地数据到云端失败: $e');
      _recordSyncError(e);
      return SyncResult.failure(e);
    } finally {
      _setLoading(false);
    }
  }

  // 同步云端数据到本地
  Future<SyncResult> syncServerToLocal() async {
    if (!isLoggedIn || _memosApiService == null) {
      final error = Exception('未登录或API服务未初始化，无法同步');
      _recordSyncError(error);
      return SyncResult.failure(error);
    }

    _setLoading(true);
    try {
      final response = await _memosApiService!.getMemos();
      final serverNotes = (response['memos'] as List<dynamic>? ?? const [])
          .map((m) => Note.fromJson(m as Map<String, dynamic>))
          .where(_isVisibleNote)
          .toList();
      final localNotes = await _databaseService.getNotes();
      final localSynced = localNotes.where((n) => n.isSynced).length;
      if (serverNotes.isEmpty && localSynced > 0) {
        final error = Exception(
          '服务器返回空列表，但本地有 $localSynced 条已同步笔记，已保留本地数据',
        );
        _recordSyncError(error);
        return SyncResult.failure(error);
      }

      final localHashes = localNotes.map(_calculateNoteHash).toSet();
      final localNotesById = {for (final note in localNotes) note.id: note};
      var syncedCount = 0;
      for (final serverNote in serverNotes) {
        if (localHashes.contains(_calculateNoteHash(serverNote))) {
          continue;
        }
        final localNote = localNotesById[serverNote.id];
        final noteToSave = localNote == null
            ? serverNote
            : _mergeServerNoteWithLocalState(serverNote, localNote);
        await _databaseService.saveNote(noteToSave);
        syncedCount++;
      }

      await loadNotesFromLocal();
      _clearSyncError();
      return SyncResult(success: true, newNotes: syncedCount);
    } on Object catch (e) {
      debugPrint('同步云端数据到本地失败: $e');
      _recordSyncError(e);
      return SyncResult.failure(e);
    } finally {
      _setLoading(false);
    }
  }

  // 使用账号密码注册

  Future<void> checkAndSyncOnLogin() async {
    try {
      debugPrint('AppProvider: 登录后检查本地数据');

      // 检查本地是否有数据
      final hasLocalData = await this.hasLocalData();

      if (hasLocalData) {
        debugPrint('AppProvider: 检测到本地有数据');

        // 本地有数据，从服务器获取数据时会自动保留本地未同步的笔记
        // fetchNotesFromServer方法已经被修改，会处理本地未同步笔记
        await fetchNotesFromServer();

        // 这里已经不需要返回状态让UI处理了，因为修改后的同步流程会自动处理
        return;
      } else {
        debugPrint('AppProvider: 本地无数据，直接获取服务器数据');
        // 直接获取服务器数据
        await fetchNotesFromServer();
      }
    } on Object catch (e) {
      debugPrint('AppProvider: 检查同步状态失败: $e');
      _recordSyncError(e);
      // 出错时，至少确保加载了数据
      await loadNotesFromLocal();
    }
  }

  // 同步本地引用关系到服务器
  Future<int> syncLocalReferencesToServer() async {
    if (!isLoggedIn || _memosApiService == null) {
      if (kDebugMode) {
        debugPrint('AppProvider: 未登录或API服务未初始化，无法同步引用关系');
      }
      return 0;
    }

    try {
      final localRefService = LocalReferenceService.instance;
      final unsyncedRefs = await localRefService.getUnsyncedReferences();

      if (unsyncedRefs.isEmpty) {
        if (kDebugMode) {
          debugPrint('AppProvider: 没有未同步的引用关系');
        }
        return 0;
      }

      var syncedCount = 0;
      for (final refData in unsyncedRefs) {
        try {
          final noteId = refData['noteId'] as String;
          final relation = refData['relation'] as Map<String, dynamic>;

          // 调用服务器API同步引用关系
          final success = await _syncSingleReferenceToServer(noteId, relation);

          if (success) {
            // 标记为已同步
            await localRefService.markReferenceAsSynced(noteId, relation);
            syncedCount++;
          }
        } on Object catch (_) {
          // Continue syncing the remaining queued references.
        }
      }

      return syncedCount;
    } on Object {
      return 0;
    }
  }

  // 同步单个引用关系到服务器 (使用v1 API)
  Future<bool> _syncSingleReferenceToServer(
    String noteId,
    Map<String, dynamic> relation,
  ) async {
    try {
      final relatedMemoId = relation['relatedMemoId']?.toString();
      if (relatedMemoId == null || _memosApiService == null) {
        return false;
      }

      return await _memosApiService!.addMemoReference(noteId, relatedMemoId);
    } on Object {
      return false;
    }
  }

  // 同步本地数据到服务器（上传 + 拉取，手动同步与后台定时共用）
  Future<SyncResult> syncLocalDataToServer() async {
    if (!isLoggedIn || _memosApiService == null) {
      final error = Exception('未登录或API服务未初始化，无法同步');
      _recordSyncError(error);
      return SyncResult.failure(error);
    }

    var syncedCount = 0;
    var failedCount = 0;
    Object? firstError;
    try {
      final unsyncedNotes = _excludePendingDeletedNotes(
        await _databaseService.getUnsyncedNotes(),
      );
      for (final note in unsyncedNotes) {
        try {
          syncedCount += await _syncUnsyncedNotesSnapshot([note]);
        } on Object catch (e) {
          failedCount++;
          firstError ??= e;
          debugPrint('AppProvider: 同步笔记失败: ${note.id}, 错误: $e');
        }
      }

      await syncLocalReferencesToServer();
      final fetchResult = await fetchNotesFromServer();
      failedCount += fetchResult.failedCount;
      firstError ??= fetchResult.error;

      if (failedCount == 0) {
        _clearSyncError();
      } else {
        _recordSyncError(firstError!);
      }
      return SyncResult(
        success: failedCount == 0,
        uploadedNotes: syncedCount,
        newNotes: fetchResult.newNotes,
        updatedNotes: fetchResult.updatedNotes,
        deletedNotes: fetchResult.deletedNotes,
        failedCount: failedCount,
        error: firstError,
      );
    } on Object catch (e) {
      debugPrint('AppProvider: 后台同步失败: $e');
      _recordSyncError(e);
      return SyncResult(
        success: false,
        uploadedNotes: syncedCount,
        failedCount: failedCount + 1,
        error: e,
      );
    }
  }

  // 从文本内容中提取标签（改进版，排除URL中的#）
  Future<SyncResult> fetchServerDataOnly() async {
    try {
      return await fetchNotesFromServer();
    } on Object catch (e) {
      debugPrint('AppProvider: 获取服务器数据失败: $e');
      _recordSyncError(e);
      return SyncResult.failure(e);
    }
  }

  // 创建笔记（支持自定义时间戳，用于撤销删除）

  /// Pull-to-refresh sync. Throws/returns failure when not ready;
  /// silently returning here is what made pull-to-refresh report a fake
  /// "同步成功" while nothing had synced (Issue #19).
  Future<SyncResult> refreshFromServerFast() async {
    if (!isLoggedIn) {
      final error = Exception('未登录，无法同步');
      _recordSyncError(error);
      throw error;
    }
    if (_memosApiService == null) {
      try {
        await _ensureApiServiceInitialized();
      } on Object catch (e) {
        _recordSyncError(e);
        rethrow;
      }
    }

    _setSyncUi(syncing: true, message: '正在快速同步...');
    try {
      final api = _memosApiService!;
      // Recreate when server/token changed; a cached instance would keep
      // syncing against the old endpoint with old credentials.
      if (_incrementalSyncService == null ||
          !_incrementalSyncService!
              .matchesScope(baseUrl: api.baseUrl, token: api.token)) {
        _incrementalSyncService = IncrementalSyncService(
          _databaseService,
          api,
          uploadNote: (note) async {
            await _syncUnsyncedNotesSnapshot([note]);
          },
          accountCreator: _user == null ? null : 'users/${_user!.id}',
        );
      }

      final result = await _incrementalSyncService!.incrementalSync();
      await loadNotesFromLocal(reset: true);
      if (result.isSuccess) {
        _clearSyncError();
        _setSyncMessage('同步完成');
      } else {
        _recordSyncError(result.error ?? Exception(result.userMessage));
      }
      return result;
    } on Object catch (e) {
      _recordSyncError(e);
      rethrow;
    } finally {
      _setSyncUi(syncing: false);
    }
  }

  /// 当本地临时ID笔记上传到服务器后，ID 可能发生变化。
  /// 这里负责把所有 relations 中的旧ID替换为新ID，避免引用关系断裂。
  Future<void> _updateReferenceIdsAfterSync(String oldId, String newId) async {
    if (oldId == newId) {
      return;
    }

    Future<List<Map<String, dynamic>>> rewriteRelations(
      List<Map<String, dynamic>> relations,
    ) async {
      var changed = false;
      final updated = relations.map((rel) {
        final memoId = rel['memoId']?.toString();
        final relatedMemoId = rel['relatedMemoId']?.toString();

        final next = <String, dynamic>{...rel};
        if (memoId == oldId) {
          next['memoId'] = newId;
          changed = true;
        }
        if (relatedMemoId == oldId) {
          next['relatedMemoId'] = newId;
          changed = true;
        }
        return next;
      }).toList();
      return changed ? updated : relations;
    }

    var anyChanged = false;
    for (var i = 0; i < _notes.length; i++) {
      final note = _notes[i];
      if (note.relations.isEmpty) {
        continue;
      }

      final nextRelations = await rewriteRelations(note.relations);
      if (!identical(nextRelations, note.relations)) {
        final updatedNote = note.copyWith(relations: nextRelations);
        _notes[i] = updatedNote;
        await _databaseService.updateNote(updatedNote);
        anyChanged = true;
      }
    }

    if (anyChanged) {
      notifyListeners();
    }
  }

  // 同步本地未同步的笔记到服务器
  Future<SyncResult> syncNotesWithServer() async {
    if (!isLoggedIn || _memosApiService == null) {
      final error = Exception('未登录或API服务未初始化，无法同步');
      _recordSyncError(error);
      return SyncResult.failure(error);
    }
    final inFlight = _syncNotesInFlight;
    if (inFlight != null) {
      return inFlight;
    }

    final future = _syncNotesWithServerInternal();
    _syncNotesInFlight = future;
    try {
      return await future;
    } finally {
      if (identical(_syncNotesInFlight, future)) {
        _syncNotesInFlight = null;
      }
    }
  }

  Future<SyncResult> _syncNotesWithServerInternal() async {
    var successCount = 0;
    var failedCount = 0;
    Object? firstError;
    try {
      await PerformanceTracker().startTrace('sync_notes_to_server');
      final unsyncedNotes = _excludePendingDeletedNotes(
        await _databaseService.getUnsyncedNotes(),
      );
      for (final note in unsyncedNotes) {
        try {
          successCount += await _syncUnsyncedNotesSnapshot([note]);
        } on Object catch (e, stackTrace) {
          failedCount++;
          firstError ??= e;
          Log.sync.error(
            'Failed to sync note',
            error: e,
            stackTrace: stackTrace,
            data: {'note_id': note.id},
          );
          await ErrorHandler.captureException(
            e,
            stackTrace: stackTrace,
            context: {'operation': 'sync_single_note', 'note_id': note.id},
          );
        }
      }
      if (unsyncedNotes.isNotEmpty) {
        await loadNotesFromLocal();
      }
      await PerformanceTracker().stopTrace(
        'sync_notes_to_server',
        metrics: {
          'total_count': unsyncedNotes.length,
          'success_count': successCount,
          'failure_count': failedCount,
        },
      );
      if (failedCount == 0) {
        _clearSyncError();
      } else {
        _recordSyncError(firstError!);
      }
      return SyncResult(
        success: failedCount == 0,
        uploadedNotes: successCount,
        failedCount: failedCount,
        error: firstError,
      );
    } on Object catch (e, stackTrace) {
      await PerformanceTracker()
          .stopTrace('sync_notes_to_server', success: false);
      Log.sync.error('Sync to server failed', error: e, stackTrace: stackTrace);
      await ErrorHandler.captureException(
        e,
        stackTrace: stackTrace,
        context: {'operation': 'sync_notes_to_server'},
      );
      _recordSyncError(e);
      return SyncResult.failure(e);
    }
  }

  // 同步笔记到服务器
  Future<SyncResult> syncNotesToServer() => syncNotesWithServer();

  // 更新用户信息到服务器
  void startAutoSync() {
    stopAutoSync();
    if (!_appConfig.isLocalMode && _memosApiService != null) {
      _syncTimer = Timer.periodic(const Duration(minutes: 5), (_) {
        syncLocalDataToServer();
      });
      debugPrint('AppProvider: 自动同步已启动');
    } else {
      debugPrint('AppProvider: 本地模式或API服务未初始化，不启动自动同步');
    }
  }

  // 停止自动同步
  void stopAutoSync() {
    _syncTimer?.cancel();
    _syncTimer = null;
    debugPrint('AppProvider: 自动同步已停止');
  }

  // NOTE: `syncWithServer` moved to `app_provider_sync.part.dart`.

  Future<void> _processNoteReferences(Note note) async {
    try {
      // 🚀 使用统一引用管理器（静默处理）

      // 使用统一引用管理器的智能更新功能
      await UnifiedReferenceManager()
          .updateReferencesFromContent(note.id, note.content);
    } on Object catch (_) {
      // Reference parsing should not block note persistence.
    }
  }

  // 删除服务器上笔记的所有引用关系
  Future<bool> _deleteAllReferenceRelations(String noteId) async {
    try {
      if (_memosApiService == null) {
        return false;
      }
      return await _memosApiService!.deleteAllMemoRelations(noteId);
    } on Object {
      return false;
    }
  }

  // 🔧 数据恢复：重新构建所有引用关系
  Future<void> rebuildAllReferences() async {
    try {
      var totalRebuilt = 0;

      // 🔧 首先清理所有现有的引用关系，重新开始
      for (final note in _notes) {
        if (note.relations.isNotEmpty) {
          final cleanNote = note.copyWith(relations: <Map<String, dynamic>>[]);
          await _databaseService.updateNote(cleanNote);
        }
      }

      // 重新加载清理后的笔记
      await loadNotesFromLocal();

      // 🚀 遍历所有笔记，重新解析引用关系（静默处理）
      for (final note in _notes) {
        // 使用UnifiedReferenceManager重新处理每个笔记
        final success = await UnifiedReferenceManager()
            .updateReferencesFromContent(note.id, note.content);
        if (success) {
          totalRebuilt++;
        }

        // 添加小延迟避免处理过快
        await Future.delayed(const Duration(milliseconds: 50));
      }

      // 重新加载笔记以获取最新的引用关系
      await loadNotesFromLocal();

      if (kDebugMode) {
        // 🚀 只打印汇总，不打印每条笔记（避免137行日志）
        final totalRelations =
            _notes.fold(0, (sum, n) => sum + n.relations.length);
        debugPrint(
          'AppProvider: 重建引用完成，处理 $totalRebuilt 条笔记，当前 $totalRelations 条引用',
        );
      }
    } on Object catch (_) {
      // Rebuilding references is maintenance and should not interrupt the app.
    }
  }
}
