import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:inkroot/services/http/api_client.dart';
import 'package:inkroot/services/memos_api_service_fixed.dart';
import 'package:inkroot/utils/network_utils.dart';
import 'package:inkroot/utils/server_url.dart';

/// 自定义API错误
class ApiError implements Exception {
  ApiError(this.code, this.message);
  final String message;
  final String code;

  @override
  String toString() => message;
}

/// API服务工厂类，用于创建和管理API服务实例
class ApiServiceFactory {
  static Duration get _timeout => NetworkUtils.getOptimalTimeout();
  static const int _maxRetries = 3;

  /// 规范化服务器地址（唯一入口见 server_url.dart）：
  /// 裸私网 IP 默认 http、公网域名默认 https、剥尾斜杠保留子路径。
  /// 无效地址抛 [ApiError]。
  static String normalizeApiUrl(String url) {
    try {
      return normalizeServerUrl(url).url;
    } on FormatException catch (e) {
      throw ApiError('INVALID_URL', '无效的服务器地址格式: ${e.message}');
    }
  }

  /// 验证地址确实指向 Memos 服务器。
  ///
  /// 只认形状证据：profile 端点返回可解析的 version，或 auth 端点
  /// 返回符合用户形状的响应/明确的未鉴权。任意服务返回 500/401/HTML
  /// 不再被误认（旧版 signin 空体探活非 404/405 即认定，假阳性严重）。
  static Future<void> validateApiUrl(String url, {int retryCount = 0}) async {
    final String normalized;
    try {
      normalized = normalizeApiUrl(url);
    } on ApiError {
      rethrow;
    }

    try {
      final result = await MemosApiServiceFixed.probeServer(
        normalized,
        timeout: _timeout,
      );
      if (result.isMemos) {
        return;
      }
      throw ApiError('SERVER_ERROR', '无法识别 Memos 服务器，请确认地址正确');
    } on SocketException {
      if (retryCount < _maxRetries) {
        await Future<void>.delayed(Duration(seconds: retryCount + 1));
        return validateApiUrl(url, retryCount: retryCount + 1);
      }
      throw ApiError(
        'CONNECTION_ERROR',
        '无法连接到服务器，请检查：\n'
            '1. 服务器地址是否正确\n'
            '2. 服务器是否在线\n'
            '3. 网络连接是否正常',
      );
    } on TimeoutException {
      if (retryCount < _maxRetries) {
        await Future<void>.delayed(Duration(seconds: retryCount + 1));
        return validateApiUrl(url, retryCount: retryCount + 1);
      }
      throw ApiError(
        'TIMEOUT',
        '连接服务器超时，请检查：\n'
            '1. 网络连接是否正常\n'
            '2. 服务器是否响应过慢',
      );
    } on Object catch (e) {
      if (e is ApiError) {
        rethrow;
      }
      throw ApiError('UNKNOWN', '未知错误: $e');
    }
  }

  /// 验证Token是否有效：按服务器档位选“当前用户”端点，
  /// 并校验响应体确为用户形状（200 空壳不算通过）。
  static Future<void> validateToken(
    String baseUrl,
    String token, {
    int retryCount = 0,
  }) async {
    try {
      final normalized = normalizeApiUrl(baseUrl);
      final version =
          await MemosApiServiceFixed.detectServerVersion(normalized);
      final tier = version?.tier ?? MemosProtocolTier.modern26To31;
      final prefix =
          tier == MemosProtocolTier.current26Plus ? '/api' : '/api/v1';
      final headers = {
        'Authorization': 'Bearer $token',
        'Accept': 'application/json',
        'Content-Type': 'application/json',
      };

      // 底座不重试：本方法的 retryCount 循环是唯一重试层。
      final api = ApiClient(retryPolicy: ApiRetryPolicy.none);
      final http.Response response;
      try {
        switch (tier) {
          case MemosProtocolTier.current26Plus:
          case MemosProtocolTier.modern26To31:
            response = await api.get(
              Uri.parse('$normalized$prefix/auth/me'),
              headers: headers,
              timeout: _timeout,
            );
          case MemosProtocolTier.cookie22To25:
            response = await api.post(
              Uri.parse('$normalized/api/v1/auth/status'),
              headers: headers,
              timeout: _timeout,
            );
          case MemosProtocolTier.legacy21:
            response = await api.get(
              Uri.parse('$normalized/api/v1/user/me'),
              headers: headers,
              timeout: _timeout,
            );
        }
      } finally {
        api.close();
      }

      if (response.statusCode == 401) {
        throw ApiError('INVALID_TOKEN', 'Token无效或已过期，请重新登录');
      }
      if (response.statusCode != 200) {
        throw ApiError('SERVER_ERROR', '服务器返回错误: ${response.statusCode}');
      }
      if (!_looksLikeUserBody(response.body)) {
        throw ApiError('INVALID_RESPONSE', '服务器响应格式错误');
      }
    } on Object catch (e) {
      if (retryCount < _maxRetries && e is! ApiError) {
        await Future<void>.delayed(Duration(seconds: retryCount + 1));
        return validateToken(baseUrl, token, retryCount: retryCount + 1);
      }
      if (e is ApiError) {
        rethrow;
      }
      throw ApiError('UNKNOWN', '验证Token失败: $e');
    }
  }

  static bool _looksLikeUserBody(String body) {
    try {
      final data = jsonDecode(body);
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

  /// 创建API服务实例。先规范化地址并校验确为 Memos；
  /// 带 token 时用版本感知的当前用户接口验证登录态，
  /// 不以 memo 列表作为初始化硬门槛。
  static Future<dynamic> createApiService({
    required String baseUrl,
    String? token,
    int retryCount = 0,
  }) async {
    try {
      final normalized = normalizeApiUrl(baseUrl);
      debugPrint('ApiServiceFactory: 开始创建API服务 - URL: $normalized');

      await validateApiUrl(normalized);

      final service = MemosApiServiceFixed(baseUrl: normalized, token: token);
      if (token != null && token.isNotEmpty) {
        await service.getUserInfo();
      }
      return service;
    } on Object catch (e) {
      if (retryCount < _maxRetries && e is! ApiError) {
        await Future<void>.delayed(Duration(seconds: retryCount + 1));
        return createApiService(
          baseUrl: baseUrl,
          token: token,
          retryCount: retryCount + 1,
        );
      }
      if (e is ApiError) {
        rethrow;
      }
      throw ApiError('UNKNOWN', '创建API服务失败: $e');
    }
  }
}
