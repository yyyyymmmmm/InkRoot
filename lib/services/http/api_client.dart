import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

/// 全仓统一 HTTP 请求底座。
///
/// 所有业务服务（Memos、AI、Notion、WebDAV 探测、远程配置、语音、
/// 功能开关、更新下载）都应经此管线发请求，统一处理：
/// 鉴权注入 → 日志脱敏 → 超时 → 幂等重试/退避 → 错误类型化。
/// 业务服务只声明端点与载荷，不再各自拼超时/重试/错误格式。
///
/// 管线顺序（每次请求）：
/// 1. 鉴权注入：[ApiClient.authTokenProvider] 返回的 token 以
///    `Authorization: Bearer …` 注入（调用方已显式给 Authorization
///    时不覆盖）。
/// 2. 请求日志：method + 脱敏 URL + 脱敏请求头（永不打 body）。
/// 3. 发送与重试：单次尝试受 timeout 约束；幂等请求
///    （GET/HEAD/PUT/DELETE，或显式 idempotent: true）对网络错误、
///    超时、502/503/504 按指数退避有限重试；非幂等默认不重试。
/// 4. 响应/错误日志：状态码 + 耗时，或错误类型（均已脱敏）。
///
/// 错误模型：传输层失败抛 [ApiNetworkException] / [ApiTimeoutException]；
/// HTTP 状态本身默认不抛（返回 [http.Response] 交业务判断，如 401/429
/// 的业务映射）；[ApiClient.getJson] 等 JSON 入口对非成功状态抛
/// [ApiHttpException]、对非法 JSON 抛 [ApiParseException]。

/// 超时分级常量（连接+读取合计，package:http 不区分阶段）。
abstract final class ApiTimeouts {
  /// 探活：快失败，不拖住登录/设置页。
  static const Duration probe = Duration(seconds: 8);

  /// 普通请求。
  static const Duration standard = Duration(seconds: 30);

  /// AI 生成等长请求。
  static const Duration long = Duration(seconds: 60);

  /// 上传/下载大文件。
  static const Duration upload = Duration(seconds: 120);
}

/// 重试策略：最大尝试次数（含首次）与退避基数（2 的幂放大）。
class ApiRetryPolicy {
  const ApiRetryPolicy({
    this.maxAttempts = 3,
    this.baseDelay = const Duration(milliseconds: 300),
    this.retryStatusCodes = const {502, 503, 504},
  });

  /// 不重试（探活、非幂等写操作等）。
  static const ApiRetryPolicy none = ApiRetryPolicy(maxAttempts: 1);

  final int maxAttempts;
  final Duration baseDelay;
  final Set<int> retryStatusCodes;

  Duration delayForAttempt(int attempt) => baseDelay * (1 << (attempt - 1));
}

/// 底座错误基类。[statusCode] 仅 HTTP 类错误有值。
sealed class ApiException implements Exception {
  const ApiException(this.message, {this.statusCode, this.cause});

  final String message;
  final int? statusCode;
  final Object? cause;

  String get name;

  @override
  String toString() =>
      statusCode == null ? '$name: $message' : '$name($statusCode): $message';
}

/// 网络层失败（DNS、连接拒绝、TLS、连接中断等）。
/// 实现 [http.ClientException] 以兼容存量 catch 口径。
class ApiNetworkException extends ApiException implements http.ClientException {
  const ApiNetworkException(super.message, {super.cause, this.uri});

  @override
  final Uri? uri;

  @override
  String get name => 'ApiNetworkException';
}

/// 请求超时（单次尝试超过 timeout）。
/// 实现 [TimeoutException] 以兼容存量 catch 口径。
class ApiTimeoutException extends ApiException implements TimeoutException {
  const ApiTimeoutException(super.message, {super.cause, this.duration});

  @override
  final Duration? duration;

  @override
  String get name => 'ApiTimeoutException';
}

/// HTTP 非成功状态（仅 JSON 入口抛出，带状态码与响应体摘要）。
class ApiHttpException extends ApiException {
  const ApiHttpException(
    super.message, {
    required int super.statusCode,
    this.body,
  });

  final String? body;

  @override
  String get name => 'ApiHttpException';
}

/// 响应体不是预期 JSON 形状。
class ApiParseException extends ApiException {
  const ApiParseException(super.message, {super.cause});

  @override
  String get name => 'ApiParseException';
}

typedef ApiAuthTokenProvider = FutureOr<String?> Function();
typedef ApiLogger = void Function(String line);
typedef ApiSleeper = Future<void> Function(Duration delay);

/// 统一 HTTP 客户端。可注入 [http.Client] 做测试（MockClient）。
class ApiClient {
  ApiClient({
    http.Client? client,
    this.defaultTimeout = ApiTimeouts.standard,
    this.retryPolicy = const ApiRetryPolicy(),
    this.authTokenProvider,
    this.logger,
    ApiSleeper? sleeper,
  })  : _injectedClient = client,
        _sleep = sleeper ?? Future<void>.delayed;

  final http.Client? _injectedClient;
  final ApiSleeper _sleep;

  // 未注入时按 zone 解析 client：生产环境 zone 恒定，复用同一
  // client 保连接池；测试用 http.runWithClient 换 zone 注入
  // MockClient 时能正确命中（构造时捕获会绕过 zone 注入）。
  Zone? _clientZone;
  http.Client? _zoneClient;

  http.Client get _client {
    final injected = _injectedClient;
    if (injected != null) {
      return injected;
    }
    if (_zoneClient == null || _clientZone != Zone.current) {
      _zoneClient?.close();
      _clientZone = Zone.current;
      _zoneClient = http.Client();
    }
    return _zoneClient!;
  }

  final Duration defaultTimeout;
  final ApiRetryPolicy retryPolicy;
  final ApiAuthTokenProvider? authTokenProvider;

  /// 日志出口；null 时 debug 构建走 debugPrint，release 静默。
  /// 传入空函数可完全关闭日志。
  final ApiLogger? logger;

  static const Set<String> _idempotentMethods = {
    'GET',
    'HEAD',
    'PUT',
    'DELETE',
  };

  static const Set<String> _sensitiveHeaders = {
    'authorization',
    'cookie',
    'x-api-key',
    'api-key',
    'proxy-authorization',
  };

  static const Set<String> _sensitiveQueryParams = {
    'token',
    'access_token',
    'check',
    'key',
    'api_key',
    'apikey',
    'password',
    'secret',
    'client_secret',
  };

  void close() {
    if (_injectedClient == null) {
      _zoneClient?.close();
      _zoneClient = null;
      _clientZone = null;
    }
  }

  Future<http.Response> get(
    Uri uri, {
    Map<String, String>? headers,
    Duration? timeout,
    bool? idempotent,
    ApiRetryPolicy? retryPolicy,
  }) =>
      send(
        'GET',
        uri,
        headers: headers,
        timeout: timeout,
        idempotent: idempotent,
        retryPolicy: retryPolicy,
      );

  Future<http.Response> head(
    Uri uri, {
    Map<String, String>? headers,
    Duration? timeout,
    bool? idempotent,
    ApiRetryPolicy? retryPolicy,
  }) =>
      send(
        'HEAD',
        uri,
        headers: headers,
        timeout: timeout,
        idempotent: idempotent,
        retryPolicy: retryPolicy,
      );

  Future<http.Response> post(
    Uri uri, {
    Map<String, String>? headers,
    Object? body,
    Encoding? encoding,
    Duration? timeout,
    bool? idempotent,
    ApiRetryPolicy? retryPolicy,
  }) =>
      send(
        'POST',
        uri,
        headers: headers,
        body: body,
        encoding: encoding,
        timeout: timeout,
        idempotent: idempotent,
        retryPolicy: retryPolicy,
      );

  Future<http.Response> put(
    Uri uri, {
    Map<String, String>? headers,
    Object? body,
    Encoding? encoding,
    Duration? timeout,
    bool? idempotent,
    ApiRetryPolicy? retryPolicy,
  }) =>
      send(
        'PUT',
        uri,
        headers: headers,
        body: body,
        encoding: encoding,
        timeout: timeout,
        idempotent: idempotent,
        retryPolicy: retryPolicy,
      );

  Future<http.Response> patch(
    Uri uri, {
    Map<String, String>? headers,
    Object? body,
    Encoding? encoding,
    Duration? timeout,
    bool? idempotent,
    ApiRetryPolicy? retryPolicy,
  }) =>
      send(
        'PATCH',
        uri,
        headers: headers,
        body: body,
        encoding: encoding,
        timeout: timeout,
        idempotent: idempotent,
        retryPolicy: retryPolicy,
      );

  Future<http.Response> delete(
    Uri uri, {
    Map<String, String>? headers,
    Object? body,
    Encoding? encoding,
    Duration? timeout,
    bool? idempotent,
    ApiRetryPolicy? retryPolicy,
  }) =>
      send(
        'DELETE',
        uri,
        headers: headers,
        body: body,
        encoding: encoding,
        timeout: timeout,
        idempotent: idempotent,
        retryPolicy: retryPolicy,
      );

  /// 发送请求。HTTP 状态不抛错（原样返回响应）；传输失败抛
  /// [ApiNetworkException] / [ApiTimeoutException]。
  Future<http.Response> send(
    String method,
    Uri uri, {
    Map<String, String>? headers,
    Object? body,
    Encoding? encoding,
    Duration? timeout,
    bool? idempotent,
    ApiRetryPolicy? retryPolicy,
  }) async {
    final upperMethod = method.toUpperCase();
    final effectiveTimeout = timeout ?? defaultTimeout;
    final policy = retryPolicy ?? this.retryPolicy;
    final canRetry = (idempotent ?? _idempotentMethods.contains(upperMethod)) &&
        policy.maxAttempts > 1;
    final effectiveHeaders = await _withAuth(headers);

    _log(
      '→ $upperMethod ${redactUri(uri)} '
      'headers=${redactHeaders(effectiveHeaders)}',
    );
    final stopwatch = Stopwatch()..start();
    var attempt = 0;
    while (true) {
      attempt++;
      try {
        final response = await _dispatch(
          upperMethod,
          uri,
          effectiveHeaders,
          body,
          encoding,
        ).timeout(effectiveTimeout);
        if (canRetry &&
            attempt < policy.maxAttempts &&
            policy.retryStatusCodes.contains(response.statusCode)) {
          _log(
            '↻ $upperMethod ${redactUri(uri)} '
            '${response.statusCode} attempt $attempt/${policy.maxAttempts}',
          );
          await _sleep(policy.delayForAttempt(attempt));
          continue;
        }
        _log(
          '← $upperMethod ${redactUri(uri)} ${response.statusCode} '
          '${stopwatch.elapsedMilliseconds}ms',
        );
        return response;
      } on TimeoutException catch (e) {
        final error = ApiTimeoutException(
          '$upperMethod ${redactUri(uri)} 超时'
          '（${effectiveTimeout.inSeconds}s）',
          cause: e,
          duration: effectiveTimeout,
        );
        if (canRetry && attempt < policy.maxAttempts) {
          _log('↻ ${error.message} attempt $attempt/${policy.maxAttempts}');
          await _sleep(policy.delayForAttempt(attempt));
          continue;
        }
        _log('✗ ${error.message}');
        throw error;
      } on http.ClientException catch (e) {
        final error = ApiNetworkException(
          '$upperMethod ${redactUri(uri)} 网络失败: ${e.message}',
          cause: e,
          uri: uri,
        );
        if (canRetry && attempt < policy.maxAttempts) {
          _log('↻ ${error.message} attempt $attempt/${policy.maxAttempts}');
          await _sleep(policy.delayForAttempt(attempt));
          continue;
        }
        _log('✗ ${error.message}');
        throw error;
      } on SocketException catch (e) {
        final error = ApiNetworkException(
          '$upperMethod ${redactUri(uri)} 网络失败: ${e.message}',
          cause: e,
          uri: uri,
        );
        if (canRetry && attempt < policy.maxAttempts) {
          _log('↻ ${error.message} attempt $attempt/${policy.maxAttempts}');
          await _sleep(policy.delayForAttempt(attempt));
          continue;
        }
        _log('✗ ${error.message}');
        throw error;
      }
    }
  }

  /// GET 并解析 JSON 对象。非 [successStatusCodes] 抛 [ApiHttpException]，
  /// 非法 JSON / 非对象抛 [ApiParseException]。
  Future<Map<String, dynamic>> getJson(
    Uri uri, {
    Map<String, String>? headers,
    Duration? timeout,
    Set<int> successStatusCodes = const {200},
  }) async {
    final response = await get(uri, headers: headers, timeout: timeout);
    return _decodeJsonObject(response, successStatusCodes);
  }

  /// POST 并解析 JSON 对象，错误口径同 [getJson]。
  Future<Map<String, dynamic>> postJson(
    Uri uri, {
    Map<String, String>? headers,
    Object? body,
    Duration? timeout,
    Set<int> successStatusCodes = const {200},
  }) async {
    final response = await post(
      uri,
      headers: headers,
      body: body,
      timeout: timeout,
    );
    return _decodeJsonObject(response, successStatusCodes);
  }

  Map<String, dynamic> _decodeJsonObject(
    http.Response response,
    Set<int> successStatusCodes,
  ) {
    if (!successStatusCodes.contains(response.statusCode)) {
      throw ApiHttpException(
        'HTTP ${response.statusCode}',
        statusCode: response.statusCode,
        body: _bodySnippet(response.body),
      );
    }
    final Object? data;
    try {
      data = json.decode(utf8.decode(response.bodyBytes));
    } on Object catch (e) {
      throw ApiParseException('响应不是合法 JSON', cause: e);
    }
    if (data is! Map<String, dynamic>) {
      throw const ApiParseException('响应 JSON 不是对象');
    }
    return data;
  }

  Future<http.Response> _dispatch(
    String method,
    Uri uri,
    Map<String, String> headers,
    Object? body,
    Encoding? encoding,
  ) {
    switch (method) {
      case 'GET':
        return _client.get(uri, headers: headers);
      case 'HEAD':
        return _client.head(uri, headers: headers);
      case 'POST':
        return _client.post(
          uri,
          headers: headers,
          body: body,
          encoding: encoding,
        );
      case 'PUT':
        return _client.put(
          uri,
          headers: headers,
          body: body,
          encoding: encoding,
        );
      case 'PATCH':
        return _client.patch(
          uri,
          headers: headers,
          body: body,
          encoding: encoding,
        );
      case 'DELETE':
        return _client.delete(
          uri,
          headers: headers,
          body: body,
          encoding: encoding,
        );
      default:
        throw ArgumentError('unsupported method: $method');
    }
  }

  Future<Map<String, String>> _withAuth(Map<String, String>? headers) async {
    final merged = <String, String>{...?headers};
    final hasAuth = merged.keys.any(
      (key) => key.toLowerCase() == 'authorization',
    );
    if (!hasAuth && authTokenProvider != null) {
      final token = await authTokenProvider!();
      if (token != null && token.isNotEmpty) {
        merged['Authorization'] = 'Bearer $token';
      }
    }
    return merged;
  }

  void _log(String line) {
    final sink = logger;
    if (sink != null) {
      sink(line);
    } else if (kDebugMode) {
      debugPrint('[ApiClient] $line');
    }
  }

  static String _bodySnippet(String body) =>
      body.length <= 200 ? body : '${body.substring(0, 200)}…';

  /// URL 脱敏：敏感 query 参数值打码，userinfo 去除。
  static String redactUri(Uri uri) {
    var result = uri;
    if (uri.userInfo.isNotEmpty) {
      result = result.replace(userInfo: '');
    }
    if (uri.queryParameters.isNotEmpty) {
      final params = <String, String>{};
      uri.queryParameters.forEach((key, value) {
        params[key] =
            _sensitiveQueryParams.contains(key.toLowerCase()) ? '***' : value;
      });
      result = result.replace(queryParameters: params);
    }
    return result.toString();
  }

  /// 请求头脱敏：鉴权类头值打码，其余原样。
  static Map<String, String> redactHeaders(Map<String, String> headers) {
    return headers.map(
      (key, value) => MapEntry(
        key,
        _sensitiveHeaders.contains(key.toLowerCase()) ? '***' : value,
      ),
    );
  }
}
