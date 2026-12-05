import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:inkroot/config/app_config.dart' as Config;
import 'package:inkroot/models/app_config_model.dart';
import 'package:inkroot/models/user_model.dart';
import 'package:shared_preferences/shared_preferences.dart';

class PreferencesService {
  factory PreferencesService() => _instance;

  PreferencesService._internal() : _storage = _defaultStorage;

  /// Test seam: inject an in-memory secure-storage fake.
  @visibleForTesting
  PreferencesService.forTesting(FlutterSecureStorage storage)
      : _storage = storage;

  static final PreferencesService _instance = PreferencesService._internal();

  // 🚀 使用统一配置管理（向后兼容，值不变）
  static const String _configKey = Config.AppConfig.prefKeyAppConfig;
  static const String _userKey = Config.AppConfig.prefKeyUserInfo;
  static const String _firstLaunchKey = Config.AppConfig.prefKeyFirstLaunch;

  // 安全存储相关的key
  static const String _authTokenKey = Config.AppConfig.prefKeyAuthToken;
  static const String _refreshTokenKey = Config.AppConfig.prefKeyRefreshToken;
  static const String _serverUrlKey = Config.AppConfig.prefKeyServerUrl;
  static const String _usernameKey = Config.AppConfig.prefKeyUsername;
  static const String _passwordKey = Config.AppConfig.prefKeyPassword;
  static const String _aiApiKeySecureKey = 'ai_api_key';
  static const String _iflytekApiKeySecureKey = 'iflytek_api_key';
  static const String _iflytekApiSecretSecureKey = 'iflytek_api_secret';
  static const String _webDavPasswordSecureKey = 'webdav_password';

  // 🎯 大厂标准：服务器选择偏好（登录/注册页共享）
  static const String _useCustomServerKey = 'use_custom_server';
  static const String _customServerUrlKey = 'custom_server_url';

  // 🔒 安全存储配置：卸载时自动清除数据（符合银行App标准）
  final FlutterSecureStorage _storage;

  static const _defaultStorage = FlutterSecureStorage(
    iOptions: IOSOptions(
      accessibility: KeychainAccessibility.first_unlock,
      // 🔥 关键：设置为 true，卸载时自动删除 Keychain 数据
      accountName: 'com.inkroot.app',
    ),
    aOptions: AndroidOptions(
      encryptedSharedPreferences: true,
    ),
  );

  // 保存应用配置
  Future<void> saveAppConfig(AppConfig config) async {
    final prefs = await SharedPreferences.getInstance();
    await _persistSensitiveAppConfigFields(config);
    final configJson = jsonEncode(_sanitizedAppConfigJson(config));
    await prefs.setString(_configKey, configJson);
  }

  /// 加载应用配置
  Future<AppConfig> loadAppConfig() async {
    final prefs = await SharedPreferences.getInstance();

    // 尝试从JSON中加载完整配置
    final configJson = prefs.getString(_configKey);
    if (configJson != null && configJson.isNotEmpty) {
      try {
        final decoded = jsonDecode(configJson);
        if (decoded is Map<String, dynamic>) {
          final config = AppConfig.fromJson(decoded);
          final resolvedConfig = await _withSecureAppConfigFields(config);
          await _migrateLegacySensitiveAppConfigFields(decoded, resolvedConfig);
          return resolvedConfig;
        }
      } on Object catch (e) {
        debugPrint('解析配置JSON失败: $e');
        // 如果解析失败，继续使用单独的键
      }
    }

    // 回退到使用单独的键
    final fallbackConfig = AppConfig(
      isLocalMode: prefs.getBool('isLocalMode') ?? false,
      memosApiUrl: prefs.getString('memosApiUrl'),
      lastToken: await getSavedToken() ?? prefs.getString('lastToken'),
      lastServerUrl: prefs.getString('lastServerUrl'),
      rememberLogin: prefs.getBool('rememberLogin') ?? false,
      autoSyncEnabled: prefs.getBool('autoSyncEnabled') ?? false,
      syncInterval: prefs.getInt('syncInterval') ?? 300,
      isDarkMode: prefs.getBool('isDarkMode') ?? false,
      themeMode: prefs.getString('themeMode') ?? 'default',
    );
    await _persistSensitiveAppConfigFields(fallbackConfig);
    return _withSecureAppConfigFields(fallbackConfig);
  }

  Map<String, dynamic> _sanitizedAppConfigJson(AppConfig config) {
    final json = config.toJson();
    json['lastToken'] = null;
    json['aiApiKey'] = null;
    json['iflytekApiKey'] = null;
    json['iflytekApiSecret'] = null;
    return json;
  }

  Future<void> _persistSensitiveAppConfigFields(AppConfig config) async {
    final token = config.lastToken?.trim();
    if (token != null && token.isNotEmpty) {
      await _storage.write(key: _authTokenKey, value: token);
    } else {
      // Symmetric with the AI/iFlytek keys below: a config without a
      // token must clear the stored one, otherwise logout resurrects it
      // on the next saveAppConfig.
      await _storage.delete(key: _authTokenKey);
    }

    final aiApiKey = config.aiApiKey?.trim();
    if (aiApiKey != null && aiApiKey.isNotEmpty) {
      await _storage.write(key: _aiApiKeySecureKey, value: aiApiKey);
    } else {
      await _storage.delete(key: _aiApiKeySecureKey);
    }

    final iflytekApiKey = config.iflytekApiKey?.trim();
    if (iflytekApiKey != null && iflytekApiKey.isNotEmpty) {
      await _storage.write(
        key: _iflytekApiKeySecureKey,
        value: iflytekApiKey,
      );
    } else {
      await _storage.delete(key: _iflytekApiKeySecureKey);
    }

    final iflytekApiSecret = config.iflytekApiSecret?.trim();
    if (iflytekApiSecret != null && iflytekApiSecret.isNotEmpty) {
      await _storage.write(
        key: _iflytekApiSecretSecureKey,
        value: iflytekApiSecret,
      );
    } else {
      await _storage.delete(key: _iflytekApiSecretSecureKey);
    }
  }

  Future<AppConfig> _withSecureAppConfigFields(AppConfig config) async {
    final results = await Future.wait([
      _storage.read(key: _authTokenKey),
      _storage.read(key: _aiApiKeySecureKey),
      _storage.read(key: _iflytekApiKeySecureKey),
      _storage.read(key: _iflytekApiSecretSecureKey),
    ]);

    final token = results[0];
    final aiApiKey = results[1];
    final iflytekApiKey = results[2];
    final iflytekApiSecret = results[3];
    final hasToken = token?.isNotEmpty ?? false;
    final hasAiApiKey = aiApiKey?.isNotEmpty ?? false;
    final hasIflytekApiKey = iflytekApiKey?.isNotEmpty ?? false;
    final hasIflytekApiSecret = iflytekApiSecret?.isNotEmpty ?? false;
    return config.copyWith(
      lastToken: hasToken ? token : config.lastToken,
      aiApiKey: hasAiApiKey ? aiApiKey : config.aiApiKey,
      updateAiApiKey: hasAiApiKey,
      iflytekApiKey: hasIflytekApiKey ? iflytekApiKey : config.iflytekApiKey,
      iflytekApiSecret:
          hasIflytekApiSecret ? iflytekApiSecret : config.iflytekApiSecret,
      updateIflytekApiKey: hasIflytekApiKey,
      updateIflytekApiSecret: hasIflytekApiSecret,
    );
  }

  Future<void> _migrateLegacySensitiveAppConfigFields(
    Map<String, dynamic> rawJson,
    AppConfig resolvedConfig,
  ) async {
    if (rawJson['lastToken'] == null &&
        rawJson['aiApiKey'] == null &&
        rawJson['iflytekApiKey'] == null &&
        rawJson['iflytekApiSecret'] == null) {
      return;
    }

    await _persistSensitiveAppConfigFields(resolvedConfig);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      _configKey,
      jsonEncode(_sanitizedAppConfigJson(resolvedConfig)),
    );
  }

  /// 保存用户信息。Token 只在 [remember] 为 true 时落盘；
  /// 不记住登录时显式删除已存 token，避免旧 token 被复活。
  Future<void> saveUser(User user, {bool remember = false}) async {
    final prefs = await SharedPreferences.getInstance();
    final token = user.token?.trim();
    if (remember && token != null && token.isNotEmpty) {
      await _storage.write(key: _authTokenKey, value: token);
    } else if (!remember) {
      await _storage.delete(key: _authTokenKey);
    }
    final userJson = jsonEncode(user.toJson());
    await prefs.setString(_userKey, userJson);
  }

  // 获取用户信息
  Future<User?> getUser() async {
    final prefs = await SharedPreferences.getInstance();
    final userJson = prefs.getString(_userKey);

    if (userJson != null) {
      final decoded = jsonDecode(userJson);
      if (decoded is Map<String, dynamic>) {
        var user = User.fromJson(decoded);
        final legacyToken = decoded['token']?.toString();
        final storedToken = await _storage.read(key: _authTokenKey);
        final token = (storedToken != null && storedToken.isNotEmpty)
            ? storedToken
            : legacyToken;
        if (legacyToken != null && legacyToken.isNotEmpty) {
          await _storage.write(key: _authTokenKey, value: legacyToken);
          await prefs.setString(_userKey, jsonEncode(user.toJson()));
        }
        if (token != null && token.isNotEmpty) {
          user = user.copyWith(token: token);
        }
        return user;
      }
    }

    return null;
  }

  // 清除用户信息（退出登录时使用）
  Future<void> clearUser() async {
    final prefs = await SharedPreferences.getInstance();
    await Future.wait([
      prefs.remove(_userKey),
      _storage.delete(key: _authTokenKey),
      _storage.delete(key: _refreshTokenKey),
    ]);
  }

  // 检查是否是第一次启动应用
  Future<bool> isFirstLaunch() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_firstLaunchKey) ?? true;
  }

  // 设置非首次启动
  Future<void> setNotFirstLaunch() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_firstLaunchKey, false);
  }

  // 更新主题模式
  Future<void> updateThemeMode(bool isDarkMode) async {
    var config =
        await loadAppConfig(); // Changed from getAppConfig to loadAppConfig
    config = config.copyWith(isDarkMode: isDarkMode);
    await saveAppConfig(config);
  }

  // 更新使用模式（本地/云端）
  Future<void> updateUseMode(bool isLocalMode) async {
    var config =
        await loadAppConfig(); // Changed from getAppConfig to loadAppConfig
    config = config.copyWith(isLocalMode: isLocalMode);
    await saveAppConfig(config);
  }

  // 更新API URL
  Future<void> updateApiUrl(String apiUrl) async {
    var config =
        await loadAppConfig(); // Changed from getAppConfig to loadAppConfig
    config = config.copyWith(memosApiUrl: apiUrl);
    await saveAppConfig(config);
  }

  // 更新自动同步设置
  Future<void> updateAutoSync(bool enabled, [int? interval]) async {
    final config = await loadAppConfig();
    final updatedConfig = config.copyWith(
      autoSyncEnabled: enabled,
      syncInterval: interval ?? config.syncInterval,
    );
    await saveAppConfig(updatedConfig);
  }

  // 隐私政策相关
  static const String _privacyPolicyKey = Config.AppConfig.prefKeyPrivacyPolicy;
  static const String _legalAcceptedVersionKey =
      Config.AppConfig.prefKeyLegalAcceptedVersion;
  static const String _legalAcceptedAtKey =
      Config.AppConfig.prefKeyLegalAcceptedAt;

  // 检查是否已同意隐私政策
  Future<bool> hasAgreedToPrivacyPolicy() async {
    final prefs = await SharedPreferences.getInstance();
    final hasAgreed = prefs.getBool(_privacyPolicyKey) ?? false;
    final acceptedVersion = prefs.getString(_legalAcceptedVersionKey);
    return hasAgreed &&
        acceptedVersion == Config.AppConfig.legalDocumentVersion;
  }

  // 设置隐私政策同意状态
  Future<void> setPrivacyPolicyAgreed(bool agreed) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_privacyPolicyKey, agreed);
    if (agreed) {
      await prefs.setString(
        _legalAcceptedVersionKey,
        Config.AppConfig.legalDocumentVersion,
      );
      await prefs.setString(
        _legalAcceptedAtKey,
        DateTime.now().toIso8601String(),
      );
    } else {
      await prefs.remove(_legalAcceptedVersionKey);
      await prefs.remove(_legalAcceptedAtKey);
    }
  }

  // 保存登录信息
  Future<void> saveLoginInfo({
    required String token,
    required String refreshToken,
    required String serverUrl,
    String? username,
    String? password,
  }) async {
    final futures = [
      _storage.write(key: _authTokenKey, value: token),
      _storage.write(key: _refreshTokenKey, value: refreshToken),
      _storage.write(key: _serverUrlKey, value: serverUrl),
    ];

    if (username != null) {
      futures.add(_storage.write(key: _usernameKey, value: username));
    } else {
      futures.add(_storage.delete(key: _usernameKey));
    }

    if (password != null) {
      futures.add(_storage.write(key: _passwordKey, value: password));
    } else {
      futures.add(_storage.delete(key: _passwordKey));
    }

    await Future.wait(futures);
  }

  // 获取保存的登录信息
  Future<Map<String, String?>> getLoginInfo() async {
    final results = await Future.wait([
      _storage.read(key: _authTokenKey),
      _storage.read(key: _refreshTokenKey),
      _storage.read(key: _serverUrlKey),
    ]);

    return {
      'token': results[0],
      'refreshToken': results[1],
      'serverUrl': results[2],
    };
  }

  /// 只清除 auth/refresh token，保留服务器地址与记住的账号密码
  /// （退出登录但选择了记住密码时使用）。
  Future<void> clearAuthTokens() async {
    await Future.wait([
      _storage.delete(key: _authTokenKey),
      _storage.delete(key: _refreshTokenKey),
    ]);
  }

  /// 清除全部登录信息：token、refresh token、服务器地址、用户名、密码。
  /// 不触碰 AI / 讯飞 / WebDAV / Notion 等集成凭据。
  Future<void> clearLoginInfo() async {
    await Future.wait([
      _storage.delete(key: _authTokenKey),
      _storage.delete(key: _refreshTokenKey),
      _storage.delete(key: _serverUrlKey),
      _storage.delete(key: _usernameKey),
      _storage.delete(key: _passwordKey),
    ]);
  }

  /// 清除登录相关的安全存储（按 key 精确删除）。
  ///
  /// 历史实现用 deleteAll()，会误删 AI key、讯飞 secret、WebDAV 密码、
  /// Notion token 等集成凭据；现在只删登录类 key。
  Future<void> clearAllSecureData() async {
    try {
      await clearLoginInfo();
      debugPrint('🗑️ [Security] 已清除登录类 Keychain 数据（保留集成凭据）');
    } on Object catch (e) {
      debugPrint('⚠️  [Security] 清除 Keychain 数据失败: $e');
    }
  }

  // 检查是否有保存的登录信息
  Future<bool> hasLoginInfo() async {
    final token = await _storage.read(key: _authTokenKey);
    final refreshToken = await _storage.read(key: _refreshTokenKey);
    return token != null && refreshToken != null;
  }

  // 获取保存的服务器地址
  Future<String?> getSavedServer() async => _storage.read(key: _serverUrlKey);

  // 获取保存的Token
  Future<String?> getSavedToken() async => _storage.read(key: _authTokenKey);

  // 获取保存的用户名
  Future<String?> getSavedUsername() async => _storage.read(key: _usernameKey);

  // 获取保存的密码
  Future<String?> getSavedPassword() async => _storage.read(key: _passwordKey);

  Future<void> saveWebDavPassword(String password) async {
    if (password.trim().isEmpty) {
      await _storage.delete(key: _webDavPasswordSecureKey);
      return;
    }
    await _storage.write(key: _webDavPasswordSecureKey, value: password);
  }

  Future<String?> getWebDavPassword() async =>
      _storage.read(key: _webDavPasswordSecureKey);

  Future<void> deleteWebDavPassword() async =>
      _storage.delete(key: _webDavPasswordSecureKey);

  // ========================================
  // 🎯 大厂标准：服务器选择偏好管理（登录/注册页共享）
  // ========================================

  /// 保存是否使用自定义服务器的偏好
  Future<void> saveUseCustomServer(bool useCustom) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_useCustomServerKey, useCustom);
  }

  /// 获取是否使用自定义服务器的偏好
  Future<bool> getUseCustomServer() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getBool(_useCustomServerKey) ?? false;
  }

  /// 保存自定义服务器地址
  Future<void> saveCustomServerUrl(String url) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_customServerUrlKey, url);
  }

  /// 获取自定义服务器地址
  Future<String?> getCustomServerUrl() async {
    final prefs = await SharedPreferences.getInstance();
    return prefs.getString(_customServerUrlKey);
  }

  // 保存导出历史
  Future<void> saveExportHistory(
    String fileName,
    int count,
    String format,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    final history = await getExportHistory();

    // 添加新记录
    history.insert(0, {
      'date': DateTime.now().toIso8601String(),
      'fileName': fileName,
      'count': count,
      'format': format,
    });

    // 保留最近50条记录
    if (history.length > 50) {
      history.removeRange(50, history.length);
    }

    // 保存历史记录
    await prefs.setString('export_history', jsonEncode(history));
  }

  // 获取导出历史
  Future<List<Map<String, dynamic>>> getExportHistory() async {
    final prefs = await SharedPreferences.getInstance();
    final historyStr = prefs.getString('export_history');

    if (historyStr == null || historyStr.isEmpty) {
      return [];
    }

    try {
      final List<dynamic> decoded = jsonDecode(historyStr);
      return List<Map<String, dynamic>>.from(
        decoded.map((item) => Map<String, dynamic>.from(item)),
      );
    } on Object catch (e) {
      debugPrint('解析导出历史失败: $e');
      return [];
    }
  }

  // 保存导入历史
  Future<void> saveImportHistory(
    String source,
    int count,
    String format,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    final history = await getImportHistory();

    // 添加新记录
    history.insert(0, {
      'date': DateTime.now().toIso8601String(),
      'source': source,
      'count': count,
      'format': format,
    });

    // 保留最近50条记录
    if (history.length > 50) {
      history.removeRange(50, history.length);
    }

    // 保存历史记录
    await prefs.setString('import_history', jsonEncode(history));
  }

  // 获取导入历史
  Future<List<Map<String, dynamic>>> getImportHistory() async {
    final prefs = await SharedPreferences.getInstance();
    final historyStr = prefs.getString('import_history');

    if (historyStr == null || historyStr.isEmpty) {
      return [];
    }

    try {
      final List<dynamic> decoded = jsonDecode(historyStr);
      return List<Map<String, dynamic>>.from(
        decoded.map((item) => Map<String, dynamic>.from(item)),
      );
    } on Object catch (e) {
      debugPrint('解析导入历史失败: $e');
      return [];
    }
  }

  // 获取上次备份时间
  Future<DateTime?> getLastBackupTime() async {
    final prefs = await SharedPreferences.getInstance();
    final timeStr = prefs.getString('last_backup_time');

    if (timeStr == null || timeStr.isEmpty) {
      return null;
    }

    try {
      return DateTime.parse(timeStr);
    } on Object catch (e) {
      debugPrint('解析上次备份时间失败: $e');
      return null;
    }
  }

  // 保存备份时间
  Future<void> saveLastBackupTime() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('last_backup_time', DateTime.now().toIso8601String());
  }

  // 清除导入导出历史记录
  Future<void> clearImportExportHistory() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('import_history');
    await prefs.remove('export_history');
    await prefs.remove('last_backup_time');
  }

  // 清除所有应用设置（保留登录信息）
  Future<void> clearAllSettings({bool keepLoginInfo = true}) async {
    final prefs = await SharedPreferences.getInstance();

    // 如果需要保留登录信息，先保存它们
    String? token;
    String? refreshToken;
    String? serverUrl;
    if (keepLoginInfo) {
      token = await getSavedToken();
      refreshToken = prefs.getString('refresh_token');
      serverUrl = await getSavedServer();
    }

    // 获取所有键
    final keys = prefs.getKeys();

    // 保留的键列表（不清除这些键）
    final reservedKeys = [
      'first_launch',
      if (keepLoginInfo) ...[
        'auth_token',
        'refresh_token',
        'server_url',
      ],
    ];

    // 清除所有不在保留列表中的键
    for (final key in keys) {
      if (!reservedKeys.contains(key)) {
        await prefs.remove(key);
      }
    }

    // 如果需要保留登录信息，恢复它们
    if (keepLoginInfo && token != null && serverUrl != null) {
      await saveLoginInfo(
        token: token,
        refreshToken: refreshToken ?? '',
        serverUrl: serverUrl,
      );
    }
  }
}
