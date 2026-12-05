import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:inkroot/config/app_config.dart';
import 'package:inkroot/services/feedback_service.dart';
import 'package:inkroot/services/http/api_client.dart';

void main() {
  group('FeedbackService.buildPayload', () {
    test('带 app=inkroot 标识与全字段', () {
      final payload = FeedbackService.buildPayload(
        category: 'bug',
        typeLabel: '问题反馈',
        contact: ' user@example.com ',
        message: ' 同步一直转圈 ',
        clientSubmissionId: 'test-id-1234',
        diagnostics: const {
          'appVersion': '1.1.13',
          'buildNumber': '10113',
          'platform': 'android',
          'osVersion': 'Android 14',
          'deviceModel': 'Pixel 8',
        },
      );
      expect(payload['app'], 'inkroot');
      expect(payload['category'], 'bug');
      expect(payload['contact'], 'user@example.com');
      expect(payload['message'], '同步一直转圈');
      expect(payload['client_submission_id'], 'test-id-1234');
      expect((payload['diagnostics'] as Map)['platform'], 'android');
    });

    test('归入 other 的细分类型把类型名前缀进正文', () {
      final payload = FeedbackService.buildPayload(
        category: 'other',
        typeLabel: '性能问题',
        contact: '',
        message: '打开笔记列表很卡',
        clientSubmissionId: 'test-id-1234',
        diagnostics: const {},
      );
      expect(payload['message'], '【性能问题】\n打开笔记列表很卡');
    });

    test('类型下标映射到中台分类', () {
      expect(FeedbackService.categoryForTypeIndex(0), 'feature');
      expect(FeedbackService.categoryForTypeIndex(1), 'bug');
      expect(FeedbackService.categoryForTypeIndex(2), 'other');
      expect(FeedbackService.categoryForTypeIndex(3), 'other');
      expect(FeedbackService.categoryForTypeIndex(4), 'other');
    });
  });

  group('FeedbackService.submit', () {
    FeedbackService serviceWith(MockClient mock) => FeedbackService(
      apiClient: ApiClient(client: mock, sleeper: (_) async {}, logger: (_) {}),
      diagnosticsProvider: () async => const {
        'appVersion': '1.1.13',
        'buildNumber': '10113',
        'platform': 'ios',
        'osVersion': 'iOS 26.0',
        'deviceModel': 'iPhone17,1',
      },
      submissionIdGenerator: () => 'fixed-submission-id',
    );

    test('POST 到反馈中台并解析工单号', () async {
      late http.Request captured;
      final service = serviceWith(
        MockClient((request) async {
          captured = request;
          return http.Response(
            jsonEncode({'ok': true, 'ticket_id': 'IR-20261205-1BA8'}),
            200,
            headers: {'content-type': 'application/json'},
          );
        }),
      );

      final ticketId = await service.submit(
        category: 'feature',
        typeLabel: '功能建议',
        contact: 'wx123',
        message: '希望支持双向链接',
      );

      expect(ticketId, 'IR-20261205-1BA8');
      expect(captured.method, 'POST');
      expect(captured.url.toString(), AppConfig.feedbackUrl);
      expect(AppConfig.feedbackUrl, 'https://feedback.inkroot.cn/feedback');
      final body = jsonDecode(captured.body) as Map<String, dynamic>;
      expect(body['app'], 'inkroot');
      expect(body['category'], 'feature');
      expect(body['contact'], 'wx123');
      expect(body['message'], '希望支持双向链接');
      expect(body['client_submission_id'], 'fixed-submission-id');
      final diagnostics = body['diagnostics'] as Map<String, dynamic>;
      expect(diagnostics['appVersion'], '1.1.13');
      expect(diagnostics['platform'], 'ios');
      expect(diagnostics['deviceModel'], 'iPhone17,1');
    });

    test('服务端去重响应同样返回原工单号', () async {
      final service = serviceWith(
        MockClient(
          (_) async => http.Response(
            jsonEncode({
              'ok': true,
              'ticket_id': 'IR-20261205-1BA8',
              'deduplicated': true,
            }),
            200,
          ),
        ),
      );
      final ticketId = await service.submit(
        category: 'other',
        typeLabel: '其他',
        contact: '',
        message: '重试提交',
      );
      expect(ticketId, 'IR-20261205-1BA8');
    });

    test('HTTP 非 200 抛 ApiHttpException 不吞错', () async {
      final service = serviceWith(
        MockClient(
          (_) async => http.Response('{"ok":false,"error":"bad"}', 400),
        ),
      );
      await expectLater(
        service.submit(
          category: 'bug',
          typeLabel: '问题反馈',
          contact: '',
          message: '坏请求',
        ),
        throwsA(
          isA<ApiHttpException>().having(
            (e) => e.statusCode,
            'statusCode',
            400,
          ),
        ),
      );
    });

    test('网络失败抛 ApiNetworkException（页面走复制兜底）', () async {
      final service = serviceWith(
        MockClient((_) async => throw http.ClientException('no route')),
      );
      await expectLater(
        service.submit(
          category: 'bug',
          typeLabel: '问题反馈',
          contact: '',
          message: '断网提交',
        ),
        throwsA(isA<ApiNetworkException>()),
      );
    });

    test('响应缺工单号抛 ApiParseException', () async {
      final service = serviceWith(
        MockClient((_) async => http.Response('{"ok":true}', 200)),
      );
      await expectLater(
        service.submit(
          category: 'bug',
          typeLabel: '问题反馈',
          contact: '',
          message: '响应异常',
        ),
        throwsA(isA<ApiParseException>()),
      );
    });
  });
}
