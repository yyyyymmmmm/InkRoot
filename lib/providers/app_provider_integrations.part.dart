part of 'app_provider.dart';

/// WebDAV and Notion integration domain of AppProvider.
///
/// Split out of the AppProvider god class as an extension part file:
/// same library, so private state access and notifyListeners timing
/// are unchanged and every existing call site keeps working.
extension AppProviderIntegrations on AppProvider {
  Future<void> loadWebDavConfig() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final configJson = prefs.getString('webdav_config');

      if (configJson != null && configJson.isNotEmpty) {
        final storedConfig = WebDavConfig.fromJson(jsonDecode(configJson));
        final securePassword = await _preferencesService.getWebDavPassword();
        final legacyPassword = storedConfig.password;
        final resolvedPassword = securePassword?.isNotEmpty ?? false
            ? securePassword!
            : legacyPassword;

        if (legacyPassword.isNotEmpty) {
          await _preferencesService.saveWebDavPassword(resolvedPassword);
          await prefs.setString(
            'webdav_config',
            jsonEncode(storedConfig.copyWith(password: '').toJson()),
          );
        }

        _webDavConfig = storedConfig.copyWith(password: resolvedPassword);

        // 如果启用了 WebDAV，初始化服务
        if (_webDavConfig.enabled && _webDavConfig.isValid) {
          await _initializeWebDavService();
        }
      }
    } on Object catch (_) {
      // WebDAV config is optional; keep the app usable if stored config is bad.
    }
  }

  /// 更新 WebDAV 配置
  Future<void> updateWebDavConfig(
    WebDavConfig config, {
    bool skipInitialize = false,
  }) async {
    try {
      final oldConfig = _webDavConfig;
      _webDavConfig = config;

      // 保存到本地
      final prefs = await SharedPreferences.getInstance();
      if (config.password.isNotEmpty) {
        await _preferencesService.saveWebDavPassword(config.password);
      } else {
        await _preferencesService.deleteWebDavPassword();
      }
      await prefs.setString(
        'webdav_config',
        jsonEncode(config.copyWith(password: '').toJson()),
      );

      // 🔧 改进：保存配置时不立即连接服务器，避免网络问题导致保存失败
      // 只在明确需要时才初始化（如执行备份/恢复操作）
      if (!skipInitialize) {
        // 重新初始化服务（可能抛出网络异常）
        if (config.enabled && config.isValid) {
          await _initializeWebDavService();
        } else {
          _disposeWebDavService();
        }
      } else {
        final connectionChanged = oldConfig.serverUrl != config.serverUrl ||
            oldConfig.username != config.username ||
            oldConfig.password != config.password ||
            oldConfig.syncPath != config.syncPath ||
            oldConfig.enabled != config.enabled ||
            oldConfig.backupImages != config.backupImages;

        if (connectionChanged) {
          _disposeWebDavService();
        }

        if (config.enabled && config.autoSync) {
          _startWebDavAutoBackup();
        } else {
          _stopWebDavAutoBackup();
        }
      }

      notifyListeners();
    } on Object {
      rethrow;
    }
  }

  /// 初始化 WebDAV 服务
  Future<void> _initializeWebDavService() async {
    try {
      // 🔧 释放旧服务（但不重置启动备份标志）
      // 避免频繁初始化导致重复备份
      _disposeWebDavService();

      // 创建新服务
      _webDavService = WebDavService();
      await _webDavService!.initialize(_webDavConfig);

      // 创建同步引擎
      _webDavSyncEngine = WebDavSyncEngine(
        _webDavService!,
        _databaseService,
        memosBaseUrl: _appConfig.memosApiUrl ?? _appConfig.lastServerUrl,
        memosToken: _user?.token ?? _appConfig.lastToken,
      );
      await _webDavSyncEngine!.initialize();

      // 🚀 如果启用了定时备份，启动定时备份
      if (_webDavConfig.autoSync) {
        _startWebDavAutoBackup();
      }
    } on Object {
      rethrow;
    }
  }

  /// 测试 WebDAV 连接
  Future<bool> testWebDavConnection(WebDavConfig config) async {
    try {
      final testService = WebDavService();
      await testService.initialize(config);
      final result = await testService.testConnection();
      testService.dispose();

      return result;
    } on Object {
      return false;
    }
  }

  /// 执行 WebDAV 同步
  Future<SyncStats?> syncWithWebDav() async {
    if (!_webDavConfig.enabled || !_webDavConfig.isValid) {
      return null;
    }

    if (_webDavSyncEngine == null) {
      await _initializeWebDavService();
    }

    try {
      final stats = await _webDavSyncEngine!.sync();

      // 同步完成后重新加载笔记（可能会导致 UI 闪烁）
      // 注意：loadNotesFromLocal 会触发 notifyListeners，可能干扰正在创建笔记的流程
      await loadNotesFromLocal();

      // 更新最后同步时间（跳过初始化，只更新时间戳）
      final updatedConfig = _webDavConfig.copyWith(
        lastSyncTime: DateTime.now(),
      );
      await updateWebDavConfig(updatedConfig, skipInitialize: true);

      return stats;
    } on Object {
      rethrow;
    }
  }

  /// 执行 WebDAV 完整备份（单向上传）
  ///
  /// [onProgress] 进度回调：(progress, message) => void
  Future<SyncStats?> backupWithWebDav({
    void Function(double progress, String message)? onProgress,
  }) async {
    if (!_webDavConfig.enabled || !_webDavConfig.isValid) {
      return null;
    }

    if (_webDavSyncEngine == null) {
      await _initializeWebDavService();
    }

    try {
      final stats = await _webDavSyncEngine!.backup(
        onProgress: onProgress,
      );

      // 更新最后备份时间（跳过初始化，只更新时间戳）
      final updatedConfig = _webDavConfig.copyWith(
        lastSyncTime: DateTime.now(),
      );
      await updateWebDavConfig(updatedConfig, skipInitialize: true);

      return stats;
    } on Object {
      rethrow;
    }
  }

  /// 从 WebDAV 恢复数据（单向下载）
  ///
  /// [onProgress] 进度回调：(progress, message) => void
  Future<SyncStats?> restoreFromWebDav({
    void Function(double progress, String message)? onProgress,
  }) async {
    if (!_webDavConfig.enabled || !_webDavConfig.isValid) {
      return null;
    }

    if (_webDavSyncEngine == null) {
      await _initializeWebDavService();
    }

    try {
      final stats = await _webDavSyncEngine!.restore(
        onProgress: onProgress,
      );

      // 恢复完成后重新加载笔记
      await loadNotesFromLocal();

      // 更新最后同步时间（跳过初始化，只更新时间戳）
      final updatedConfig = _webDavConfig.copyWith(
        lastSyncTime: DateTime.now(),
      );
      await updateWebDavConfig(updatedConfig, skipInitialize: true);

      return stats;
    } on Object {
      rethrow;
    }
  }

  /// 释放 WebDAV 服务
  void _disposeWebDavService({bool resetStartupFlag = false}) {
    // 🔧 符合用户体验：默认不重置启动备份标志
    // "启动备份"应该只在应用真正启动时触发一次，而不是每次重新初始化服务时都触发
    // 避免热重载、页面切换、配置修改时重复备份
    _stopWebDavAutoBackup(resetStartupFlag: resetStartupFlag);
    _webDavService?.dispose();
    _webDavService = null;
    _webDavSyncEngine = null;
  }

  /// 启动 WebDAV 自动备份（参考坚果云、Dropbox等主流软件逻辑）
  void _startWebDavAutoBackup() {
    // 🔧 先停止旧的定时器（不重置启动备份标志）
    // 这样在配置修改、热重载等场景下不会重复触发"启动备份"
    _stopWebDavAutoBackup();

    if (!_webDavConfig.autoSync || !_webDavConfig.enabled) {
      return;
    }

    final interval = _webDavConfig.autoSyncInterval;

    if (interval == 0) {
      // 📱 "启动备份"模式：只在应用真正启动时执行一次
      // ✅ 符合用户预期：启动应用 = 备份一次
      // ❌ 不符合预期：热重载、配置修改、页面切换 = 不应该再次备份
      if (!_hasPerformedStartupBackup) {
        if (kDebugMode) {
          debugPrint('AppProvider: WebDAV 启动备份 - 应用首次启动，立即执行');
        }
        _performWebDavBackup();
        _hasPerformedStartupBackup = true;
      } else {
        if (kDebugMode) {
          debugPrint('AppProvider: WebDAV 启动备份 - 本次会话已执行过，跳过');
        }
      }
    } else {
      // 🚀 大厂标准：定时备份 - 智能判断上次备份时间
      final duration = Duration(minutes: interval);
      final lastBackup = _webDavConfig.lastSyncTime;
      final now = DateTime.now();

      if (kDebugMode) {
        debugPrint('AppProvider: WebDAV 启动定时备份 - 间隔 $interval 分钟');
      }

      // ✅ 智能判断：只有距离上次备份超过间隔时才立即执行
      // 避免频繁修改配置导致频繁备份
      if (lastBackup == null) {
        // 首次启用，立即执行一次
        if (kDebugMode) {
          debugPrint('AppProvider: WebDAV 首次启用定时备份 - 立即执行');
        }
        _performWebDavBackup();
      } else {
        final elapsed = now.difference(lastBackup);
        if (elapsed >= duration) {
          // 距离上次备份已超过间隔，立即执行
          if (kDebugMode) {
            debugPrint(
              'AppProvider: WebDAV 距上次备份已 ${elapsed.inMinutes} 分钟 - 立即执行',
            );
          }
          _performWebDavBackup();
        } else {
          // 距离上次备份未超过间隔，跳过立即执行
          final remaining = duration - elapsed;
          if (kDebugMode) {
            debugPrint(
              'AppProvider: WebDAV 距上次备份仅 ${elapsed.inMinutes} 分钟 - 跳过立即执行，${remaining.inMinutes} 分钟后执行',
            );
          }
        }
      }

      // 启动定时器
      _webDavBackupTimer = Timer.periodic(duration, (_) {
        _performWebDavBackup();
      });
    }
  }

  /// 停止 WebDAV 自动备份
  void _stopWebDavAutoBackup({bool resetStartupFlag = false}) {
    _webDavBackupTimer?.cancel();
    _webDavBackupTimer = null;

    // ✅ 只有在明确需要重置时才重置启动备份标志
    // 避免每次启动定时器都触发一次备份
    if (resetStartupFlag) {
      _hasPerformedStartupBackup = false;
    }

    if (kDebugMode) {
      debugPrint('AppProvider: WebDAV 自动备份已停止');
    }
  }

  /// 执行 WebDAV 备份（内部方法，静默执行）
  Future<void> _performWebDavBackup() async {
    try {
      if (!_webDavConfig.enabled || !_webDavConfig.isValid) {
        return;
      }

      if (kDebugMode) {
        debugPrint('AppProvider: 开始执行 WebDAV 自动备份');
      }

      final stats = await backupWithWebDav();

      if (kDebugMode) {
        debugPrint('AppProvider: WebDAV 自动备份完成 - $stats');
      }

      // 🚀 大厂标准：更新上次备份时间，用于智能判断
      // 注意：backupWithWebDav() 内部已经更新了 lastSyncTime
      // 这里只是确保逻辑清晰
    } on Object catch (e) {
      if (kDebugMode) {
        debugPrint('AppProvider: WebDAV 自动备份失败: $e');
      }
      // 静默失败，不影响用户使用
    }
  }

  // 🚀 Notion 自动同步（内部方法，异步执行，不阻塞UI）
  Future<void> _autoSyncToNotion() async {
    try {
      // 检查是否启用自动同步
      final isEnabled = await _notionSyncService.isEnabled();
      final isAutoSync = await _notionSyncService.isAutoSyncEnabled();

      if (!isEnabled || !isAutoSync) {
        return; // 未启用或未开启自动同步，直接返回
      }

      // 防止重复同步
      if (_isNotionSyncing) {
        debugPrint('Notion: 同步进行中，跳过本次自动同步');
        return;
      }

      debugPrint('Notion: 开始自动同步');
      _isNotionSyncing = true;

      // 获取同步方向
      final direction = await _notionSyncService.getSyncDirection();

      // 执行同步
      if (direction == 'to_notion' || direction == 'both') {
        await _notionSyncService.syncNotesToNotion(_notes);
        debugPrint('Notion: 自动同步完成');
      }
    } on Object catch (e) {
      debugPrint('Notion: 自动同步失败: $e');
      // 静默失败，不影响用户使用
    } finally {
      _isNotionSyncing = false;
    }
  }

  // 🚀 手动同步到 Notion（供下拉刷新等场景使用）
  Future<void> syncToNotion() async {
    try {
      // 检查是否启用
      final isEnabled = await _notionSyncService.isEnabled();
      if (!isEnabled) {
        throw Exception('Notion 同步未启用');
      }

      // 防止重复同步
      if (_isNotionSyncing) {
        debugPrint('Notion: 同步进行中，跳过本次请求');
        return;
      }

      debugPrint('Notion: 开始手动同步');
      _isNotionSyncing = true;
      notifyListeners(); // 通知UI显示加载状态

      // 获取同步方向
      final direction = await _notionSyncService.getSyncDirection();

      // 执行同步
      if (direction == 'to_notion') {
        await _notionSyncService.syncNotesToNotion(_notes);
      } else if (direction == 'from_notion') {
        final result = await _notionSyncService.syncNotesFromNotion();
        debugPrint(
          'Notion: 从 Notion 导入完成 - 成功: ${result['success']}, 失败: ${result['failed']}',
        );
        await loadNotesFromLocal();
      } else if (direction == 'both') {
        // 双向同步
        await _notionSyncService.syncNotesToNotion(_notes);
        final result = await _notionSyncService.syncNotesFromNotion();
        debugPrint(
          'Notion: 从 Notion 导入完成 - 成功: ${result['success']}, 失败: ${result['failed']}',
        );
        await loadNotesFromLocal();
      }

      debugPrint('Notion: 手动同步完成');
    } on Object catch (e) {
      debugPrint('Notion: 手动同步失败: $e');
      rethrow; // 抛出异常供UI处理
    } finally {
      _isNotionSyncing = false;
      notifyListeners();
    }
  }

  // 🚀 获取 Notion 同步状态
  bool get isNotionSyncing => _isNotionSyncing;
}
