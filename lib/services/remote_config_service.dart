import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:inkroot/config/app_config.dart';
import 'package:inkroot/models/remote_config.dart';
import 'package:inkroot/services/http/api_client.dart';

/// 远程配置拉取：静态 JSON 双源（国内优先），零自有服务器。
///
/// 主源 jsDelivr CDN（国内有节点），备源 GitHub raw。
/// 经统一 HTTP 底座、probe 档短超时、单源不重试（失败立刻切备源）；
/// 双源皆失败返回 null，调用方静默（无公告、不提示更新），
/// 绝不阻断启动/登录/使用。
class RemoteConfigService {
  RemoteConfigService({ApiClient? apiClient, List<Uri>? sources})
      : _api = apiClient ?? ApiClient(),
        _sources = sources ?? AppConfig.remoteConfigUrls;

  final ApiClient _api;
  final List<Uri> _sources;

  Future<RemoteConfig?> fetch() async {
    for (final uri in _sources) {
      final config = await _fetchFrom(uri);
      if (config != null) {
        return config;
      }
    }
    return null;
  }

  Future<RemoteConfig?> _fetchFrom(Uri uri) async {
    try {
      final response = await _api.get(
        uri,
        headers: const {'Accept': 'application/json'},
        timeout: ApiTimeouts.probe,
        retryPolicy: ApiRetryPolicy.none,
      );
      if (response.statusCode != 200) {
        debugPrint('RemoteConfig: $uri 状态码 ${response.statusCode}');
        return null;
      }
      final data = json.decode(utf8.decode(response.bodyBytes));
      if (data is! Map<String, dynamic>) {
        return null;
      }
      return RemoteConfig.fromJson(data);
    } on Object catch (e) {
      debugPrint('RemoteConfig: $uri 拉取失败 $e');
      return null;
    }
  }
}
