part of 'app_provider.dart';

/// Preferences/theme, announcements/remote-config/update, widget snapshot and screenshot-demo domain of AppProvider.
///
/// Split out of the AppProvider god class as an extension part file:
/// same library, so private state access and notifyListeners timing
/// are unchanged and every existing call site keeps working.
extension AppProviderMisc on AppProvider {
  void _scheduleWidgetSnapshotUpdate({
    Duration delay = const Duration(milliseconds: 350),
  }) {
    final updateId = ++_widgetSnapshotUpdateId;
    final isLocalModeSnapshot = isLocalMode;
    final isLoggedInSnapshot = isLoggedIn;
    final isSyncingSnapshot = _isSyncing;
    final syncMessageSnapshot = _syncMessage;
    final reviewRefreshIntervalMinutes =
        _appConfig.widgetReviewRefreshIntervalMinutes;
    final reviewRangeDays = _appConfig.widgetReviewRangeDays;

    Future<void> scheduleWithNotes(List<Note> snapshotNotes) async {
      if (updateId != _widgetSnapshotUpdateId) {
        return;
      }
      WidgetSnapshotService.scheduleUpdate(
        notes: snapshotNotes,
        isLocalMode: isLocalModeSnapshot,
        isLoggedIn: isLoggedInSnapshot,
        isSyncing: isSyncingSnapshot,
        reviewRefreshIntervalMinutes: reviewRefreshIntervalMinutes,
        reviewRangeDays: reviewRangeDays,
        syncMessage: syncMessageSnapshot,
        delay: delay,
      );
    }

    unawaited(
      Future<void>(() async {
        if (_screenshotMode) {
          await scheduleWithNotes(notes);
          return;
        }

        try {
          final allNotes =
              _excludePendingDeletedNotes(await _databaseService.getNotes());
          await scheduleWithNotes(allNotes);
        } on Object catch (e) {
          if (kDebugMode) {
            debugPrint('AppProvider: 读取小组件全量笔记失败，使用内存笔记: $e');
          }
          await scheduleWithNotes(notes);
        }
      }),
    );
  }

  void refreshWidgetSnapshotNow() {
    _scheduleWidgetSnapshotUpdate(delay: Duration.zero);
  }

  // 🚀 删除队列相关（大厂级批量处理）

  void _initializeScreenshotDemoState({bool notify = true}) {
    _appConfig = AppConfig(
      isLocalMode: true,
      aiEnabled: true,
      aiApiUrl: AppConfig.DEEPSEEK_API_URL,
      useCustomPrompt: true,
      customReviewPrompt: '指出这条笔记最有价值的一点，并给出一个具体下一步。',
      customInsightPrompt: '从这些笔记中提炼主题、连接和可行动建议。',
    );
    _webDavConfig = WebDavConfig(
      serverUrl: WebDavPresets.jianguoyun,
      username: 'demo@inkroot.cn',
      enabled: true,
      autoSync: true,
      lastSyncTime: DateTime(2026, 6, 17, 9, 41),
    );
    _notes = _screenshotDemoNotes();
    _totalNotesCount = _notes.length;
    _pagingState = _pagingState.copyWith(
      currentPage: 0,
      hasMoreData: false,
      loadMoreState: LoadMoreState.noMore,
    );
    _isInitialized = true;
    if (notify) {
      notifyListeners();
    }
  }

  List<Note> _screenshotDemoNotes() => [
        Note(
          id: 'demo-001',
          content: '# 今天的产品观察\n\n'
              '用户并不需要复杂流程，真正重要的是：打开、记录、回看。\n\n'
              '- [x] 记录一个想法\n'
              '- [x] 补充上下文\n'
              '- [ ] 明天复盘\n\n'
              '#产品/洞察 #工作/复盘',
          createdAt: DateTime(2026, 6, 17, 8, 30),
          updatedAt: DateTime(2026, 6, 17, 8, 30),
          tags: const ['产品/洞察', '工作/复盘'],
          isPinned: true,
        ),
        Note(
          id: 'demo-002',
          content: '把临时灵感先放进 InkRoot，等晚上统一整理。\n\n'
              '**重点：** 不打断当下工作流。\n\n'
              '#灵感 #效率',
          createdAt: DateTime(2026, 6, 16, 21, 15),
          updatedAt: DateTime(2026, 6, 16, 21, 15),
          tags: const ['灵感', '效率'],
        ),
        Note(
          id: 'demo-003',
          content: '阅读《长期主义》时的摘录：\n\n'
              '> 好的系统会让正确行为更容易发生。\n\n'
              '联想到笔记产品：输入要轻，回看要自然，整理要克制。\n\n'
              '#阅读/摘录 #方法论',
          createdAt: DateTime(2026, 6, 15, 19, 40),
          updatedAt: DateTime(2026, 6, 15, 19, 40),
          tags: const ['阅读/摘录', '方法论'],
        ),
        Note(
          id: 'demo-004',
          content: '本周计划\n\n'
              '- [ ] 完成官网素材\n'
              '- [ ] 整理 App Store 截图\n'
              '- [x] 修复待办和 Markdown 渲染\n\n'
              '#计划 #发布',
          createdAt: DateTime(2026, 6, 14, 9, 5),
          updatedAt: DateTime(2026, 6, 14, 9, 5),
          tags: const ['计划', '发布'],
        ),
        Note(
          id: 'demo-005',
          content: 'AI 点评要给出具体反馈，而不是模板话。\n\n'
              '好的点评应该指出：这条笔记真正有价值的部分、可以继续追问的问题，以及和历史笔记的连接。\n\n'
              '#AI #产品/体验',
          createdAt: DateTime(2026, 6, 8, 16, 45),
          updatedAt: DateTime(2026, 6, 8, 16, 45),
          tags: const ['AI', '产品/体验'],
        ),
      ];

  // 后台网络操作初始化（新增方法）- 🚀 大厂级启动优化

  Future<void> updateConfig(AppConfig newConfig) async {
    // 更新配置

    // 检查API URL是否变化
    final apiUrlChanged = _appConfig.memosApiUrl != newConfig.memosApiUrl;

    // 检查暗黑模式是否变化
    final darkModeChanged = _appConfig.isDarkMode != newConfig.isDarkMode;

    // 保存新配置
    _appConfig = newConfig;
    await _preferencesService.saveAppConfig(newConfig);

    // 字体缩放通过MediaQuery.textScaleFactor全局应用

    // 如果API URL变化，重新创建API服务
    if (apiUrlChanged) {
      // API URL已更改，重新创建API服务
      if (newConfig.memosApiUrl != null && newConfig.lastToken != null) {
        _memosApiService = await ApiServiceFactory.createApiService(
          baseUrl: newConfig.memosApiUrl!,
          token: newConfig.lastToken,
        ) as MemosApiServiceFixed;
      } else {
        _memosApiService = null;
      }
    }

    // 如果暗黑模式变化，需要通知界面刷新主题
    if (darkModeChanged) {
      // 暗黑模式已切换
    }

    // 配置更新成功
    notifyListeners();
    _scheduleWidgetSnapshotUpdate(delay: Duration.zero);
  }

  // 获取当前深色模式状态
  bool get isDarkMode {
    // 如果设置了跟随系统，则返回系统深色模式状态
    if (_appConfig.themeSelection == AppConfig.THEME_SYSTEM) {
      final brightness =
          WidgetsBinding.instance.platformDispatcher.platformBrightness;
      return brightness == Brightness.dark;
    }
    // 否则根据主题选择返回
    return _appConfig.themeSelection == AppConfig.THEME_DARK;
  }

  // 切换深色模式（兼容旧版本）
  Future<void> toggleDarkMode() async {
    final newTheme = isDarkMode ? AppConfig.THEME_LIGHT : AppConfig.THEME_DARK;
    await setThemeSelection(newTheme);
  }

  // 设置深色模式（兼容旧版本）
  Future<void> setDarkMode(bool value) async {
    final newTheme = value ? AppConfig.THEME_DARK : AppConfig.THEME_LIGHT;
    await setThemeSelection(newTheme);
  }

  // 设置主题选择
  Future<void> setThemeSelection(String themeSelection) async {
    if (themeSelection == _appConfig.themeSelection) {
      return;
    }

    // 同时更新isDarkMode以保持向后兼容
    var isDarkMode = themeSelection == AppConfig.THEME_DARK;
    // 对于跟随系统，需要获取当前系统设置
    if (themeSelection == AppConfig.THEME_SYSTEM) {
      final brightness =
          WidgetsBinding.instance.platformDispatcher.platformBrightness;
      isDarkMode = brightness == Brightness.dark;
    }

    final updatedConfig = _appConfig.copyWith(
      themeSelection: themeSelection,
      isDarkMode: isDarkMode,
    );
    await updateConfig(updatedConfig);
  }

  // 获取当前主题选择
  String get themeSelection => _appConfig.themeSelection;

  // 设置主题模式
  Future<void> setThemeMode(String mode) async {
    if (mode == _appConfig.themeMode) {
      return;
    }

    final updatedConfig = _appConfig.copyWith(themeMode: mode);
    await updateConfig(updatedConfig);
  }

  // 设置语言
  Future<void> setLocale(String? locale) async {
    if (locale == _appConfig.locale) {
      return;
    }

    debugPrint('🌍 [AppProvider.setLocale] 准备更新locale: $locale');
    final updatedConfig = _appConfig.copyWith(
      locale: locale,
      updateLocale: true, // 明确告知copyWith要更新locale字段
    );
    debugPrint(
      '🌍 [AppProvider.setLocale] 更新后的locale: ${updatedConfig.locale}',
    );
    await updateConfig(updatedConfig);
    debugPrint('🌍 [AppProvider.setLocale] locale已保存到数据库');
  }

  // 获取当前语言
  String? get locale => _appConfig.locale;

  // 获取当前主题模式
  String get themeMode => _appConfig.themeMode;

  // 同步本地数据到云端

  // ===== 远程配置（更新检查 + 公告）=====
  // 静态 JSON 双源拉取（jsDelivr 主、GitHub raw 备），失败静默，
  // 不阻断启动/登录/使用。配置本体：仓内 config/remote-config.json。

  Future<void> checkForUpdatesOnStartup() async {
    try {
      await _loadRemoteConfig();
      final config = _remoteConfig;
      if (config == null) {
        return;
      }
      final currentVersion = Config.AppConfig.appVersion;
      if (!config.hasUpdate(currentVersion) &&
          !config.isForceUpdate(currentVersion)) {
        return;
      }
      _pendingVersionInfo = VersionInfo(
        versionName: config.latestVersion,
        versionCode: _parseVersionCode(config.latestVersion),
        minRequiredVersion: config.minSupportedVersion.isNotEmpty
            ? config.minSupportedVersion
            : config.latestVersion,
        // 下载地址仍过白名单：配置被篡改也不能把用户导向任意地址。
        downloadUrls: isTrustedUpdateUrl(config.downloadUrl)
            ? {'download': config.downloadUrl}
            : {},
        releaseNotes: config.releaseNotes,
        forceUpdate: config.isForceUpdate(currentVersion),
      );
      _pendingCurrentVersion = currentVersion;
    } on Object catch (e) {
      debugPrint('启动时检查更新异常: $e');
    }
  }

  int _parseVersionCode(String version) {
    final parts = version.split('.');
    var code = 0;
    for (var i = 0; i < parts.length && i < 3; i++) {
      final part = int.tryParse(parts[i]) ?? 0;
      code += part * (1000 * (3 - i));
    }
    return code;
  }

  void showUpdateDialogIfNeeded(BuildContext context) {
    if (_pendingVersionInfo != null && _pendingCurrentVersion != null) {
      final versionInfo = _pendingVersionInfo!;
      final currentVersion = _pendingCurrentVersion!;

      _pendingVersionInfo = null;
      _pendingCurrentVersion = null;

      Future.microtask(() {
        if (context.mounted) {
          showDialog(
            context: context,
            barrierDismissible: !versionInfo.forceUpdate,
            builder: (context) => UpdateDialog(
              versionInfo: versionInfo,
              currentVersion: currentVersion,
            ),
          );
        }
      });
    }
  }

  Future<void> refreshAnnouncements() async {
    await refreshRemoteConfig();

    _announcements.clear();
    final announcement = _remoteConfig?.announcement;
    if (announcement != null && !announcement.isEmpty) {
      _announcements.add(
        Announcement(
          id: announcement.readId,
          title: announcement.title.isNotEmpty ? announcement.title : '应用公告',
          content: announcement.body,
          type: 'info',
          publishDate: DateTime.now(),
          actionUrls:
              announcement.url != null ? {'link': announcement.url!} : null,
        ),
      );
    }
    notifyListeners();
  }

  Future<void> markAnnouncementAsRead(String id) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final readNotifications = prefs.getStringList('read_notifications') ?? [];

      if (!readNotifications.contains(id)) {
        readNotifications.add(id);
        await prefs.setStringList('read_notifications', readNotifications);
      }

      await _updateUnreadCount();
      notifyListeners();
    } on Object catch (e) {
      if (kDebugMode) {
        debugPrint('AppProvider: 标记通知已读失败: $e');
      }
    }
  }

  Future<void> markAllAnnouncementsAsRead() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final readNotifications = prefs.getStringList('read_notifications') ?? [];

      final currentAnnouncementId = _currentAnnouncementId;
      if (currentAnnouncementId.isNotEmpty &&
          !readNotifications.contains(currentAnnouncementId)) {
        readNotifications.add(currentAnnouncementId);
        await prefs.setStringList('read_notifications', readNotifications);
      }

      await _updateUnreadCount();
      notifyListeners();
    } on Object catch (e) {
      if (kDebugMode) {
        debugPrint('AppProvider: 标记所有通知已读失败: $e');
      }
    }
  }

  Future<bool> isAnnouncementRead(String id) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final readNotifications = prefs.getStringList('read_notifications') ?? [];
      return readNotifications.contains(id);
    } on Object catch (e) {
      if (kDebugMode) {
        debugPrint('AppProvider: 检查通知已读状态失败: $e');
      }
      return false;
    }
  }

  String get _currentAnnouncementId {
    final announcement = _remoteConfig?.announcement;
    if (announcement == null || announcement.isEmpty) {
      return '';
    }
    return announcement.readId;
  }

  Future<void> _updateUnreadCount() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final readNotifications = prefs.getStringList('read_notifications') ?? [];

      final currentAnnouncementId = _currentAnnouncementId;
      var systemUnreadCount = 0;
      if (currentAnnouncementId.isNotEmpty &&
          !readNotifications.contains(currentAnnouncementId)) {
        systemUnreadCount = 1;
      }

      var reminderUnreadCount = 0;
      try {
        reminderUnreadCount =
            await _reminderNotificationService.getUnreadCount();
      } on Object catch (e) {
        if (kDebugMode) {
          debugPrint('AppProvider: 获取提醒通知未读数量失败: $e');
        }
      }

      _unreadAnnouncementsCount = systemUnreadCount + reminderUnreadCount;
    } on Object catch (e) {
      if (kDebugMode) {
        debugPrint('AppProvider: 更新未读数量失败: $e');
      }
      _unreadAnnouncementsCount = 0;
    }
  }

  /// 拉远程配置（5 分钟缓存沿用旧公告/更新节奏）。
  /// 双源皆失败时保留旧值（首次为 null），静默不抛。
  Future<void> _loadRemoteConfig() async {
    if (_lastRemoteConfigTime != null &&
        DateTime.now().difference(_lastRemoteConfigTime!) <
            AppProvider._remoteConfigCacheDuration) {
      return;
    }
    final config = await _remoteConfigService.fetch();
    if (config != null) {
      _remoteConfig = config;
    }
    _lastRemoteConfigTime = DateTime.now();
  }

  Future<void> refreshRemoteConfig() async {
    await _loadRemoteConfig();
    notifyListeners();
  }
}
