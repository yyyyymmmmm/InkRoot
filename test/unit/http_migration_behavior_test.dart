// 迁移到底座后各服务语义不变的行为测试（每服务至少一例）。
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:inkroot/models/note_model.dart';
import 'package:inkroot/models/webdav_config.dart';
import 'package:inkroot/services/ai_enhanced_service.dart';
import 'package:inkroot/services/ai_insight_engine.dart';
import 'package:inkroot/services/ai_related_notes_service.dart';
import 'package:inkroot/services/baidu_speech_service.dart';
import 'package:inkroot/services/cloud_verification_service.dart';
import 'package:inkroot/services/deepseek_api_service.dart';
import 'package:inkroot/services/feature_flag_service.dart';
import 'package:inkroot/services/http/api_client.dart';
import 'package:inkroot/services/intelligent_related_notes_service.dart';
import 'package:inkroot/services/notion_api_service.dart';
import 'package:inkroot/services/webdav_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

ApiClient _mockApi(MockClient mock) => ApiClient(client: mock, logger: (_) {});

http.Response _chatResponse(String content) => http.Response.bytes(
      utf8.encode(
        jsonEncode({
          'choices': [
            {
              'message': {'content': content},
            },
          ],
        }),
      ),
      200,
      headers: {'content-type': 'application/json; charset=utf-8'},
    );

Note _note(String id, String content) => Note(
      id: id,
      content: content,
      createdAt: DateTime(2026),
      updatedAt: DateTime(2026),
    );

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('DeepSeek chat 解析内容、401 映射中文错误', () async {
    final ok = DeepSeekApiService(
      apiUrl: 'https://api.deepseek.com',
      apiKey: 'k',
      apiClient: _mockApi(
        MockClient((_) async => _chatResponse('你好')),
      ),
    );
    final (content, error) = await ok.chat(
      messages: [
        {'role': 'user', 'content': 'hi'},
      ],
    );
    expect(content, '你好');
    expect(error, isNull);

    final bad = DeepSeekApiService(
      apiUrl: 'https://api.deepseek.com',
      apiKey: 'k',
      apiClient: _mockApi(
        MockClient((_) async => http.Response('unauthorized', 401)),
      ),
    );
    final (_, badError) = await bad.chat(
      messages: [
        {'role': 'user', 'content': 'hi'},
      ],
    );
    expect(badError, contains('API密钥无效'));
  });

  test('AIEnhanced generateTags 经底座解析标签', () async {
    final service = AIEnhancedService(
      apiClient: _mockApi(
        MockClient(
          (_) async => _chatResponse('Flutter\n移动开发'),
        ),
      ),
    );
    final (tags, error) = await service.generateTags(
      content: 'Flutter 状态管理笔记',
      apiKey: 'k',
      apiUrl: 'https://api.example.com',
      model: 'm',
    );
    expect(error, isNull);
    expect(tags, contains('Flutter'));
  });

  test('AIInsightEngine analyze 经底座调用 AI 并返回内容', () async {
    final engine = AIInsightEngine()
      ..setApiClientForTesting(
        _mockApi(
          MockClient(
            (_) async => _chatResponse('这是一段足够长的摘要内容，介绍主题与结论，适合回看卡片使用。'),
          ),
        ),
      );
    final note = _note('insight-1', '关于状态管理的一篇笔记，记录了方案对比与结论。');
    final result = await engine.analyze(
      note: note,
      allNotes: [note],
      apiKey: 'k',
      apiUrl: 'https://api.example.com',
      model: 'deepseek-chat',
      type: AnalysisType.summary,
    );
    expect(result.content, contains('摘要'));
  });

  test('AIRelatedNotes Chat 策略经底座解析相关笔记', () async {
    final current = _note('1', 'Flutter 状态管理');
    final related = _note('2', 'Provider 用法');
    final service = AIRelatedNotesService(
      apiClient: _mockApi(
        MockClient((_) async => _chatResponse('ID:1:90')),
      ),
    );
    final results = await service.findRelatedNotes(
      currentNote: current,
      allNotes: [current, related],
      apiKey: 'k',
      apiUrl: 'https://api.example.com',
      model: 'deepseek-chat',
    );
    expect(results.map((r) => r.note.id), contains('2'));
  });

  test('IntelligentRelatedNotes AI 深度分析经底座解析', () async {
    final current = _note('1', 'Flutter 状态管理 Provider 方案对比 #Flutter');
    final related = _note('2', 'Flutter 状态管理 Provider 用法详解 #Flutter');
    final service = IntelligentRelatedNotesService(
      apiClient: _mockApi(
        MockClient(
          (_) async => _chatResponse('1|CONTINUE|90|延续学习'),
        ),
      ),
    );
    final result = await service.findIntelligentRelatedNotes(
      currentNote: current,
      allNotes: [current, related],
      apiKey: 'k',
      apiUrl: 'https://api.example.com',
      model: 'deepseek-chat',
    );
    expect(result.allRelations.map((r) => r.note.id), contains('2'));
  });

  test('Notion 鉴权头由底座注入、testConnection 语义不变', () async {
    String? seenAuth;
    String? seenVersion;
    final service = NotionApiService(
      apiClient: ApiClient(
        client: MockClient((request) async {
          seenAuth = request.headers['Authorization'];
          seenVersion = request.headers['Notion-Version'];
          return http.Response('{"object":"user"}', 200);
        }),
        authTokenProvider: () => 'notion-secret',
        logger: (_) {},
      ),
    );
    expect(await service.testConnection(), isFalse); // 未 setAccessToken
    service.setAccessToken('notion-secret');
    expect(await service.testConnection(), isTrue);
    expect(seenAuth, 'Bearer notion-secret');
    expect(seenVersion, '2022-06-28');
  });

  test('CloudVerification 未注入密钥时降级 null、版本比较不变', () async {
    final service = CloudVerificationService(
      apiClient: _mockApi(
        MockClient((_) async => http.Response('{}', 200)),
      ),
    );
    // 测试环境无构建注入 appKey，enableCloudVerification 为假。
    expect(await service.fetchAppConfig(), isNull);
    expect(await service.fetchAppNotice(), isNull);
    expect(service.isVersionNewer('1.1.13', '1.2.0'), isTrue);
    expect(service.isVersionNewer('1.2.0', '1.1.13'), isFalse);
  });

  test('BaiduSpeech token 经底座获取、testConnection 语义不变', () async {
    final service = BaiduSpeechService()
      ..setApiClientForTesting(
        _mockApi(
          MockClient(
            (_) async => http.Response(
              jsonEncode({
                'access_token': 'baidu-token',
                'expires_in': 2592000,
              }),
              200,
            ),
          ),
        ),
      );
    expect(await service.getAccessToken(), 'baidu-token');
    expect(await service.testConnection(), isTrue);
  });

  test('FeatureFlag 本地读写与远程刷新不崩', () async {
    final service = FeatureFlagService()
      ..setApiClientForTesting(
        _mockApi(MockClient((_) async => http.Response('{}', 200))),
      );
    await service.setFlag('http_foundation_test', true);
    expect(service.getBool('http_foundation_test'), isTrue);
    await service.refresh(); // 无远程 URL 时静默跳过
    expect(service.getBool('http_foundation_test'), isTrue);
  });

  test('WebDavService 未初始化/无效配置语义不变', () async {
    final service = WebDavService();
    await expectLater(service.exists('/x'), throwsA(isA<Exception>()));
    await expectLater(
      service.initialize(
        WebDavConfig(serverUrl: '', username: '', password: ''),
      ),
      throwsA(isA<Exception>()),
    );
    expect(ApiTimeouts.standard, const Duration(seconds: 30));
  });
}
