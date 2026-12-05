/// AppProvider: application state hub (ChangeNotifier).
///
/// The class body in this file intentionally keeps only:
/// - constructor injection seams (database/preferences/api/user/config),
/// - all mutable state fields, grouped by domain,
/// - getters and notifyListeners/dispose overrides,
/// - members that must stay virtual: loginWithPassword (subclassed in
///   tests) and the NotificationAppProviderBridge interface methods
///   (refreshUnreadAnnouncementsCount, cancelNoteReminder),
/// - initializeApp orchestration.
///
/// Domain method bodies live in extension part files in this library:
/// - app_provider_auth.part.dart          login/register/logout/account
/// - app_provider_notes_loading.part.dart loading/pagination/sort/tags
/// - app_provider_notes_crud.part.dart    note create/update/delete
/// - app_provider_sync_domain.part.dart   sync state machine
/// - app_provider_sync.part.dart          fetch/sync-with-server (pre-existing)
/// - app_provider_integrations.part.dart  WebDAV + Notion
/// - app_provider_reminders.part.dart     reminders/notifications
/// - app_provider_misc.part.dart          prefs/theme/announcements/cloud/widget
///
/// Extensions in the same library keep private-state access,
/// notifyListeners timing and every existing call site unchanged.
/// Next step toward true modules: move each domain's fields into its
/// own ChangeNotifier behind this facade, one domain at a time.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:inkroot/config/app_config.dart' as Config;
import 'package:inkroot/models/annotation_model.dart'; // ✅ 新增：批注模型
import 'package:inkroot/models/announcement_model.dart';
import 'package:inkroot/models/app_config_model.dart';
import 'package:inkroot/models/cloud_verification_models.dart';
import 'package:inkroot/models/load_more_state.dart';
import 'package:inkroot/models/note_model.dart';
import 'package:inkroot/models/reminder_notification_model.dart';
import 'package:inkroot/models/sort_order.dart';
import 'package:inkroot/models/user_model.dart';
import 'package:inkroot/models/webdav_config.dart';
import 'package:inkroot/services/api_service_factory.dart';
import 'package:inkroot/services/cloud_verification_service.dart';
import 'package:inkroot/services/database_service.dart';
import 'package:inkroot/services/incremental_sync_service.dart';
import 'package:inkroot/services/local_reference_service.dart';
import 'package:inkroot/services/memos_api_service_fixed.dart'; // 使用修复版API服务
import 'package:inkroot/services/memos_resource_service.dart'; // 图片上传服务
import 'package:inkroot/services/note_sorting_helper.dart';
import 'package:inkroot/services/note_tags_helper.dart' as note_tags;
import 'package:inkroot/services/notes_pagination_helper.dart' as paging;
import 'package:inkroot/services/notification_service.dart';
import 'package:inkroot/services/notion_sync_service.dart';
import 'package:inkroot/services/preferences_service.dart';
import 'package:inkroot/services/reminder_notification_service.dart';
import 'package:inkroot/services/sync_merge_helper.dart' as sync_merge;
import 'package:inkroot/services/sync_status_helper.dart' as sync_status;
import 'package:inkroot/services/umeng_analytics_service.dart';
import 'package:inkroot/services/unified_reference_manager.dart';
import 'package:inkroot/services/webdav_service.dart';
import 'package:inkroot/services/webdav_sync_engine.dart';
import 'package:inkroot/services/widget_snapshot_service.dart';
import 'package:inkroot/utils/error_handler.dart';
// 🚀 大厂标准：监控工具
import 'package:inkroot/utils/logger.dart';
import 'package:inkroot/utils/performance_tracker.dart';
import 'package:inkroot/widgets/cached_avatar.dart';
import 'package:inkroot/widgets/update_dialog.dart';
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

part 'app_provider_sync.part.dart';
part 'app_provider_integrations.part.dart';
part 'app_provider_reminders.part.dart';
part 'app_provider_auth.part.dart';
part 'app_provider_notes_crud.part.dart';
part 'app_provider_notes_loading.part.dart';
part 'app_provider_sync_domain.part.dart';
part 'app_provider_misc.part.dart';

const bool _screenshotMode = bool.fromEnvironment('INKROOT_SCREENSHOT_MODE');

class AppProvider with ChangeNotifier implements NotificationAppProviderBridge {
  AppProvider({
    DatabaseService? databaseService,
    PreferencesService? preferencesService,
    MemosApiServiceFixed? memosApiService,
    User? user,
    AppConfig? appConfig,
  })  : _databaseService = databaseService ?? DatabaseService(),
        _preferencesService = preferencesService ?? PreferencesService(),
        _memosApiService = memosApiService,
        _user = user,
        _appConfig = appConfig ?? AppConfig() {
    if (_screenshotMode) {
      _initializeScreenshotDemoState(notify: false);
    }
  }

  User? _user;
  List<Note> _notes = [];
  bool _isLoading = false;
  bool _isInitialized = false;

  // 🚀 大厂标准：分页加载相关
  paging.NotesPaginationState _pagingState =
      paging.initialNotesPaginationState();
  static const int _pageSize = 50;

  // 🚀 大厂标准：并发控制（防止重复加载）
  Completer<void>? _loadMoreCompleter;

  // 🚀 大厂标准：性能监控
  int _totalNotesCount = 0; // 数据库总笔记数
  DateTime? _lastLoadTime; // 上次加载时间
  final Stopwatch _loadStopwatch = Stopwatch(); // 性能计时器
  MemosApiServiceFixed? _memosApiService; // 使用修复版API服务
  MemosResourceService? _resourceService; // 图片上传服务
  final DatabaseService _databaseService;
  final PreferencesService _preferencesService;
  AppConfig _appConfig;
  bool _mounted = true;
  SortOrder _sortOrder = SortOrder.newest;
  List<Note>? _visibleNotesCache;

  // 🚀 WebDAV 同步相关
  WebDavConfig _webDavConfig = const WebDavConfig();
  WebDavService? _webDavService;
  WebDavSyncEngine? _webDavSyncEngine;
  Timer? _webDavBackupTimer; // WebDAV 定时备份计时器
  bool _hasPerformedStartupBackup = false; // 是否已执行过启动备份

  // 🚀 Notion 同步相关
  final NotionSyncService _notionSyncService = NotionSyncService();
  bool _isNotionSyncing = false;

  // 同步相关变量
  Timer? _syncTimer;
  bool _isSyncing = false;
  String? _syncMessage;
  String? _lastSyncError;
  DateTime? _lastSyncErrorAt;
  // Monotonic generation: a delayed UI reset scheduled by an older sync
  // must not clear the state of a newer sync that started meanwhile.
  int _syncGeneration = 0;
  Future<SyncResult>? _syncNotesInFlight;
  final Set<String> _syncingNoteIds = {};
  int _widgetSnapshotUpdateId = 0;

  final List<String> _deleteQueue = [];
  final Set<String> _pendingDeleteIds = {};
  bool _isProcessingDelete = false;
  Timer? _deleteDebounceTimer;
  static const Duration deleteUndoWindow = Duration(milliseconds: 3200);
  static const Duration _deleteBatchDelay = Duration(milliseconds: 500);

  // 🚀 撤销删除相关变量
  Note? _lastDeletedNote;
  int? _lastDeletedIndex;
  Timer? _pendingDeleteCommitTimer;

  // 通知相关属性
  final CloudVerificationService _cloudService = CloudVerificationService();
  final NotificationService _notificationService = NotificationService();
  // 🔥 暴露notificationService供main.dart使用
  NotificationService get notificationService => _notificationService;
  final ReminderNotificationService _reminderNotificationService =
      ReminderNotificationService();
  // 🔥 暴露reminderNotificationService供main.dart使用
  ReminderNotificationService get reminderNotificationService =>
      _reminderNotificationService;
  // 🎯 大厂标准：暴露preferencesService供登录/注册页使用
  PreferencesService get preferencesService => _preferencesService;
  IncrementalSyncService? _incrementalSyncService;
  int _unreadAnnouncementsCount = 0;
  // 版本信息暂存（更新检查域状态，字段留在核心类）
  VersionInfo? _pendingVersionInfo;
  String? _pendingCurrentVersion;
  final List<Announcement> _announcements = []; // 公告列表
  // 🔄 已移除 _lastReadAnnouncementId，使用SharedPreferences中的列表管理已读状态

  // 云验证相关
  CloudAppConfigData? _cloudAppConfig;
  CloudNoticeData? _cloudNotice;
  DateTime? _lastCloudVerificationTime; // 🚀 上次加载云验证数据的时间
  static const Duration _cloudVerificationCacheDuration =
      Duration(minutes: 5); // 🚀 缓存5分钟

  // 获取排序后的笔记
  List<Note> _getSortedNotes() => sortedNotesCopy(_notes, _sortOrder);

  void _clearNotesCache() {
    _visibleNotesCache = null;
  }

  @override
  void notifyListeners() {
    _clearNotesCache();
    super.notifyListeners();
  }

  // 设置排序方式
  void setSortOrder(SortOrder sortOrder) {
    if (_sortOrder != sortOrder) {
      _sortOrder = sortOrder;
      _clearNotesCache();
      notifyListeners();
    }
  }

  // Getters
  User? get user => _user;
  // 🔥 过滤掉归档笔记，只返回正常笔记
  List<Note> get notes {
    final cached = _visibleNotesCache;
    if (cached != null) {
      return cached;
    }

    final visibleNotes = _getSortedNotes().where(_isVisibleNote).toList();
    return _visibleNotesCache = List<Note>.unmodifiable(visibleNotes);
  }

  // 🚀 大厂标准：细粒度状态访问
  bool get isLoadingMore => _pagingState.loadMoreState.isLoading;
  bool get hasMoreData =>
      _pagingState.hasMoreData &&
      _pagingState.loadMoreState != LoadMoreState.noMore;
  LoadMoreState get loadMoreState => _pagingState.loadMoreState;

  // 🚀 大厂标准：性能指标访问
  int get totalNotesCount => _totalNotesCount;
  int get loadedNotesCount => _notes.length;
  DateTime? get lastLoadTime => _lastLoadTime;

  // 根据ID获取笔记
  Note? getNoteById(String noteId) {
    try {
      return _notes.firstWhere((note) => note.id == noteId);
    } on Object {
      return null;
    }
  }

  List<Note> get rawNotes => _notes;
  SortOrder get sortOrder => _sortOrder;
  bool get isLoading => _isLoading;
  bool get isInitialized => _isInitialized;
  bool get isLoggedIn =>
      _user != null && _user!.token != null && _user!.token!.isNotEmpty;
  bool get isLocalMode => _appConfig.isLocalMode;
  AppConfig get appConfig => _appConfig;
  MemosApiServiceFixed? get memosApiService => _memosApiService;
  MemosResourceService? get resourceService => _resourceService;
  DatabaseService get databaseService => _databaseService;
  bool get isSyncing => _isSyncing;
  String? get syncMessage => _syncMessage;

  /// Last sync failure, kept until the next successful sync so background
  /// failures are visible in UI instead of log-only.
  String? get lastSyncError => _lastSyncError;
  DateTime? get lastSyncErrorAt => _lastSyncErrorAt;
  bool get mounted => _mounted;

  int get unreadAnnouncementsCount => _unreadAnnouncementsCount;
  List<Announcement> get announcements => _announcements;
  CloudAppConfigData? get cloudAppConfig => _cloudAppConfig;
  CloudNoticeData? get cloudNotice => _cloudNotice;

  Future<List<Note>> searchNotes(String query) async {
    final results = await _databaseService.searchNotes(query);
    return _excludePendingDeletedNotes(results)
        .map((note) => getNoteById(note.id) ?? note)
        .where(_isSearchVisibleNote)
        .toList();
  }

  Future<List<Note>> getAllNotesForStats() async => _databaseService.getNotes();

  // 🚀 WebDAV getters
  WebDavConfig get webDavConfig => _webDavConfig;
  bool get isWebDavEnabled => _webDavConfig.enabled;

  /// 更新内存中的笔记（用于本地引用服务通知）
  void updateNoteInMemory(Note updatedNote) {
    final index = _notes.indexWhere((note) => note.id == updatedNote.id);
    if (index != -1) {
      _notes[index] = updatedNote;
      _clearNotesCache();
      notifyListeners();
      // 内存中的笔记已更新
    }
  }

  // 初始化应用
  /// 🔥 单独初始化通知服务（在应用启动时立即调用）
  // 🚀 懒加载：只在需要时初始化
  bool _notificationServiceInitialized = false;

  Future<void> initializeApp() async {
    if (_isInitialized) {
      return;
    }

    // 开始初始化应用

    try {
      if (_screenshotMode) {
        _initializeScreenshotDemoState();
        return;
      }

      // 初始化统一引用管理器
      UnifiedReferenceManager().initialize(
        databaseService: _databaseService,
        onNotesUpdated: (updatedNotes) {
          // 🔧 修复：确保引用关系更新时能实时反映到UI
          // 分页加载时不直接替换整个列表
          if (_pagingState.currentPage == 0 &&
              updatedNotes.length <= _pageSize) {
            _notes = updatedNotes;
          } else {
            // 更新已加载的笔记
            for (final note in updatedNotes) {
              final index = _notes.indexWhere((n) => n.id == note.id);
              if (index != -1) {
                _notes[index] = note;
              } else {
                // 🔧 修复：如果笔记不在当前列表中，添加它
                // 这种情况可能发生在创建新引用时
                _notes.add(note);
              }
            }
          }
          // 🔧 修复：使用双重通知确保UI更新
          notifyListeners();
          _scheduleWidgetSnapshotUpdate();
          // 添加微延迟后再次通知，确保所有监听器都能收到更新
          Future.microtask(() {
            if (mounted) {
              notifyListeners();
              _scheduleWidgetSnapshotUpdate();
            }
          });
        },
        onError: (error) {},
        syncReferenceToServerUnified: _syncReferenceToServerUnified,
      );

      // 🚀 延迟清理过期提醒（不阻塞启动）
      Future.delayed(const Duration(seconds: 3), () {
        if (mounted) {
          clearExpiredReminders().catchError((e) {
            if (kDebugMode) {
              debugPrint('AppProvider: 清理过期提醒失败: $e');
            }
          });
        }
      });

      // 加载应用配置
      // 加载应用配置
      _appConfig = await _preferencesService.loadAppConfig();

      // 字体缩放将通过MediaQuery.textScaleFactor全局应用

      // 应用配置加载完成

      // 🔧 加载 WebDAV 配置
      await loadWebDavConfig();

      // 加载用户信息
      // 加载用户信息
      _user = await _preferencesService.getUser();
      // 用户信息加载完成

      // 检查并修复配置状态：如果用户已登录但配置是本地模式，则切换到在线模式
      if (_user != null &&
          _user!.token != null &&
          _appConfig.isLocalMode &&
          _appConfig.memosApiUrl != null) {
        // 检测到已登录用户但配置为本地模式，切换到在线模式
        _appConfig = _appConfig.copyWith(isLocalMode: false);
        await _preferencesService.saveAppConfig(_appConfig);
      }

      // 🔄 本地数据优先加载 - 使用分页加载优化性能
      try {
        // 🚀 使用分页加载，只加载首页数据
        await loadInitialNotes();
        // 本地数据首页加载完成
      } on Object {
        // 加载本地数据失败
        _notes = []; // 确保有默认空列表
      }

      // 设置初始化标志为true，让UI可以立即显示本地数据
      _isInitialized = true;
      notifyListeners(); // 通知UI更新，此时已经有本地数据可以显示
      refreshWidgetSnapshotNow();

      // 🌐 在后台继续处理网络相关操作，不阻塞UI显示
      unawaited(_initializeNetworkOperationsInBackground());
    } on Object {
      // 初始化应用异常
      // 即使出错也确保初始化标志为true，避免卡在启动页
      _isInitialized = true;
      _notes = []; // 确保有默认空列表
      notifyListeners();
    }
  }

  Future<(bool, String?)> loginWithPassword(
    String serverUrl,
    String username,
    String password, {
    bool remember = false,
  }) async {
    try {
      debugPrint('AppProvider: 尝试使用账号密码登录 - URL: $serverUrl, 用户名: $username');

      // 规范化URL（确保末尾没有斜杠）
      final normalizedUrl = serverUrl.endsWith('/')
          ? serverUrl.substring(0, serverUrl.length - 1)
          : serverUrl;

      debugPrint('AppProvider: 规范化后的URL: $normalizedUrl');

      final tokenService = MemosApiServiceFixed(baseUrl: normalizedUrl);
      final token = await tokenService.createAccessToken(username, password);
      final serverVersion =
          await MemosApiServiceFixed.getServerVersion(normalizedUrl);
      debugPrint('AppProvider: 服务器版本: 0.$serverVersion.x');

      final userInfoService = MemosApiServiceFixed(
        baseUrl: normalizedUrl,
        token: token,
      );
      final apiUser = await userInfoService.getUserInfo();

      final user = apiUser.copyWith(
        token: token,
        username: apiUser.username.isNotEmpty ? apiUser.username : username,
        serverUrl: normalizedUrl,
      );

      // 保存用户信息；token 只在记住登录时落盘
      await _preferencesService.saveUser(user, remember: remember);
      _user = user;

      // 注意：新token登录成功后，服务器端的旧token应该会自动失效
      // 这是大多数现代认证系统的标准行为
      // 如果服务器不支持自动撤销旧token，可以考虑：
      // 1. 在登录前调用logout API撤销旧token（需要旧token仍有效）
      // 2. 设置更短的token过期时间
      // 3. 要求服务器端实现单点登录机制

      // 更新应用配置
      _appConfig = _appConfig.copyWith(
        memosApiUrl: normalizedUrl,
        lastToken: remember ? token : null,
        updateLastToken: true,
        lastUsername: remember ? username : null,
        updateLastUsername: true,
        lastServerUrl: normalizedUrl,
        rememberLogin: remember,
        autoLogin: remember, // 不记住登录则下次启动不自动登录
        isLocalMode: false, // 登录成功后切换到在线模式
      );

      // 保存配置更新
      await _preferencesService.saveAppConfig(_appConfig);

      // 如果选择记住登录，保存到安全存储
      if (remember) {
        await saveLoginInfo(
          normalizedUrl,
          username,
          token: token,
          password: password,
        );
      } else {
        // Clear any credentials stored by a previous remembered login.
        await _preferencesService.clearLoginInfo();
        // saveUser(remember:false) already removed the token; restore the
        // in-memory user (token stays in memory for this session only).
      }
      _incrementalSyncService = null;

      // 初始化API服务
      _memosApiService = await ApiServiceFactory.createApiService(
        baseUrl: normalizedUrl,
        token: token,
      ) as MemosApiServiceFixed;

      // 初始化资源服务
      _resourceService = MemosResourceService(
        baseUrl: normalizedUrl,
        token: token,
        serverVersion: serverVersion,
      );

      debugPrint('AppProvider: 账号密码登录成功');
      notifyListeners();

      // 🖼️ 预加载用户头像（提升用户体验）
      _preloadUserAvatarAsync();

      return (true, null);
    } on Object catch (e) {
      debugPrint('AppProvider: 账号密码登录失败: $e');
      String userFriendlyMessage;
      final errorText = e.toString();

      // 根据异常类型给出通俗易懂的错误提示
      if (errorText.contains('账号或密码错误') ||
          errorText.contains('Incorrect login credentials') ||
          errorText.contains('Invalid username or password') ||
          errorText.contains('wrong password')) {
        userFriendlyMessage = '账号或密码错误，请检查后重试';
      } else if (errorText.contains('TokenExpiredException') ||
          errorText.contains('Invalid or expired access token') ||
          errorText.contains('Token无效或已过期')) {
        userFriendlyMessage = '登录凭证已失效，请重新登录';
      } else if (errorText.contains('Missing access token')) {
        userFriendlyMessage = '服务器没有返回有效登录凭证，请稍后重试';
      } else if (errorText.contains('登录成功但无法获取 Token')) {
        userFriendlyMessage = '服务器登录成功但未返回有效凭证，请联系服务器管理员检查认证配置';
      } else if (errorText.contains('获取用户信息失败')) {
        userFriendlyMessage = '登录凭证已获取，但读取账号信息失败，请稍后重试';
      } else if (errorText.contains('SocketException') ||
          errorText.contains('NetworkException')) {
        userFriendlyMessage = '网络连接失败，请检查手机网络是否正常，或切换 Wi-Fi / 移动网络后重试';
      } else if (errorText.contains('TimeoutException')) {
        userFriendlyMessage = '连接超时，服务器响应太慢了，请检查网络后重试';
      } else if (errorText.contains('FormatException') ||
          errorText.contains('Invalid URI')) {
        userFriendlyMessage = '服务器地址可能不对，请确认地址格式正确，例如：https://demo.memos.app';
      } else if (errorText.contains('HandshakeException') ||
          errorText.contains('TlsException')) {
        userFriendlyMessage = '连接服务器时安全验证失败，请检查服务器地址是否使用了 https://';
      } else {
        userFriendlyMessage =
            '登录失败：${errorText.replaceFirst('Exception: ', '').split('\n').first}';
      }

      return (false, userFriendlyMessage);
    }
  }

  // 刷新未读通知数量
  @override
  Future<void> refreshUnreadAnnouncementsCount() async {
    try {
      // 🚀 不立即刷新云验证数据，而是检查缓存
      // 只有当缓存过期时才刷新（避免启动时网络请求）
      if (_lastCloudVerificationTime == null ||
          DateTime.now().difference(_lastCloudVerificationTime!) >
              _cloudVerificationCacheDuration) {
        await refreshCloudData();
      }

      // 🔄 使用新的状态管理机制更新通知数量
      await _updateUnreadCount();
      notifyListeners();
    } on Object catch (e) {
      debugPrint('刷新未读通知数量异常: $e');
    }
  }

  // 启动时检查更新
  // 在销毁时清理
  @override
  void dispose() {
    _mounted = false;
    _syncTimer?.cancel();
    // ✅ dispose 时重置启动备份标志
    _stopWebDavAutoBackup(resetStartupFlag: true);
    super.dispose();
  }

  // 设置本地模式
  /// 取消笔记提醒
  @override
  Future<void> cancelNoteReminder(String noteId) async {
    try {
      // 查找笔记
      final noteIndex = _notes.indexWhere((note) => note.id == noteId);
      if (noteIndex == -1) {
        throw Exception('笔记不存在');
      }

      final note = _notes[noteIndex];

      // 清除笔记的提醒时间
      final updatedNote = note.copyWith(clearReminderTime: true);
      _notes[noteIndex] = updatedNote;

      // 保存到数据库
      await _databaseService.updateNote(updatedNote);

      // 取消通知（使用hashCode将String ID转为int）
      await _notificationService.cancelNoteReminder(noteId.hashCode);

      notifyListeners();
    } on Object {
      rethrow;
    }
  }

  /// 获取笔记的提醒时间（不自动清理，只返回数据）
}

/// 参考大厂应用：UI查询不应触发业务逻辑，过期清理应由定时任务处理
// 用于获取全局Context的导航键
class NavigatorKey {
  static final GlobalKey<NavigatorState> _key = GlobalKey<NavigatorState>();

  static GlobalKey<NavigatorState> get key => _key;
  static BuildContext? get currentContext => _key.currentContext;
}
