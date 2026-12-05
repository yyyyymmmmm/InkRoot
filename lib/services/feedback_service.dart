import 'dart:convert';
import 'dart:io' show Platform;

import 'package:device_info_plus/device_info_plus.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:inkroot/config/app_config.dart';
import 'package:inkroot/services/app_info_service.dart';
import 'package:inkroot/services/http/api_client.dart';
import 'package:uuid/uuid.dart';

/// 应用内反馈提交服务。
///
/// 与 OneDay 共用同一反馈中台（feedback.inkroot.cn，Cloudflare Worker），
/// 以 payload 的 `app: "inkroot"` 区分应用：工单号 IR- 前缀、邮件标题
/// 标 InkRoot。提交带 `client_submission_id` 幂等键，服务端对重试去重，
/// 因此 POST 可安全走底座的幂等重试。
///
/// 失败一律抛 [ApiException] 子类（网络/超时/HTTP/解析），不吞错；
/// 页面层据此给人话提示并保留复制剪贴板兜底。
class FeedbackService {
  FeedbackService({
    ApiClient? apiClient,
    Uri? endpoint,
    Future<Map<String, dynamic>> Function()? diagnosticsProvider,
    String Function()? submissionIdGenerator,
  }) : _api = apiClient ?? ApiClient(),
       _endpoint = endpoint ?? Uri.parse(AppConfig.feedbackUrl),
       _diagnosticsProvider = diagnosticsProvider ?? collectDiagnostics,
       _submissionIdGenerator =
           submissionIdGenerator ?? (() => const Uuid().v4());

  final ApiClient _api;
  final Uri _endpoint;
  final Future<Map<String, dynamic>> Function() _diagnosticsProvider;
  final String Function() _submissionIdGenerator;

  /// 反馈页类型下标 → 服务端分类键。
  /// 页面五类（功能建议/问题反馈/界面优化/性能问题/其他）映射到中台
  /// 四类（feature/bug/connection/other）；界面优化、性能问题归 other，
  /// 原始类型名由 [buildPayload] 前缀进正文，不丢信息。
  static String categoryForTypeIndex(int index) => switch (index) {
    0 => 'feature',
    1 => 'bug',
    _ => 'other',
  };

  /// 组装请求体。抽成纯函数便于单测锁定字段形状。
  static Map<String, dynamic> buildPayload({
    required String category,
    required String typeLabel,
    required String contact,
    required String message,
    required String clientSubmissionId,
    required Map<String, dynamic> diagnostics,
  }) {
    final trimmedMessage = message.trim();
    // 归入 other 的细分类型（界面优化/性能问题）把类型名前缀进正文，
    // 邮件里一眼可辨；feature/bug 的分类已由服务端标题承载。
    final body =
        category == 'other' && typeLabel.isNotEmpty && typeLabel != '其他'
        ? '【$typeLabel】\n$trimmedMessage'
        : trimmedMessage;
    return {
      'app': 'inkroot',
      'category': category,
      'contact': contact.trim(),
      'message': body,
      'client_submission_id': clientSubmissionId,
      'diagnostics': diagnostics,
    };
  }

  /// 提交反馈，成功返回工单号（如 IR-20261205-1BA8）。
  Future<String> submit({
    required String category,
    required String typeLabel,
    required String contact,
    required String message,
  }) async {
    final diagnostics = await _diagnosticsProvider();
    final payload = buildPayload(
      category: category,
      typeLabel: typeLabel,
      contact: contact,
      message: message,
      clientSubmissionId: _submissionIdGenerator(),
      diagnostics: diagnostics,
    );
    // 带幂等键，POST 可安全重试（服务端按 client_submission_id 去重）。
    final response = await _api.post(
      _endpoint,
      headers: const {'Content-Type': 'application/json'},
      body: jsonEncode(payload),
      timeout: ApiTimeouts.standard,
      idempotent: true,
    );
    if (response.statusCode != 200) {
      throw ApiHttpException(
        '反馈服务返回 HTTP ${response.statusCode}',
        statusCode: response.statusCode,
        body: response.body.length <= 200
            ? response.body
            : '${response.body.substring(0, 200)}…',
      );
    }
    final Object? data;
    try {
      data = jsonDecode(utf8.decode(response.bodyBytes));
    } on Object catch (e) {
      throw ApiParseException('反馈服务响应不是合法 JSON', cause: e);
    }
    final ticketId = data is Map<String, dynamic> ? data['ticket_id'] : null;
    if (ticketId is! String || ticketId.isEmpty) {
      throw const ApiParseException('反馈服务响应缺少工单号');
    }
    return ticketId;
  }

  /// 采集脱敏诊断信息：版本、平台、系统版本、机型、语言区域。
  /// 拿不到的字段直接缺省（服务端按缺省格式化），绝不因诊断失败
  /// 阻断反馈提交。
  static Future<Map<String, dynamic>> collectDiagnostics() async {
    final diagnostics = <String, dynamic>{
      'appVersion': AppInfoService.version,
      'buildNumber': AppInfoService.buildNumber,
    };
    if (kIsWeb) {
      diagnostics['platform'] = 'web';
      return diagnostics;
    }
    try {
      diagnostics['platform'] = Platform.operatingSystem;
      diagnostics['osVersion'] = Platform.operatingSystemVersion;
      diagnostics['localeIdentifier'] = Platform.localeName;
    } on Object {
      // 平台信息采集失败不阻断提交。
    }
    try {
      final deviceInfo = DeviceInfoPlugin();
      if (Platform.isAndroid) {
        final info = await deviceInfo.androidInfo;
        diagnostics['deviceModel'] = '${info.manufacturer} ${info.model}';
        diagnostics['osVersion'] = 'Android ${info.version.release}';
      } else if (Platform.isIOS) {
        final info = await deviceInfo.iosInfo;
        diagnostics['deviceModel'] = info.utsname.machine;
        diagnostics['osVersion'] = '${info.systemName} ${info.systemVersion}';
      } else if (Platform.isMacOS) {
        final info = await deviceInfo.macOsInfo;
        diagnostics['deviceModel'] = info.model;
      } else if (Platform.isWindows) {
        final info = await deviceInfo.windowsInfo;
        diagnostics['deviceModel'] = info.computerName;
      }
    } on Object {
      // 机型采集失败不阻断提交。
    }
    return diagnostics;
  }
}
