part of 'app_provider.dart';

/// Authentication and account domain of AppProvider. loginWithPassword stays in the core class because tests subclass and override it.
///
/// Split out of the AppProvider god class as an extension part file:
/// same library, so private state access and notifyListeners timing
/// are unchanged and every existing call site keeps working.
extension AppProviderAuth on AppProvider {
  Future<(bool, String?)> registerWithPassword(
    String serverUrl,
    String username,
    String password, {
    bool remember = false,
  }) async {
    try {
      debugPrint('AppProvider: 尝试注册账号 - URL: $serverUrl, 用户名: $username');

      final normalizedUrl = ApiServiceFactory.normalizeApiUrl(serverUrl);
      debugPrint('AppProvider: 规范化后的URL: $normalizedUrl');

      // 注册端点按服务器版本分档（现代版 POST {prefix}/users，
      // 旧版回退 /api/v1/auth/signup），由 API 层统一处理。
      await MemosApiServiceFixed(baseUrl: normalizedUrl).register(
        username: username,
        password: password,
      );

      debugPrint('AppProvider: 注册成功，尝试自动登录');
      final loginResult = await loginWithPassword(
        serverUrl,
        username,
        password,
        remember: remember,
      );
      if (loginResult.$1) {
        debugPrint('AppProvider: 注册并登录成功');
        return (true, null);
      }
      debugPrint('AppProvider: 注册成功但自动登录失败: ${loginResult.$2}');
      return (false, '注册成功，请手动登录');
    } on MemosApiException catch (e) {
      debugPrint('AppProvider: 注册失败: $e');
      final serverMessage = e.message;
      final lower = serverMessage.toLowerCase();
      final String userFriendlyMessage;
      switch (e.statusCode) {
        case 400:
          if (lower.contains('invalid username')) {
            userFriendlyMessage = '用户名格式不正确\n只能包含字母、数字、下划线和连字符';
          } else if (lower.contains('username') && lower.contains('exists')) {
            userFriendlyMessage = '用户名已存在，请选择其他用户名';
          } else if (lower.contains('password')) {
            userFriendlyMessage = '密码不符合要求，请重新设置';
          } else if (lower.contains('failed to create user')) {
            userFriendlyMessage = '创建用户失败，用户名可能已存在';
          } else {
            userFriendlyMessage = '注册信息有误，请检查后重试';
          }
        case 401:
          if (lower.contains('password login is deactivated')) {
            userFriendlyMessage = '该服务器已禁用密码登录功能\n请联系管理员';
          } else {
            userFriendlyMessage = '注册功能已被管理员禁用，请联系管理员';
          }
        case 403:
          userFriendlyMessage = '注册功能已被管理员禁用，请联系管理员';
        case 409:
          userFriendlyMessage = '用户名已被占用，请选择其他用户名';
        case 429:
          userFriendlyMessage = '注册请求过于频繁，请稍后再试';
        case 500:
          if (lower.contains('failed to create user')) {
            userFriendlyMessage = '创建用户失败，可能是用户名已存在或服务器配置问题';
          } else if (lower.contains('failed to generate password hash')) {
            userFriendlyMessage = '密码处理失败，请重新尝试';
          } else {
            userFriendlyMessage = '服务器内部错误，请稍后重试或联系管理员';
          }
        case 503:
          userFriendlyMessage = '服务器暂时不可用，请稍后重试';
        default:
          userFriendlyMessage = '注册失败，请检查网络连接和服务器地址';
      }
      return (false, userFriendlyMessage);
    } on Object catch (e) {
      debugPrint('AppProvider: 注册异常: $e');
      final String userFriendlyMessage;
      if (e.toString().contains('SocketException') ||
          e.toString().contains('NetworkException')) {
        userFriendlyMessage = '网络连接失败，请检查网络设置';
      } else if (e.toString().contains('TimeoutException')) {
        userFriendlyMessage = '连接超时，请检查网络或稍后重试';
      } else if (e.toString().contains('FormatException') ||
          e.toString().contains('Invalid')) {
        userFriendlyMessage = '服务器响应格式错误，请检查服务器地址';
      } else if (e.toString().contains('HandshakeException') ||
          e.toString().contains('TlsException')) {
        userFriendlyMessage = 'SSL连接失败，请检查服务器证书';
      } else {
        userFriendlyMessage = '注册失败，请检查服务器地址和网络连接';
      }
      return (false, userFriendlyMessage);
    }
  }

  // 使用账号密码登录

  Future<(bool, String?)> loginWithToken(
    String serverUrl,
    String token, {
    bool remember = false,
  }) async {
    try {
      debugPrint('AppProvider: 尝试使用Token登录 - URL: $serverUrl');

      // 规范化URL（确保末尾没有斜杠）
      final normalizedUrl = serverUrl.endsWith('/')
          ? serverUrl.substring(0, serverUrl.length - 1)
          : serverUrl;

      debugPrint('AppProvider: 规范化后的URL: $normalizedUrl');

      // 初始化API服务
      _memosApiService = await ApiServiceFactory.createApiService(
        baseUrl: normalizedUrl,
        token: token,
      ) as MemosApiServiceFixed;

      // 初始化资源服务
      final serverVersion =
          await MemosApiServiceFixed.getServerVersion(normalizedUrl);
      _resourceService = MemosResourceService(
        baseUrl: normalizedUrl,
        token: token,
        serverVersion: serverVersion,
      );

      // 验证Token并获取用户信息（版本感知，由 MemosApiServiceFixed 自动处理）
      try {
        debugPrint('AppProvider: 验证Token并获取用户信息');
        final apiUser = await _memosApiService!.getUserInfo();

        final user = User(
          id: apiUser.id,
          username: apiUser.username,
          nickname: apiUser.nickname,
          email: apiUser.email,
          avatarUrl: apiUser.avatarUrl,
          role: apiUser.role,
          token: token,
          lastSyncTime: DateTime.now(),
        );

        debugPrint('AppProvider: 用户信息解析成功: ${user.username}');

        // 保存用户信息；token 只在记住登录时落盘
        await _preferencesService.saveUser(user, remember: remember);
        _user = user;

        // 更新配置
        final updatedConfig = _appConfig.copyWith(
          memosApiUrl: normalizedUrl,
          lastToken: remember ? token : null,
          updateLastToken: true,
          lastServerUrl: normalizedUrl,
          rememberLogin: remember,
          autoLogin: remember,
          isLocalMode: false,
        );
        _incrementalSyncService = null;
        await updateConfig(updatedConfig);

        debugPrint('AppProvider: Token登录成功');

        // 🖼️ 预加载用户头像（提升用户体验）
        _preloadUserAvatarAsync();

        // 检查本地是否有未同步笔记
        final hasLocalNotes = await hasLocalData();
        if (hasLocalNotes) {
          debugPrint('AppProvider: 检测到本地有笔记数据，需要同步');
        }

        return (true, null);
      } on Object catch (e, stackTrace) {
        debugPrint('AppProvider: 验证Token失败: $e');
        debugPrint('AppProvider: 错误堆栈: $stackTrace');
        throw Exception('验证Token失败: $e');
      }
    } on Object catch (e, stackTrace) {
      debugPrint('AppProvider: Token登录失败: $e');
      debugPrint('AppProvider: 错误堆栈: $stackTrace');
      return (false, e.toString());
    }
  }

  // 登录后检查本地数据并提示用户是否需要同步

  Future<void> switchToLocalMode() async {
    _appConfig = _appConfig.copyWith(isLocalMode: true);
    await _preferencesService.saveAppConfig(_appConfig);
    notifyListeners();
  }

  // 退出登录
  Future<(bool, String?)> logout({
    bool force = false,
    bool keepLocalData = true,
  }) async {
    if (!force) {
      _setLoading(true);
    } else {
      // 设置同步状态
      _setSyncUi(syncing: true, message: '正在处理退出登录...');
    }

    try {
      // 检查是否有未同步的笔记
      if (!force && !_appConfig.isLocalMode && isLoggedIn) {
        final unsyncedNotes = _excludePendingDeletedNotes(
          await _databaseService.getUnsyncedNotes(),
        );
        if (unsyncedNotes.isNotEmpty) {
          _setLoading(false);
          return (
            false,
            '有${unsyncedNotes.length}条笔记未同步到云端，退出登录后这些笔记将无法同步。确定要退出吗？'
          );
        }
      }

      // 如果不保留本地数据，则清空数据库
      if (!keepLocalData) {
        _setSyncMessage('清空本地数据库...');

        debugPrint('AppProvider: 清空本地数据库');
        await _databaseService.clearAllNotes();
      } else {
        _setSyncMessage('保存本地数据...');

        debugPrint('AppProvider: 保留本地数据');
      }

      // 取消同步定时器
      _syncTimer?.cancel();
      _syncTimer = null;

      // 🔐 在清除本地信息前，先撤销服务器端的token
      if (_memosApiService != null && !_appConfig.isLocalMode) {
        _setSyncMessage('撤销服务器token...');

        try {
          await _memosApiService!.logout();
          if (kDebugMode) {
            debugPrint('AppProvider: 服务器token撤销成功');
          }
        } on Object catch (e) {
          if (kDebugMode) {
            debugPrint('AppProvider: 服务器token撤销失败: $e');
          }
          // 继续执行，不阻塞登出流程
        }
      }

      // 清除用户信息
      _user = null;
      await _preferencesService.clearUser();

      _setSyncMessage('清除登录信息...');

      // 🔐 总是清除 token（退出登录后不应该自动登录）
      // 但如果之前选择了"记住密码"，保留 username 和 password
      final rememberLogin = _appConfig.rememberLogin;

      if (rememberLogin) {
        // 只清除 token，保留服务器地址、username 和 password
        await _preferencesService.clearAuthTokens();
        debugPrint('AppProvider: 已清除 token，保留用户名和密码');
      } else {
        // 清除所有登录信息（包括 username、password、token）
        await _preferencesService.clearAllSecureData();
        debugPrint('AppProvider: 已清除所有登录信息');
      }

      _setSyncMessage('更新配置...');

      // 更新配置为本地模式，不保留 token（显式清除，防 saveAppConfig 复活）
      _appConfig = _appConfig.copyWith(
        isLocalMode: true,
        rememberLogin: rememberLogin,
        autoLogin: false,
        updateLastToken: true,
        lastUsername: rememberLogin ? _appConfig.lastUsername : null,
        updateLastUsername: true,
        lastServerUrl: rememberLogin ? _appConfig.lastServerUrl : null,
        updateLastServerUrl: true,
      );
      _incrementalSyncService = null;
      await _preferencesService.saveAppConfig(_appConfig);

      // 清除API服务
      _memosApiService = null;

      // 重新加载本地笔记
      if (keepLocalData) {
        _setSyncMessage('加载本地笔记...');

        await loadNotesFromLocal();
      } else {
        _notes = [];
      }

      _setSyncMessage('退出登录完成');

      // 延迟一点时间再清除同步状态
      Future.delayed(const Duration(milliseconds: 500), () {
        if (mounted) {
          _setSyncUi(syncing: false);
        }
      });

      return (true, null);
    } on Object catch (e) {
      debugPrint('退出登录失败: $e');

      _setSyncMessage('退出登录失败: ${sync_status.shortFirstLine(e)}');

      // 延迟一点时间再清除同步状态
      Future.delayed(const Duration(milliseconds: 1500), () {
        if (mounted) {
          _setSyncUi(syncing: false, notify: false);
          _setLoading(false);
          notifyListeners();
        }
      });

      return (false, '退出登录失败: $e');
    } finally {
      if (!force) {
        _setLoading(false);
      }
    }
  }

  // 仅获取服务器数据

  Future<bool> updateUserInfo({
    String? nickname,
    String? email,
    String? avatarUrl,
    String? description,
  }) async {
    if (!isLoggedIn || _memosApiService == null || _user == null) {
      return false;
    }

    _setLoading(true);

    try {
      // 使用Memos API更新用户信息
      final updatedUser = await _memosApiService!.updateUserInfo(
        nickname: nickname,
        email: email,
        avatarUrl: avatarUrl,
        description: description,
      );

      // 更新本地用户信息
      _user = updatedUser;
      await _preferencesService.saveUser(
        _user!,
        remember: _appConfig.rememberLogin,
      );

      notifyListeners();
      return true;
    } on Object catch (e) {
      debugPrint('更新用户信息失败: $e');
      return false;
    } finally {
      _setLoading(false);
    }
  }

  Future<bool> updatePassword({
    required String currentPassword,
    required String newPassword,
  }) async {
    if (!isLoggedIn || _memosApiService == null || _user == null) {
      return false;
    }

    _setLoading(true);
    try {
      return await _memosApiService!.updatePassword(
        currentPassword: currentPassword,
        newPassword: newPassword,
      );
    } on Object catch (e) {
      debugPrint('更新密码失败: $e');
      return false;
    } finally {
      _setLoading(false);
    }
  }

  // 保存登录信息
  Future<void> saveLoginInfo(
    String server,
    String usernameOrToken, {
    String? token,
    String? password,
  }) async {
    debugPrint('AppProvider: 保存登录信息 - 服务器: $server');
    // 规范化URL（确保末尾没有斜杠）
    final normalizedUrl =
        server.endsWith('/') ? server.substring(0, server.length - 1) : server;

    // 生成一个刷新令牌（这里只是为了满足接口要求）
    final refreshToken = const Uuid().v4();

    // 如果提供了token参数，则usernameOrToken是用户名，否则是token（兼容旧版本）
    if (token != null) {
      // 新版本：保存用户名和token
      await _preferencesService.saveLoginInfo(
        token: token,
        refreshToken: refreshToken,
        serverUrl: normalizedUrl,
        username: usernameOrToken, // 这里是用户名
        password: password, // 保存密码（如果提供）
      );

      // 同时更新AppConfig
      final updatedConfig = _appConfig.copyWith(
        memosApiUrl: normalizedUrl,
        lastToken: token,
        lastUsername: usernameOrToken,
        lastServerUrl: normalizedUrl,
        rememberLogin: true,
      );
      await updateConfig(updatedConfig);
    } else {
      // 旧版本：usernameOrToken是token
      await _preferencesService.saveLoginInfo(
        token: usernameOrToken,
        refreshToken: refreshToken,
        serverUrl: normalizedUrl,
      );

      // 同时更新AppConfig
      final updatedConfig = _appConfig.copyWith(
        memosApiUrl: normalizedUrl,
        lastToken: usernameOrToken,
        lastServerUrl: normalizedUrl,
        rememberLogin: true,
      );
      await updateConfig(updatedConfig);
    }
  }

  // 清除登录信息
  Future<void> clearLoginInfo() async {
    await _preferencesService.clearLoginInfo();
  }

  // 获取保存的服务器地址
  Future<String?> getSavedServer() async =>
      _preferencesService.getSavedServer();

  // 获取保存的Token
  Future<String?> getSavedToken() async => _preferencesService.getSavedToken();

  // 获取保存的用户名
  Future<String?> getSavedUsername() async =>
      _preferencesService.getSavedUsername();

  // 获取保存的密码
  Future<String?> getSavedPassword() async =>
      _preferencesService.getSavedPassword();

  // 启动自动同步

  Future<void> setLocalMode(bool enabled) async {
    debugPrint('AppProvider: 设置本地模式: $enabled');

    if (enabled) {
      // 启用本地模式
      _user = User(
        id: 'local_user',
        username: '本地用户',
        email: '',
        avatarUrl: '',
      );

      // 清除API服务连接
      _memosApiService = null;
      _resourceService = null;
      _incrementalSyncService = null;

      // 停止同步定时器
      _syncTimer?.cancel();
      _syncTimer = null;

      // 更新应用配置为本地模式
      _appConfig = _appConfig.copyWith(isLocalMode: true);
      await _preferencesService.saveAppConfig(_appConfig);

      // 初始化数据库
      await _databaseService.database;

      // 加载本地数据
      await loadNotesFromLocal();

      debugPrint('AppProvider: 本地模式已启用');
    } else {
      // 禁用本地模式
      _appConfig = _appConfig.copyWith(isLocalMode: false);
      await _preferencesService.saveAppConfig(_appConfig);
      _user = null;
      debugPrint('AppProvider: 本地模式已禁用');
    }

    notifyListeners();
  }

  // 设置当前用户
  Future<void> setUser(User user) async {
    _user = user;
    await _preferencesService.saveUser(
      user,
      remember: _appConfig.rememberLogin,
    );
    notifyListeners();
  }

  /// 在后台初始化API服务，不阻塞启动流程
  Future<void> _initializeApiServiceInBackground() async {
    if (_memosApiService != null) {
      return;
    }

    // 检查是否启用自动登录
    if (!_appConfig.autoLogin) {
      if (kDebugMode) {
        debugPrint('AppProvider: 未启用自动登录，跳过自动登录');
      }
      return;
    }

    // 检查是否有保存的token和服务器信息
    final savedServerUrl = _appConfig.lastServerUrl ?? _user?.serverUrl;
    final savedToken = _appConfig.lastToken ?? _user?.token;

    if (savedServerUrl == null || savedToken == null) {
      if (kDebugMode) {
        debugPrint('AppProvider: 缺少保存的服务器信息或token，跳过自动登录');
      }
      return;
    }

    try {
      if (kDebugMode) {
        debugPrint('AppProvider: 开始验证保存的token并尝试自动登录');
      }

      // 尝试使用保存的token自动登录
      final loginResult =
          await loginWithToken(savedServerUrl, savedToken, remember: true);

      if (loginResult.$1) {
        if (kDebugMode) {
          debugPrint('AppProvider: 自动登录成功');
        }

        // 初始化API服务
        _memosApiService = await ApiServiceFactory.createApiService(
          baseUrl: savedServerUrl,
          token: savedToken,
        ) as MemosApiServiceFixed;

        // 增量同步服务在下次下拉刷新时按当前服务器/token 重建
        _incrementalSyncService = null;

        _resourceService = MemosResourceService(
          baseUrl: savedServerUrl,
          token: savedToken,
          serverVersion: await MemosApiServiceFixed.getServerVersion(
            savedServerUrl,
          ),
        );

        // 更新应用配置为在线模式
        if (_appConfig.isLocalMode) {
          if (kDebugMode) {
            debugPrint('AppProvider: 切换到在线模式');
          }
          _appConfig = _appConfig.copyWith(isLocalMode: false);
          await _preferencesService.saveAppConfig(_appConfig);
        }

        if (kDebugMode) {
          debugPrint('AppProvider: API服务和资源服务初始化成功');
        }

        // 启动自动同步
        startAutoSync();

        notifyListeners();
      } else {
        if (kDebugMode) {
          debugPrint('AppProvider: 自动登录失败: ${loginResult.$2}，清除保存的登录信息');
        }

        // Token无效，清除保存的登录信息
        await _preferencesService.clearAuthTokens();
        _user = null;
        _appConfig = _appConfig.copyWith(
          autoLogin: false,
          updateLastToken: true,
        );
        await _preferencesService.saveAppConfig(_appConfig);
        notifyListeners();
      }
    } on Object catch (e) {
      if (kDebugMode) {
        debugPrint('AppProvider: 自动登录过程中发生异常: $e');
      }

      // 发生异常时清除保存的登录信息
      try {
        await _preferencesService.clearAuthTokens();
        _user = null;
        _appConfig = _appConfig.copyWith(
          autoLogin: false,
          updateLastToken: true,
        );
        await _preferencesService.saveAppConfig(_appConfig);
        notifyListeners();
      } on Object catch (clearError) {
        if (kDebugMode) {
          debugPrint('AppProvider: 清除登录信息时发生异常: $clearError');
        }
      }
    }
  }

  /// 确保API服务已初始化
  /// 这个方法会快速检查并重新初始化API服务，避免重复的UI更新
  Future<void> _ensureApiServiceInitialized() async {
    if (_memosApiService != null) {
      return;
    }

    // 只在真正需要初始化时才显示消息
    _syncMessage = '初始化API服务...';
    notifyListeners();

    if (kDebugMode) {
      debugPrint('AppProvider: API服务未初始化，尝试重新初始化');
    }

    try {
      // 优先使用当前用户的Token
      if (_appConfig.memosApiUrl != null && _user?.token != null) {
        if (kDebugMode) {
          debugPrint('AppProvider: 使用当前用户Token初始化API服务');
        }
        _memosApiService = await ApiServiceFactory.createApiService(
          baseUrl: _appConfig.memosApiUrl!,
          token: _user!.token,
        ) as MemosApiServiceFixed;

        // 同时初始化资源服务
        _resourceService = MemosResourceService(
          baseUrl: _appConfig.memosApiUrl!,
          token: _user!.token,
          serverVersion: await MemosApiServiceFixed.getServerVersion(
            _appConfig.memosApiUrl!,
          ),
        );
      }
      // 备用：使用上次保存的Token
      else if (_appConfig.memosApiUrl != null && _appConfig.lastToken != null) {
        if (kDebugMode) {
          debugPrint('AppProvider: 使用上次的Token初始化API服务');
        }
        _memosApiService = await ApiServiceFactory.createApiService(
          baseUrl: _appConfig.memosApiUrl!,
          token: _appConfig.lastToken,
        ) as MemosApiServiceFixed;

        // 同时初始化资源服务
        _resourceService = MemosResourceService(
          baseUrl: _appConfig.memosApiUrl!,
          token: _appConfig.lastToken,
          serverVersion: await MemosApiServiceFixed.getServerVersion(
            _appConfig.memosApiUrl!,
          ),
        );
      }

      if (_memosApiService == null) {
        throw Exception('API服务初始化失败：缺少必要的配置信息');
      }

      if (kDebugMode) {
        debugPrint('AppProvider: API服务重新初始化成功');
      }
    } on Object catch (e) {
      if (kDebugMode) {
        debugPrint('AppProvider: API服务初始化失败: $e');
      }
      final reason =
          e.toString().replaceFirst('Exception: ', '').split('\n').first;
      throw Exception('API服务初始化失败：$reason');
    }
  }

  // 处理笔记中的引用关系

  Future<void> _handleTokenExpired() async {
    try {
      if (kDebugMode) {
        debugPrint('AppProvider: 处理Token过期，清除登录状态');
      }

      // 1. 停止自动同步
      stopAutoSync();

      // 2. 尝试撤销过期的token（尽力而为）
      if (_memosApiService != null) {
        try {
          await _memosApiService!.logout();
          if (kDebugMode) {
            debugPrint('AppProvider: 过期token撤销成功');
          }
        } on Object catch (e) {
          if (kDebugMode) {
            debugPrint('AppProvider: 过期token撤销失败: $e');
          }
          // 继续执行，因为token已经过期
        }
      }

      // 3. 清除API服务
      _memosApiService = null;
      _resourceService = null;

      // 4. 清除 token（保留记住的账号密码供重新登录预填）
      await _preferencesService.clearAuthTokens();
      await _preferencesService.clearUser();
      _user = null;
      _incrementalSyncService = null;

      // 5. 更新应用配置，切换到本地模式并显式清除 token
      _appConfig = _appConfig.copyWith(
        isLocalMode: true,
        autoLogin: false, // 禁用自动登录
        updateLastToken: true,
      );
      await _preferencesService.saveAppConfig(_appConfig);

      // 6. 设置同步消息提示用户
      _syncMessage = 'Token已过期，请重新登录';
      _isSyncing = false;

      // 7. 通知UI更新
      notifyListeners();

      if (kDebugMode) {
        debugPrint('AppProvider: Token过期处理完成，已切换到本地模式');
      }
    } on Object catch (e) {
      if (kDebugMode) {
        debugPrint('AppProvider: 处理Token过期时发生错误: $e');
      }
    }
  }

  // 🖼️ 异步预加载用户头像
  void _preloadUserAvatarAsync() {
    if (_user?.avatarUrl == null || _user!.avatarUrl!.trim().isEmpty) {
      return; // 没有头像URL，无需预加载
    }

    // 在微任务中执行预加载，避免阻塞主线程
    Future.microtask(() async {
      try {
        // 使用NavigatorState获取context，但只在widget树构建完成后
        final context = NavigatorKey.currentContext;
        if (context != null && context.mounted && _user != null) {
          debugPrint('AppProvider: 开始预加载用户头像');
          await AvatarPreloader.preloadUserAvatar(context, _user!);
        }
      } on Object catch (e) {
        // 预加载失败不影响正常功能
        debugPrint('AppProvider: 头像预加载失败（不影响正常使用）: $e');
      }
    });
  }

  // ==================== 提醒管理功能 ====================

  /// 为笔记设置提醒时间
}
