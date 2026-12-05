import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:inkroot/models/note_model.dart';
import 'package:inkroot/models/user_model.dart';
import 'package:inkroot/services/http/api_client.dart';
import 'package:inkroot/utils/server_url.dart';
import 'package:shared_preferences/shared_preferences.dart';

/// Token过期异常类
class TokenExpiredException implements Exception {
  TokenExpiredException(this.message);
  final String message;

  @override
  String toString() => 'TokenExpiredException: $message';
}

/// Memos API 请求失败（携带 HTTP 状态码与服务端消息）。
class MemosApiException implements Exception {
  MemosApiException(this.message, {this.statusCode});

  final String message;
  final int? statusCode;

  @override
  String toString() => statusCode == null
      ? 'MemosApiException: $message'
      : 'MemosApiException($statusCode): $message';
}

/// 服务端返回了 200，但响应体不符合预期 schema。
///
/// 这类响应绝不能被当作“成功空列表”——上层同步会据此删除本地
/// 已同步笔记（字段改名、代理返回空壳 JSON、200 返回 HTML 等）。
class MemosResponseFormatException extends MemosApiException {
  MemosResponseFormatException(super.message);
}

/// Memos 协议档位。版本号跨度大（0.21 → 0.31 → 26.11），
/// 不能只取 minor 段判断（26.11.3 的 minor 是 11，曾被打回旧版分支）。
enum MemosProtocolTier {
  /// v0.21.x：扁平登录体、body token、memo 单数路径。
  legacy21,

  /// v0.22–v0.25：扁平登录体、Set-Cookie token、memos 复数路径。
  cookie22To25,

  /// v0.26–v0.31：passwordCredentials 登录、accessToken、/api/v1 前缀。
  modern26To31,

  /// 26.10+：同 modern 协议，但 REST 前缀改为 /api（旧路径 410）。
  current26Plus,
}

/// 语义化服务器版本（major/minor/patch）。
class MemosServerVersion implements Comparable<MemosServerVersion> {
  const MemosServerVersion(this.major, this.minor, this.patch);

  final int major;
  final int minor;
  final int patch;

  /// 解析 "v0.29.1" / "0.29.1" / "26.11.3" / "0.29" 等形态；
  /// 无法解析返回 null（调用方不得把 null 当版本缓存）。
  static MemosServerVersion? tryParse(String? raw) {
    if (raw == null) {
      return null;
    }
    final match = RegExp(r'(\d+)\.(\d+)(?:\.(\d+))?').firstMatch(raw.trim());
    if (match == null) {
      return null;
    }
    return MemosServerVersion(
      int.parse(match.group(1)!),
      int.parse(match.group(2)!),
      int.parse(match.group(3) ?? '0'),
    );
  }

  MemosProtocolTier get tier {
    if (major >= 26) {
      return MemosProtocolTier.current26Plus;
    }
    if (major == 0 && minor >= 26) {
      return MemosProtocolTier.modern26To31;
    }
    if (major == 0 && minor >= 22) {
      return MemosProtocolTier.cookie22To25;
    }
    if (major == 0) {
      return MemosProtocolTier.legacy21;
    }
    // 未知未来大版本：按现行协议处理，不打回旧分支。
    return MemosProtocolTier.current26Plus;
  }

  /// REST 路径前缀：26.10+ 为 /api，其余 /api/v1。
  String get apiPrefix =>
      tier == MemosProtocolTier.current26Plus ? '/api' : '/api/v1';

  /// 旧代码的 int 版本编码兼容：0.x 用 minor，26.11 编码为 2611，
  /// 保证既有 `>= 27` 之类比较对新版本仍成立。
  int get legacyInt => major == 0 ? minor : major * 100 + minor;

  static MemosServerVersion fromLegacyInt(int value) {
    if (value >= 1000) {
      return MemosServerVersion(value ~/ 100, value % 100, 0);
    }
    return MemosServerVersion(0, value, 0);
  }

  bool get isAtLeast027 => major >= 26 || (major == 0 && minor >= 27);

  @override
  int compareTo(MemosServerVersion other) {
    if (major != other.major) {
      return major.compareTo(other.major);
    }
    if (minor != other.minor) {
      return minor.compareTo(other.minor);
    }
    return patch.compareTo(other.patch);
  }

  @override
  bool operator ==(Object other) =>
      other is MemosServerVersion &&
      major == other.major &&
      minor == other.minor &&
      patch == other.patch;

  @override
  int get hashCode => Object.hash(major, minor, patch);

  @override
  String toString() => '$major.$minor.$patch';
}

/// 服务器探测结果。设置页探活与登录前校验共用：
/// [version] 为 profile 端点返回的真版本（可持久化）；
/// 只有 [tierHint] 时表示 profile 不可达、仅由 auth 端点形状推断档位
/// （内存提示，不得持久化钉死）。
class MemosProbeResult {
  const MemosProbeResult({
    this.version,
    this.tierHint,
    this.profilePath,
  });

  final MemosServerVersion? version;
  final MemosProtocolTier? tierHint;

  /// 命中的 profile 路径（如 /api/v1/instance/profile），便于诊断。
  final String? profilePath;

  bool get isMemos => version != null || tierHint != null;

  MemosProtocolTier? get tier => version?.tier ?? tierHint;
}

typedef _AuthAttempt = ({
  MemosProtocolTier tier,
  Future<String> Function(String username, String password) signIn,
});

typedef _UserInfoAttempt = ({
  MemosProtocolTier tier,
  Future<User> Function() fetch,
});

/// Memos API service – compatible with v0.21.0 → v0.31.x and 26.10+.
///
/// | Version       | Login body               | Token location   | Prefix   | Memo path |
/// |---------------|--------------------------|------------------|----------|-----------|
/// | v0.21.0       | {username, password}     | Body: `token`    | /api/v1  | /memo     |
/// | v0.22–v0.25   | {username, password, …}  | Set-Cookie       | /api/v1  | /memos    |
/// | v0.26–v0.31   | {passwordCredentials:{…}}| Body: accessToken| /api/v1  | /memos    |
/// | 26.10+        | {passwordCredentials:{…}}| Body: accessToken| /api     | /memos    |
class MemosApiServiceFixed {
  MemosApiServiceFixed({
    required String baseUrl,
    this.token,
    this.requestTimeout = defaultRequestTimeout,
    this.probeTimeout = defaultProbeTimeout,
    this.retryBaseDelay = const Duration(milliseconds: 300),
    ApiClient? apiClient,
  })  : baseUrl = _normalizeOrRaw(baseUrl),
        _api = apiClient ??
            ApiClient(
              retryPolicy: ApiRetryPolicy(
                // ignore: avoid_redundant_argument_values
                maxAttempts: maxGetAttempts,
                baseDelay: retryBaseDelay,
              ),
            );

  /// 普通请求超时（统一底座 standard 档）。
  static const Duration defaultRequestTimeout = ApiTimeouts.standard;

  /// 版本探测超时（统一底座 probe 档）：探活要快失败。
  static const Duration defaultProbeTimeout = ApiTimeouts.probe;

  /// 幂等 GET 最大尝试次数（含首次），退避为 retryBaseDelay 的 2 的幂。
  static const int maxGetAttempts = 3;

  final String baseUrl;
  final String? token;
  final Duration requestTimeout;
  final Duration probeTimeout;
  final Duration retryBaseDelay;
  final ApiClient _api;

  // ── 版本缓存 ─────────────────────────────────────────────────────────────
  // 只缓存 profile 端点返回的真版本；协议回退成功/探活失败都不得
  // 覆盖或钉死版本（Issue #19：0.29 登录成功后缓存被降级成 26）。
  static final Map<String, MemosServerVersion> _versionCache = {};
  static final Map<String, MemosProtocolTier> _tierHintCache = {};
  static final Map<String, DateTime> _lastProbeAt = {};
  static const String _prefKeyPrefix = 'memos_server_version_v2_';
  static const Duration _refreshInterval = Duration(minutes: 10);

  static String _normalizeOrRaw(String url) {
    try {
      return normalizeServerUrl(url).url;
    } on FormatException {
      var raw = url.trim();
      while (raw.endsWith('/')) {
        raw = raw.substring(0, raw.length - 1);
      }
      return raw;
    }
  }

  /// 稳定缓存键：规范化 URL 的 sha256（旧版用 hashCode，跨运行不稳定）。
  static String _cacheKey(String normalizedUrl) =>
      '$_prefKeyPrefix${sha256.convert(utf8.encode(normalizedUrl))}';

  static Future<void> _persistVersion(
    String normalizedUrl,
    MemosServerVersion version,
  ) async {
    _versionCache[normalizedUrl] = version;
    _tierHintCache.remove(normalizedUrl);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_cacheKey(normalizedUrl), version.toString());
    } on Object catch (_) {}
  }

  /// 探测服务器：按新到旧试 profile 端点，校验响应体形状后才认定。
  ///
  /// 26.10+ → GET /api/instance/profile
  /// 0.25–0.31 → GET /api/v1/instance/profile
  /// 更旧 → GET /api/v1/workspace/profile、/api/v1/status
  /// profile 全失败时再用 auth 端点形状推断档位（仅内存提示）。
  /// [token] 供私有模式（0.30+）下 profile 需鉴权时使用。
  static Future<MemosProbeResult> probeServer(
    String baseUrl, {
    String? token,
    Duration? timeout,
    http.Client? client,
  }) async {
    final normalized = _normalizeOrRaw(baseUrl);
    final effectiveTimeout = timeout ?? defaultProbeTimeout;
    final headers = <String, String>{'Accept': 'application/json'};
    if (token != null && token.isNotEmpty) {
      headers['Authorization'] = 'Bearer $token';
    }
    _lastProbeAt[normalized] = DateTime.now();
    // 探测逐端点快失败，不重试（重试会拖住登录/设置页）。
    final api = ApiClient(client: client, retryPolicy: ApiRetryPolicy.none);
    try {
      return await _probeServerWith(
        api,
        normalized,
        headers,
        effectiveTimeout,
      );
    } finally {
      api.close();
    }
  }

  static Future<MemosProbeResult> _probeServerWith(
    ApiClient api,
    String normalized,
    Map<String, String> headers,
    Duration effectiveTimeout,
  ) async {
    for (final path in const [
      '/api/instance/profile',
      '/api/v1/instance/profile',
      '/api/v1/workspace/profile',
      '/api/v1/status',
    ]) {
      try {
        final resp = await api.get(
          Uri.parse('$normalized$path'),
          headers: headers,
          timeout: effectiveTimeout,
        );
        if (resp.statusCode != 200) {
          continue;
        }
        final version = _versionFromProfileBody(resp.body);
        if (version != null) {
          await _persistVersion(normalized, version);
          debugPrint('Memos server version detected: $version via $path');
          return MemosProbeResult(version: version, profilePath: path);
        }
        // 200 但 body 不是 profile 形状（SPA 兜底页/代理空壳）：继续试下一个。
      } on Object catch (_) {
        // 网络错误/超时：继续试下一个端点。
      }
    }

    // auth 端点形状提示：只证明档位，不证明确切版本，不持久化。
    final hint =
        await _probeTierHint(api, normalized, headers, effectiveTimeout);
    if (hint != null) {
      _tierHintCache[normalized] = hint;
    }
    return MemosProbeResult(tierHint: hint);
  }

  static MemosServerVersion? _versionFromProfileBody(String body) {
    try {
      final data = json.decode(body);
      if (data is! Map<String, dynamic>) {
        return null;
      }
      final raw = data['version'];
      if (raw is! String) {
        return null;
      }
      return MemosServerVersion.tryParse(raw);
    } on Object catch (_) {
      return null;
    }
  }

  static Future<MemosProtocolTier?> _probeTierHint(
    ApiClient api,
    String normalized,
    Map<String, String> headers,
    Duration timeout,
  ) async {
    try {
      final resp = await api.get(
        Uri.parse('$normalized/api/v1/auth/me'),
        headers: headers,
        timeout: timeout,
      );
      if ((resp.statusCode == 401 || resp.statusCode == 403) &&
          _looksLikeMemosAuthError(resp.body)) {
        return MemosProtocolTier.modern26To31;
      }
      if (resp.statusCode == 200 && _looksLikeUserBody(resp.body)) {
        return MemosProtocolTier.modern26To31;
      }
    } on Object catch (_) {}

    try {
      final resp = await api.post(
        Uri.parse('$normalized/api/v1/auth/status'),
        headers: headers,
        timeout: timeout,
      );
      if ((resp.statusCode == 401 || resp.statusCode == 403) &&
          _looksLikeMemosAuthError(resp.body)) {
        return MemosProtocolTier.cookie22To25;
      }
      if (resp.statusCode == 200 && _looksLikeUserBody(resp.body)) {
        return MemosProtocolTier.cookie22To25;
      }
    } on Object catch (_) {}

    return null;
  }

  /// Memos 未鉴权响应是 gRPC 风格错误体 {"code":16,"message":…}；
  /// 任意服务光返回 401（如 {"error":"unauthorized"}）不算证据。
  static bool _looksLikeMemosAuthError(String body) {
    try {
      final data = json.decode(body);
      if (data is! Map<String, dynamic>) {
        return false;
      }
      final message = data['message'];
      if (message is! String) {
        return false;
      }
      if (data['code'] is num) {
        return true;
      }
      final lower = message.toLowerCase();
      return lower.contains('unauthenticated') ||
          lower.contains('authentication') ||
          lower.contains('invalid token') ||
          lower.contains('missing token');
    } on Object catch (_) {
      return false;
    }
  }

  static bool _looksLikeUserBody(String body) {
    try {
      final data = json.decode(body);
      if (data is! Map<String, dynamic>) {
        return false;
      }
      final user = data['user'];
      if (user is Map<String, dynamic>) {
        return user.containsKey('username') || user.containsKey('name');
      }
      return data.containsKey('username');
    } on Object catch (_) {
      return false;
    }
  }

  /// 设置页探活：服务器是否以当前用户身份可达。
  ///
  /// 带 token 时先试鉴权端点（双前缀），profile 401 也不误报；
  /// 无 token 时试 instance profile。路径字面量只许出现在 API 层，
  /// 设置页不得再手写双前缀表（漏口收口）。
  static Future<bool> probeConnection({
    required String baseUrl,
    String? token,
    http.Client? client,
    Duration timeout = const Duration(seconds: 15),
  }) async {
    final normalized = baseUrl.replaceAll(RegExp(r'/+$'), '');
    final hasToken = token != null && token.isNotEmpty;
    final paths = hasToken
        ? const ['/api/v1/auth/me', '/api/auth/me']
        : const [
            '/api/v1/instance/profile',
            '/api/instance/profile',
            '/api/v1/workspace/profile',
          ];
    final headers = {
      'Accept': 'application/json',
      if (hasToken) 'Authorization': 'Bearer $token',
    };
    final api = ApiClient(client: client, retryPolicy: ApiRetryPolicy.none);
    try {
      for (final path in paths) {
        try {
          final response = await api.get(
            Uri.parse('$normalized$path'),
            headers: headers,
            timeout: timeout,
          );
          if (response.statusCode == 200) {
            return true;
          }
        } on Object {
          // Try the next prefix/endpoint shape.
        }
      }
      return false;
    } finally {
      api.close();
    }
  }

  /// 匿名访客能否经 API 读到这条 memo（分享链验证）。
  ///
  /// 0.30+ 私有模式下普通 PUBLIC 页需登录，只有 share-token 链接
  /// 可绕过；share-token 网页 URL 形态未确证，不编造——只验证匿名
  /// 可达性并诚实警示。true/false 为服务器明确答复，null 为检查
  /// 本身未完成。路径字面量只许出现在 API 层（漏口收口）。
  static Future<bool?> verifyAnonymousMemoAccess({
    required String serverUrl,
    required String noteId,
    http.Client? client,
  }) async {
    final base = serverUrl.trim().replaceAll(RegExp(r'/+$'), '');
    final api = ApiClient(client: client, retryPolicy: ApiRetryPolicy.none);
    try {
      for (final prefix in const ['/api/v1', '/api']) {
        try {
          final response = await api.get(
            Uri.parse('$base$prefix/memos/${Uri.encodeComponent(noteId)}'),
            headers: const {'Accept': 'application/json'},
            timeout: ApiTimeouts.probe,
          );
          if (response.statusCode == 200) {
            return true;
          }
          if (response.statusCode == 401 || response.statusCode == 403) {
            return false;
          }
        } on Object {
          // Try the other prefix; network failure stays "unknown".
        }
      }
      return null;
    } finally {
      api.close();
    }
  }

  /// 笔记里引用的图片路径是否为 Memos 资源路径（各版本形态）。
  /// 路径字面量只许出现在 API 层，同步引擎不得手写（漏口收口）。
  static bool isMemosResourcePath(String path) =>
      path.startsWith('/o/r/') ||
      path.startsWith('/file/') ||
      path.startsWith('attachments/') ||
      path.startsWith('/resource/') ||
      path.startsWith('/api/v1/attachments/') ||
      path.startsWith('/api/v1/resource/') ||
      path.startsWith('/api/attachments/') ||
      path.startsWith('/api/resource/');

  /// 返回服务器真版本；探测不到返回 null（不猜测、不落盘）。
  /// 内存/持久化缓存命中时直接返回，并按间隔后台刷新以跟上服务器升级。
  static Future<MemosServerVersion?> detectServerVersion(
    String baseUrl, {
    Duration? timeout,
    bool forceRefresh = false,
  }) async {
    final normalized = _normalizeOrRaw(baseUrl);
    if (!forceRefresh) {
      final cached = _versionCache[normalized];
      if (cached != null) {
        _maybeRefreshInBackground(normalized, timeout);
        return cached;
      }
      try {
        final prefs = await SharedPreferences.getInstance();
        final stored = prefs.getString(_cacheKey(normalized));
        final parsed = MemosServerVersion.tryParse(stored);
        if (parsed != null) {
          _versionCache[normalized] = parsed;
          _maybeRefreshInBackground(normalized, timeout);
          return parsed;
        }
      } on Object catch (_) {}
    }
    final result = await probeServer(normalized, timeout: timeout);
    return result.version;
  }

  /// 旧 int 口径兼容入口（app_provider 等存量调用方）。
  /// 未知版本时按档位提示/现代档返回，绝不返回把新服务器打回旧分支的值。
  static Future<int> getServerVersion(String baseUrl) async {
    final normalized = _normalizeOrRaw(baseUrl);
    final version = await detectServerVersion(normalized);
    if (version != null) {
      return version.legacyInt;
    }
    return switch (_tierHintCache[normalized]) {
      MemosProtocolTier.legacy21 => 21,
      MemosProtocolTier.cookie22To25 => 22,
      MemosProtocolTier.current26Plus => 2610,
      _ => 26,
    };
  }

  static void _maybeRefreshInBackground(String normalized, Duration? timeout) {
    final last = _lastProbeAt[normalized];
    if (last != null && DateTime.now().difference(last) < _refreshInterval) {
      return;
    }
    _lastProbeAt[normalized] = DateTime.now();
    unawaited(
      probeServer(normalized, timeout: timeout).then((_) {}).catchError(
            (Object _) {},
          ),
    );
  }

  /// 清除该服务器的版本缓存（内存 + 持久化 + 档位提示）。
  static Future<void> invalidateVersionCache(String baseUrl) async {
    final normalized = _normalizeOrRaw(baseUrl);
    _versionCache.remove(normalized);
    _tierHintCache.remove(normalized);
    _lastProbeAt.remove(normalized);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.remove(_cacheKey(normalized));
      // 清理旧版 hashCode 键（可能存着被降级污染的值）。
      await prefs.remove('memos_server_version_${baseUrl.hashCode}');
      await prefs.remove('memos_server_version_${normalized.hashCode}');
    } on Object catch (_) {}
  }

  Future<MemosServerVersion?> get _version =>
      detectServerVersion(baseUrl, timeout: probeTimeout);

  Future<MemosProtocolTier> get _tier async {
    final version = await _version;
    return version?.tier ??
        _tierHintCache[baseUrl] ??
        MemosProtocolTier.modern26To31;
  }

  // ── 请求通道：超时 + 幂等重试 + 410 前缀切换 ─────────────────────────────

  Map<String, String> _getHeaders() {
    final headers = <String, String>{
      'Content-Type': 'application/json',
      'Accept': 'application/json',
    };
    if (token != null && token!.isNotEmpty) {
      headers['Authorization'] = 'Bearer $token';
      headers['Cookie'] = 'memos.access-token=$token';
    }
    return headers;
  }

  /// [pathTemplate] 以 `{prefix}` 开头表示按档位选 /api 或 /api/v1；
  /// 其它为固定路径。旧前缀返回 410 时自动切新前缀重试一次并更新缓存
  /// （410 是路由层拒绝，请求未被处理，非幂等请求也可安全重试）。
  /// 幂等 GET 对网络错误/超时/502/503/504 有限重试。
  Future<http.Response> _request(
    String method,
    String pathTemplate, {
    Map<String, String>? headers,
    String? body,
    Map<String, String>? query,
  }) async {
    final tier = await _tier;
    var prefix = tier == MemosProtocolTier.current26Plus ? '/api' : '/api/v1';

    while (true) {
      final path = pathTemplate.replaceFirst('{prefix}', prefix);
      var uri = Uri.parse('$baseUrl$path');
      if (query != null && query.isNotEmpty) {
        uri = uri.replace(queryParameters: query);
      }
      // 超时/幂等重试/日志脱敏走统一底座；只有 GET 幂等重试，
      // 与迁移前口径一致。410 前缀切换留在本层（协议语义）。
      final resp = await _api.send(
        method,
        uri,
        headers: headers ?? _getHeaders(),
        body: body,
        timeout: requestTimeout,
        idempotent: method == 'GET',
      );
      if (resp.statusCode == 410 &&
          prefix == '/api/v1' &&
          pathTemplate.startsWith('{prefix}')) {
        prefix = '/api';
        await _noteCurrentTierEvidence();
        continue;
      }
      return resp;
    }
  }

  /// 410 证据：服务器已是 26.10+。先以版本下限更新缓存保证后续请求
  /// 走新前缀，再后台探测确切版本。
  Future<void> _noteCurrentTierEvidence() async {
    final cached = _versionCache[baseUrl];
    if (cached == null || cached.tier != MemosProtocolTier.current26Plus) {
      await _persistVersion(baseUrl, const MemosServerVersion(26, 10, 0));
    }
    _lastProbeAt.remove(baseUrl);
    _maybeRefreshInBackground(baseUrl, probeTimeout);
  }

  Map<String, dynamic> _decodeJsonMap(http.Response resp, String what) {
    final Object? data;
    try {
      data = json.decode(resp.body);
    } on Object catch (_) {
      throw MemosResponseFormatException(
        '$what 响应不是 JSON（状态码 ${resp.statusCode}），'
        '可能被代理/登录页拦截',
      );
    }
    if (data is! Map<String, dynamic>) {
      throw MemosResponseFormatException('$what 响应不是 JSON 对象');
    }
    return data;
  }

  void _throwIfUnauthorized(http.Response resp) {
    if (resp.statusCode == 401) {
      throw TokenExpiredException('Token无效或已过期，请重新登录');
    }
  }

  // ── Authentication ────────────────────────────────────────────────────────

  /// 返回 access token。按探测档位排序尝试各协议；
  /// 成功只证明该协议可用，绝不把档位写成服务器版本缓存。
  Future<String> createAccessToken(String username, String password) async {
    final tier = await _tier;
    final modern =
        (tier: MemosProtocolTier.modern26To31, signIn: _signInModern);
    final cookie =
        (tier: MemosProtocolTier.cookie22To25, signIn: _signInCookie);
    final legacy = (tier: MemosProtocolTier.legacy21, signIn: _signInLegacy);
    final attempts = switch (tier) {
      MemosProtocolTier.current26Plus ||
      MemosProtocolTier.modern26To31 =>
        <_AuthAttempt>[modern, cookie, legacy],
      MemosProtocolTier.cookie22To25 => <_AuthAttempt>[cookie, modern, legacy],
      MemosProtocolTier.legacy21 => <_AuthAttempt>[legacy, modern, cookie],
    };

    final errors = <String>[];
    for (final attempt in attempts) {
      try {
        final accessToken = await attempt.signIn(username, password);
        // 登录成功后后台刷新真版本（profile 探到才更新，探不到不动缓存）。
        _lastProbeAt.remove(baseUrl);
        _maybeRefreshInBackground(baseUrl, probeTimeout);
        return accessToken;
      } on Object catch (e) {
        errors.add(e.toString());
      }
    }

    final cookieError =
        errors.where((error) => error.contains('登录成功但无法获取 Token')).firstOrNull;
    if (cookieError != null) {
      throw Exception(cookieError);
    }
    if (errors.any(_isCredentialFailure)) {
      throw Exception('账号或密码错误，请检查后重试');
    }
    throw Exception(errors.isEmpty ? '登录失败' : errors.last);
  }

  bool _isCredentialFailure(String message) {
    final normalized = message.toLowerCase();
    return normalized.contains('incorrect login credentials') ||
        normalized.contains('invalid username or password') ||
        normalized.contains('invalid credentials') ||
        normalized.contains('wrong password') ||
        normalized.contains('用户不存在') ||
        normalized.contains('密码错误') ||
        normalized.contains('账号或密码');
  }

  /// v0.26+ / 26.x：passwordCredentials 包装，token 在响应体。
  Future<String> _signInModern(String username, String password) async {
    final resp = await _request(
      'POST',
      '{prefix}/auth/signin',
      headers: {'Content-Type': 'application/json'},
      body: json.encode({
        'passwordCredentials': {'username': username, 'password': password},
      }),
    );
    if (resp.statusCode == 200) {
      final data = _decodeJsonMap(resp, '登录');
      final tok = _extractBodyToken(data);
      if (tok != null && tok.isNotEmpty) {
        return tok;
      }
    }
    throw Exception(
      '登录失败 (v0.26+): ${resp.statusCode} – ${_parseError(resp.body)}',
    );
  }

  /// v0.22–v0.25：扁平体，token 在 Set-Cookie。
  Future<String> _signInCookie(String username, String password) async {
    final resp = await _request(
      'POST',
      '/api/v1/auth/signin',
      headers: {'Content-Type': 'application/json'},
      body: json.encode(
        {'username': username, 'password': password, 'neverExpire': false},
      ),
    );
    if (resp.statusCode != 200) {
      throw Exception(
        '登录失败 (v0.22–0.25): ${resp.statusCode} – ${_parseError(resp.body)}',
      );
    }

    final rawCookie = resp.headers['set-cookie'] ?? '';
    final tok = _extractCookieToken(rawCookie);
    if (tok != null && tok.isNotEmpty) {
      return tok;
    }

    try {
      final data = json.decode(resp.body) as Map<String, dynamic>;
      final bodyTok = _extractBodyToken(data);
      if (bodyTok != null && bodyTok.isNotEmpty) {
        return bodyTok;
      }
    } on Object catch (_) {}

    throw Exception(
      '登录成功但无法获取 Token。\n\n'
      '您的 Memos 服务器版本（v0.22–v0.25）通过 Set-Cookie 返回 Token，'
      '但当前反向代理（Nginx/Caddy 等）似乎屏蔽了该响应头。\n\n'
      '推荐解决方法：\n'
      '① 将 Memos 升级到 v0.26.0 或更高版本（Token 改为在响应体返回，不依赖 Cookie）\n'
      '② 或检查并修正反向代理配置，确保 Set-Cookie 响应头透传给客户端',
    );
  }

  /// v0.21：扁平体，token 在响应体 `token` 字段。
  Future<String> _signInLegacy(String username, String password) async {
    final resp = await _request(
      'POST',
      '/api/v1/auth/signin',
      headers: {'Content-Type': 'application/json'},
      body: json.encode({'username': username, 'password': password}),
    );
    if (resp.statusCode == 200) {
      final data = _decodeJsonMap(resp, '登录');
      final tok = _extractBodyToken(data);
      if (tok != null && tok.isNotEmpty) {
        return tok;
      }
    }
    throw Exception(
      '登录失败 (v0.21): ${resp.statusCode} – ${_parseError(resp.body)}',
    );
  }

  String? _extractCookieToken(String cookieHeader) {
    if (cookieHeader.isEmpty) {
      return null;
    }
    const cookieName = 'memos.access-token=';
    final entries = cookieHeader.split(', ').where((entry) {
      final semicolonIndex = entry.indexOf(';');
      final firstSegment =
          semicolonIndex == -1 ? entry : entry.substring(0, semicolonIndex);
      return firstSegment.contains('=');
    });

    for (final entry in entries) {
      for (final segment in entry.split(';')) {
        final kv = segment.trim();
        if (kv.startsWith(cookieName)) {
          final value = kv.substring(cookieName.length).trim();
          if (value.isNotEmpty) {
            return value;
          }
        }
      }
    }
    return null;
  }

  String? _extractBodyToken(Map<String, dynamic> data) {
    for (final key in const ['accessToken', 'access_token', 'token']) {
      final value = data[key];
      if (value is String && value.isNotEmpty) {
        return value;
      }
    }
    final nested = data['data'];
    if (nested is Map<String, dynamic>) {
      return _extractBodyToken(nested);
    }
    return null;
  }

  /// 注册新账号。现代版 POST {prefix}/users（body 为 user 字段直传，
  /// proto CreateUserRequest 的 http body 映射为 "user"）；
  /// 旧版 POST /api/v1/auth/signup 扁平体。端点不存在（404/405/410）
  /// 时才回退另一形态，真实拒绝（400/401/403/409）直接抛错不重试，
  /// 避免重复创建。失败抛 [MemosApiException]（带 statusCode）。
  Future<User> register({
    required String username,
    required String password,
    String? email,
    String? nickname,
  }) async {
    final tier = await _tier;
    final attempts = tier == MemosProtocolTier.legacy21
        ? <Future<User> Function()>[
            () => _registerLegacy(username, password),
            () => _registerModern(username, password, email, nickname),
          ]
        : <Future<User> Function()>[
            () => _registerModern(username, password, email, nickname),
            () => _registerLegacy(username, password),
          ];

    MemosApiException? lastError;
    for (final attempt in attempts) {
      try {
        return await attempt();
      } on MemosApiException catch (e) {
        lastError = e;
        final code = e.statusCode;
        if (code != 404 && code != 405 && code != 410 && code != 501) {
          rethrow;
        }
      }
    }
    throw lastError ?? MemosApiException('注册失败');
  }

  Future<User> _registerModern(
    String username,
    String password,
    String? email,
    String? nickname,
  ) async {
    final resp = await _request(
      'POST',
      '{prefix}/users',
      body: json.encode({
        'username': username,
        'password': password,
        if (email != null && email.isNotEmpty) 'email': email,
        if (nickname != null && nickname.isNotEmpty) 'displayName': nickname,
      }),
    );
    if (resp.statusCode == 200 || resp.statusCode == 201) {
      final data = _decodeJsonMap(resp, '注册');
      return _convertApiUserToUser(data);
    }
    throw MemosApiException(
      _parseError(resp.body),
      statusCode: resp.statusCode,
    );
  }

  Future<User> _registerLegacy(String username, String password) async {
    final resp = await _request(
      'POST',
      '/api/v1/auth/signup',
      body: json.encode({'username': username, 'password': password}),
    );
    if (resp.statusCode == 200 || resp.statusCode == 201) {
      try {
        final data = _decodeJsonMap(resp, '注册');
        final user = _convertApiUserToUser(data);
        if (user.username.isNotEmpty) {
          return user;
        }
      } on MemosResponseFormatException {
        // 旧版 signup 可能返回空体；注册已成功，返回最小用户对象。
      }
      return User(
        id: '',
        username: username,
        nickname: username,
        serverUrl: baseUrl,
      );
    }
    throw MemosApiException(
      _parseError(resp.body),
      statusCode: resp.statusCode,
    );
  }

  // ── User info ─────────────────────────────────────────────────────────────

  /// 当前用户。端点随档位变化，档位误判时回退其它形态；
  /// 成功不覆盖版本缓存。
  Future<User> getUserInfo() async {
    final tier = await _tier;
    final modern =
        (tier: MemosProtocolTier.modern26To31, fetch: _getUserModern);
    final cookie =
        (tier: MemosProtocolTier.cookie22To25, fetch: _getUserCookie);
    final legacy = (tier: MemosProtocolTier.legacy21, fetch: _getUserLegacy);
    final attempts = switch (tier) {
      MemosProtocolTier.current26Plus ||
      MemosProtocolTier.modern26To31 =>
        <_UserInfoAttempt>[modern, cookie, legacy],
      MemosProtocolTier.cookie22To25 => <_UserInfoAttempt>[
          cookie,
          modern,
          legacy,
        ],
      MemosProtocolTier.legacy21 => <_UserInfoAttempt>[legacy, modern, cookie],
    };

    final errors = <String>[];
    for (final attempt in attempts) {
      try {
        final user = await attempt.fetch();
        _lastProbeAt.remove(baseUrl);
        _maybeRefreshInBackground(baseUrl, probeTimeout);
        return user;
      } on Object catch (e) {
        errors.add(e.toString());
      }
    }

    if (errors.any((error) => error.contains('TokenExpiredException'))) {
      throw TokenExpiredException('Token无效或已过期，请重新登录');
    }
    throw Exception(errors.isEmpty ? '获取用户信息失败' : errors.last);
  }

  Future<User> _getUserModern() async {
    final resp = await _request('GET', '{prefix}/auth/me');
    _throwIfUnauthorized(resp);
    if (resp.statusCode == 200) {
      final data = _decodeJsonMap(resp, '获取用户信息');
      final userMap = data['user'];
      if (userMap is Map<String, dynamic>) {
        return _convertApiUserToUser(userMap);
      }
      if (data.containsKey('username') || data.containsKey('name')) {
        return _convertApiUserToUser(data);
      }
      throw MemosResponseFormatException('获取用户信息响应缺少 user 字段');
    }
    throw Exception('获取用户信息失败: ${resp.statusCode} – ${_parseError(resp.body)}');
  }

  Future<User> _getUserCookie() async {
    final resp = await _request('POST', '/api/v1/auth/status');
    _throwIfUnauthorized(resp);
    if (resp.statusCode == 200) {
      return _convertApiUserToUser(_decodeJsonMap(resp, '获取用户信息'));
    }
    throw Exception('获取用户信息失败: ${resp.statusCode} – ${_parseError(resp.body)}');
  }

  Future<User> _getUserLegacy() async {
    final resp = await _request('GET', '/api/v1/user/me');
    _throwIfUnauthorized(resp);
    if (resp.statusCode == 200) {
      return _convertApiUserToUser(_decodeJsonMap(resp, '获取用户信息'));
    }
    throw Exception('获取用户信息失败: ${resp.statusCode} – ${_parseError(resp.body)}');
  }

  // ── Memo list ─────────────────────────────────────────────────────────────

  /// 返回 `{'memos': List<dynamic>, 'isComplete': bool}`。
  /// v0.22+ 拉全部页，保证上层删除对账安全；任一页 schema 不符
  /// 直接抛 [MemosResponseFormatException]，绝不伪造空列表。
  Future<Map<String, dynamic>> getMemos({int pageSize = 1000}) async {
    final tier = await _tier;

    if (tier == MemosProtocolTier.legacy21) {
      final resp = await _request('GET', '/api/v1/memo');
      _throwIfUnauthorized(resp);
      if (resp.statusCode != 200) {
        throw MemosApiException(
          '获取备忘录列表失败',
          statusCode: resp.statusCode,
        );
      }
      final Object? data;
      try {
        data = json.decode(resp.body);
      } on Object catch (_) {
        throw MemosResponseFormatException('备忘录列表响应不是 JSON');
      }
      if (data is! List<dynamic>) {
        throw MemosResponseFormatException('备忘录列表响应不是 JSON 数组');
      }
      _validateMemoEntries(data);
      return {'memos': data, 'isComplete': true};
    }

    final allMemos = <dynamic>[];
    String? pageToken;
    var pageCount = 0;
    var isComplete = true;

    while (true) {
      final query = <String, String>{'pageSize': pageSize.toString()};
      if (pageToken != null && pageToken.isNotEmpty) {
        query['pageToken'] = pageToken;
      }
      final resp = await _request('GET', '{prefix}/memos', query: query);
      _throwIfUnauthorized(resp);
      if (resp.statusCode != 200) {
        throw MemosApiException(
          '获取备忘录列表失败: ${_parseError(resp.body)}',
          statusCode: resp.statusCode,
        );
      }
      final data = _decodeJsonMap(resp, '备忘录列表');
      final pageMemos = data['memos'];
      if (pageMemos is! List<dynamic>) {
        throw MemosResponseFormatException(
          '备忘录列表响应缺少 memos 数组（字段可能已变更或被代理拦截），'
          '已中止同步以保护本地数据',
        );
      }
      _validateMemoEntries(pageMemos);
      allMemos.addAll(pageMemos);

      final rawToken = data['nextPageToken'];
      pageToken = rawToken is String && rawToken.isNotEmpty ? rawToken : null;
      pageCount++;
      if (pageCount > 1000 && pageToken != null) {
        isComplete = false;
        break;
      }
      if (pageToken == null || pageMemos.isEmpty) {
        break;
      }
    }

    return {'memos': allMemos, 'isComplete': isComplete};
  }

  void _validateMemoEntries(List<dynamic> memos) {
    for (final entry in memos) {
      if (entry is! Map<String, dynamic>) {
        throw MemosResponseFormatException('备忘录列表条目不是 JSON 对象');
      }
    }
  }

  // ── Memo CRUD ─────────────────────────────────────────────────────────────

  /// 本地笔记 ID 命名空间：只有 local_ 前缀是本地。
  /// 服务端 uid 可含连字符，绝不能以 contains('-') 判本地。
  static bool isLocalMemoId(String id) => id.startsWith('local_');

  Future<String> _memoPath(String id) async {
    final tier = await _tier;
    final encoded = Uri.encodeComponent(id);
    return tier == MemosProtocolTier.legacy21
        ? '/api/v1/memo/$encoded'
        : '{prefix}/memos/$encoded';
  }

  Future<Note> createMemo({
    required String content,
    String visibility = 'PRIVATE',
  }) async {
    final tier = await _tier;
    final resp = await _request(
      'POST',
      tier == MemosProtocolTier.legacy21 ? '/api/v1/memo' : '{prefix}/memos',
      body: json.encode({'content': content, 'visibility': visibility}),
    );
    _throwIfUnauthorized(resp);
    if (resp.statusCode == 200 || resp.statusCode == 201) {
      return Note.fromJson(_decodeJsonMap(resp, '创建备忘录'));
    }
    throw MemosApiException(
      '创建备忘录失败: ${_parseError(resp.body)}',
      statusCode: resp.statusCode,
    );
  }

  Future<Note> getMemo(String id) async {
    final resp = await _request('GET', await _memoPath(id));
    _throwIfUnauthorized(resp);
    if (resp.statusCode == 200) {
      return Note.fromJson(_decodeJsonMap(resp, '获取备忘录'));
    }
    throw MemosApiException(
      '获取备忘录失败: ${_parseError(resp.body)}',
      statusCode: resp.statusCode,
    );
  }

  Future<Note> updateMemo(
    String id, {
    required String content,
    String? visibility,
  }) async {
    if (isLocalMemoId(id)) {
      return createMemo(content: content, visibility: visibility ?? 'PRIVATE');
    }

    final tier = await _tier;
    if (tier == MemosProtocolTier.legacy21) {
      final body = <String, dynamic>{'content': content};
      if (visibility != null) {
        body['visibility'] = visibility;
      }
      final resp = await _request(
        'PATCH',
        await _memoPath(id),
        body: json.encode(body),
      );
      _throwIfUnauthorized(resp);
      if (resp.statusCode == 200) {
        return Note.fromJson(_decodeJsonMap(resp, '更新备忘录'));
      }
      throw MemosApiException(
        '更新备忘录失败: ${_parseError(resp.body)}',
        statusCode: resp.statusCode,
      );
    }

    final fields = ['content'];
    final memoBody = <String, dynamic>{
      'name': 'memos/$id',
      'content': content,
    };
    if (visibility != null) {
      memoBody['visibility'] = visibility;
      fields.add('visibility');
    }
    final resp = await _request(
      'PATCH',
      await _memoPath(id),
      body: json.encode(memoBody),
      query: {'updateMask': fields.join(',')},
    );
    _throwIfUnauthorized(resp);
    if (resp.statusCode == 200) {
      return Note.fromJson(_decodeJsonMap(resp, '更新备忘录'));
    }
    throw MemosApiException(
      '更新备忘录失败: ${_parseError(resp.body)}',
      statusCode: resp.statusCode,
    );
  }

  Future<Note> updateMemoVisibility(
    String id, {
    required String content,
    required String visibility,
  }) =>
      updateMemo(id, content: content, visibility: visibility);

  Future<void> deleteMemo(String id) async {
    if (isLocalMemoId(id)) {
      return;
    }
    final resp = await _request('DELETE', await _memoPath(id));
    if (resp.statusCode == 200 ||
        resp.statusCode == 204 ||
        resp.statusCode == 404) {
      return;
    }
    _throwIfUnauthorized(resp);
    throw MemosApiException(
      '删除备忘录失败: ${_parseError(resp.body)}',
      statusCode: resp.statusCode,
    );
  }

  Future<Note> updateMemoOrganizer(String id, {required bool pinned}) async {
    if (isLocalMemoId(id)) {
      throw Exception('本地笔记无需同步');
    }

    final tier = await _tier;
    if (tier == MemosProtocolTier.legacy21) {
      final resp = await _request(
        'POST',
        '/api/v1/memo/${Uri.encodeComponent(id)}/organizer',
        body: json.encode({'pinned': pinned}),
      );
      _throwIfUnauthorized(resp);
      if (resp.statusCode == 200) {
        return Note.fromJson(_decodeJsonMap(resp, '更新置顶状态'));
      }
      throw MemosApiException(
        '更新备忘录置顶状态失败: ${_parseError(resp.body)}',
        statusCode: resp.statusCode,
      );
    }

    final resp = await _request(
      'PATCH',
      await _memoPath(id),
      body: json.encode({'name': 'memos/$id', 'pinned': pinned}),
      query: {'updateMask': 'pinned'},
    );
    _throwIfUnauthorized(resp);
    if (resp.statusCode == 200) {
      return Note.fromJson(_decodeJsonMap(resp, '更新置顶状态'));
    }
    throw MemosApiException(
      '更新备忘录置顶状态失败: ${_parseError(resp.body)}',
      statusCode: resp.statusCode,
    );
  }

  // ── Memo relations ────────────────────────────────────────────────────────

  Future<bool> addMemoReference(String memoId, String relatedMemoId) async {
    if (isLocalMemoId(memoId) || isLocalMemoId(relatedMemoId)) {
      return false;
    }

    final tier = await _tier;
    if (tier == MemosProtocolTier.legacy21) {
      final relatedId = int.tryParse(relatedMemoId);
      if (relatedId == null) {
        return false;
      }
      final resp = await _request(
        'POST',
        '/api/v1/memo/${Uri.encodeComponent(memoId)}/relation',
        body: json.encode({
          'relatedMemoId': relatedId,
          'type': 'REFERENCE',
        }),
      );
      return resp.statusCode == 200;
    }

    final relations = await listMemoRelations(memoId);
    final exists = relations.any(
      (relation) =>
          _relationType(relation) == 'REFERENCE' &&
          _relationMemoId(relation) == memoId &&
          _relationRelatedMemoId(relation) == relatedMemoId,
    );
    if (!exists) {
      relations.add(_buildReferenceRelation(memoId, relatedMemoId));
      await setMemoRelations(memoId, relations);
    }
    return true;
  }

  Future<bool> deleteAllMemoRelations(String memoId) async {
    if (isLocalMemoId(memoId)) {
      return false;
    }

    final tier = await _tier;
    if (tier == MemosProtocolTier.legacy21) {
      final resp = await _request(
        'DELETE',
        '/api/v1/memo/${Uri.encodeComponent(memoId)}/relation',
      );
      return resp.statusCode == 200;
    }
    await setMemoRelations(memoId, const []);
    return true;
  }

  Future<List<Map<String, dynamic>>> listMemoRelations(String memoId) async {
    final tier = await _tier;
    if (tier == MemosProtocolTier.legacy21) {
      return const [];
    }

    final resp = await _request(
      'GET',
      '{prefix}/memos/${Uri.encodeComponent(memoId)}/relations',
    );
    _throwIfUnauthorized(resp);
    if (resp.statusCode != 200) {
      throw MemosApiException(
        '获取引用关系失败: ${_parseError(resp.body)}',
        statusCode: resp.statusCode,
      );
    }
    final data = _decodeJsonMap(resp, '引用关系列表');
    final relations = data['relations'];
    if (relations is! List<dynamic>) {
      // 假空列表会让 setMemoRelations 覆盖掉已有关系，必须中止。
      throw MemosResponseFormatException('引用关系响应缺少 relations 数组');
    }
    return relations.map((entry) {
      if (entry is! Map<String, dynamic>) {
        throw MemosResponseFormatException('引用关系条目不是 JSON 对象');
      }
      return entry;
    }).toList();
  }

  Future<void> setMemoRelations(
    String memoId,
    List<Map<String, dynamic>> relations,
  ) async {
    final tier = await _tier;
    if (tier == MemosProtocolTier.legacy21) {
      return;
    }

    // SetMemoRelationsRequest{name, relations}，body="*"；
    // 26.x 的 List 用 parent 路径段、Set 仍用 name，与 0.29 一致。
    final resp = await _request(
      'PATCH',
      '{prefix}/memos/${Uri.encodeComponent(memoId)}/relations',
      body: json.encode({
        'name': 'memos/$memoId',
        'relations': relations,
      }),
    );
    _throwIfUnauthorized(resp);
    if (resp.statusCode == 200 || resp.statusCode == 204) {
      return;
    }
    throw MemosApiException(
      '更新引用关系失败: ${_parseError(resp.body)}',
      statusCode: resp.statusCode,
    );
  }

  Map<String, dynamic> _buildReferenceRelation(
    String memoId,
    String relatedMemoId,
  ) =>
      {
        'memo': {'name': 'memos/$memoId'},
        'relatedMemo': {'name': 'memos/$relatedMemoId'},
        'type': 'REFERENCE',
      };

  String? _relationMemoId(Map<String, dynamic> relation) =>
      relation['memoId']?.toString() ??
      _idFromResourceName((relation['memo'] as Map?)?['name']?.toString());

  String? _relationRelatedMemoId(Map<String, dynamic> relation) =>
      relation['relatedMemoId']?.toString() ??
      _idFromResourceName(
        (relation['relatedMemo'] as Map?)?['name']?.toString() ??
            (relation['related_memo'] as Map?)?['name']?.toString(),
      );

  String _relationType(Map<String, dynamic> relation) {
    final type = relation['type'];
    if (type == 1) {
      return 'REFERENCE';
    }
    return type?.toString() ?? '';
  }

  String? _idFromResourceName(String? name) {
    if (name == null || name.isEmpty) {
      return null;
    }
    return name.contains('/') ? name.split('/').last : name;
  }

  // ── Update user info ──────────────────────────────────────────────────────

  Future<User> updateUserInfo({
    String? nickname,
    String? email,
    String? avatarUrl,
    String? description,
  }) async {
    if (token == null || token!.isEmpty) {
      throw Exception('未登录，无法更新用户信息');
    }

    final currentUser = await getUserInfo();
    final tier = await _tier;
    final body = <String, dynamic>{};
    final fields = <String>[];
    if (nickname != null) {
      // 现代版字段为 displayName（proto display_name），旧版 nickname。
      if (tier == MemosProtocolTier.modern26To31 ||
          tier == MemosProtocolTier.current26Plus) {
        body['displayName'] = nickname;
        fields.add('display_name');
      } else {
        body['nickname'] = nickname;
        fields.add('nickname');
      }
    }
    if (email != null) {
      body['email'] = email;
      fields.add('email');
    }
    if (avatarUrl != null) {
      body['avatarUrl'] = avatarUrl;
      fields.add('avatar_url');
    }
    if (description != null) {
      body['description'] = description;
      fields.add('description');
    }

    return _updateUserFields(currentUser, body, fields);
  }

  Future<bool> updatePassword({
    required String currentPassword,
    required String newPassword,
  }) async {
    if (token == null || token!.isEmpty) {
      throw Exception('未登录，无法更新密码');
    }

    final currentUser = await getUserInfo();
    await createAccessToken(currentUser.username, currentPassword);
    await _updateUserFields(
      currentUser,
      <String, dynamic>{'password': newPassword},
      ['password'],
    );
    return true;
  }

  Future<User> _updateUserFields(
    User currentUser,
    Map<String, dynamic> body,
    List<String> fields,
  ) async {
    if (fields.isEmpty) {
      return currentUser;
    }

    final tier = await _tier;
    if (tier == MemosProtocolTier.legacy21) {
      final resp = await _request(
        'PATCH',
        '/api/v1/user/${Uri.encodeComponent(currentUser.id)}',
        body: json.encode(body),
      );
      _throwIfUnauthorized(resp);
      if (resp.statusCode == 200) {
        final data = _decodeJsonMap(resp, '更新用户信息');
        return _convertApiUserToUser({...data, 'token': token});
      }
      throw MemosApiException(
        '更新用户信息失败: ${_parseError(resp.body)}',
        statusCode: resp.statusCode,
      );
    }

    // users 资源段：0.27+/26.x 为 username，0.22–0.26 为数字 id。
    final version = await _version;
    final useUsername = version != null
        ? version.isAtLeast027
        : currentUser.id.isEmpty || currentUser.id == currentUser.username;
    final segment = useUsername ? currentUser.username : currentUser.id;
    body['name'] = 'users/$segment';

    final resp = await _request(
      'PATCH',
      '{prefix}/users/${Uri.encodeComponent(segment)}',
      body: json.encode(body),
      query: {'updateMask': fields.join(',')},
    );
    _throwIfUnauthorized(resp);
    if (resp.statusCode == 200) {
      final data = _decodeJsonMap(resp, '更新用户信息');
      return _convertApiUserToUser({...data, 'token': token});
    }
    throw MemosApiException(
      '更新用户信息失败: ${_parseError(resp.body)}',
      statusCode: resp.statusCode,
    );
  }

  // ── Logout ────────────────────────────────────────────────────────────────

  Future<bool> logout() async {
    try {
      await _request('POST', '{prefix}/auth/signout');
    } on Object catch (e) {
      debugPrint('登出API失败 (忽略): $e');
    }
    return true;
  }

  // ── Helpers ───────────────────────────────────────────────────────────────

  String _extractErrorMessage(Map<String, dynamic> errorData) =>
      (errorData['message'] ?? errorData['error'] ?? 'Unknown error')
          .toString();

  String _parseError(String body) {
    try {
      final data = json.decode(body) as Map<String, dynamic>;
      final message = _extractErrorMessage(data);
      final grpcMatch = RegExp('message=([^,}]+)').firstMatch(message);
      return grpcMatch?.group(1)?.trim() ?? message;
    } on Object catch (_) {
      return body.length > 200 ? body.substring(0, 200) : body;
    }
  }

  User _convertApiUserToUser(Map<String, dynamic> apiUser) {
    final name = apiUser['name'] as String? ?? '';
    final rawId = apiUser['id'];
    String id;
    if (rawId is int) {
      id = rawId.toString();
    } else if (rawId != null && rawId.toString().isNotEmpty) {
      final idStr = rawId.toString();
      id = idStr.contains('/') ? idStr.split('/').last : idStr;
    } else {
      // 现代版 User 无 id 字段，name=users/{username}。
      id = name.contains('/') ? name.split('/').last : '';
    }

    var username = apiUser['username'] as String? ?? '';
    if (username.isEmpty && name.contains('/')) {
      username = name.split('/').last;
    }

    final avatarUrl =
        apiUser['avatarUrl'] as String? ?? apiUser['avatar_url'] as String?;
    final nickname = apiUser['displayName'] as String? ??
        apiUser['display_name'] as String? ??
        apiUser['nickname'] as String? ??
        username;

    return User(
      id: id,
      username: username,
      email: apiUser['email'] as String?,
      nickname: nickname,
      avatarUrl: avatarUrl,
      token: apiUser['token'] as String? ?? token,
      role: _normalizeRole(apiUser['role'] as String?),
      description: apiUser['description'] as String?,
      serverUrl: baseUrl,
    );
  }

  String _normalizeRole(String? role) {
    switch (role) {
      case 'HOST':
      case 'ROLE_HOST':
      case 'ADMIN':
      case 'ROLE_ADMIN':
        return 'ADMIN';
      default:
        return 'USER';
    }
  }
}
