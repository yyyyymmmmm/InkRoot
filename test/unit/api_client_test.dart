import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:inkroot/services/http/api_client.dart';

void main() {
  group('ApiClient 管线', () {
    test('超时抛 ApiTimeoutException 且兼容 TimeoutException', () async {
      final client = ApiClient(
        client: MockClient((_) => Completer<http.Response>().future),
        retryPolicy: ApiRetryPolicy.none,
        logger: (_) {},
      );
      await expectLater(
        client.get(
          Uri.parse('https://example.com/slow'),
          timeout: const Duration(milliseconds: 50),
        ),
        throwsA(
          isA<ApiTimeoutException>()
              .having((e) => e, 'is TimeoutException', isA<TimeoutException>())
              .having(
                (e) => e.duration,
                'duration',
                const Duration(milliseconds: 50),
              ),
        ),
      );
    });

    test('幂等 GET 对 503 有限重试，退避为基数 2 的幂', () async {
      var calls = 0;
      final delays = <Duration>[];
      final client = ApiClient(
        client: MockClient((_) async {
          calls++;
          return http.Response('busy', calls < 3 ? 503 : 200);
        }),
        logger: (_) {},
        sleeper: (d) async => delays.add(d),
      );
      final response = await client.get(Uri.parse('https://example.com/a'));
      expect(response.statusCode, 200);
      expect(calls, 3);
      expect(delays, [
        const Duration(milliseconds: 300),
        const Duration(milliseconds: 600),
      ]);
    });

    test('幂等 GET 网络错误重试耗尽抛 ApiNetworkException', () async {
      var calls = 0;
      final client = ApiClient(
        client: MockClient((_) async {
          calls++;
          throw http.ClientException('connection refused');
        }),
        logger: (_) {},
        sleeper: (_) async {},
      );
      await expectLater(
        client.get(Uri.parse('https://example.com/a')),
        throwsA(
          isA<ApiNetworkException>().having(
            (e) => e,
            'is ClientException',
            isA<http.ClientException>(),
          ),
        ),
      );
      expect(calls, 3);
    });

    test('非幂等 POST 不重试（503 与网络错误均一次）', () async {
      var calls = 0;
      final client = ApiClient(
        client: MockClient((_) async {
          calls++;
          return http.Response('busy', 503);
        }),
        logger: (_) {},
        sleeper: (_) async {},
      );
      final response = await client.post(
        Uri.parse('https://example.com/chat/completions'),
        body: '{}',
      );
      expect(response.statusCode, 503);
      expect(calls, 1);
    });

    test('显式 idempotent 的 POST 可重试', () async {
      var calls = 0;
      final client = ApiClient(
        client: MockClient((_) async {
          calls++;
          return http.Response('ok', calls < 2 ? 502 : 200);
        }),
        logger: (_) {},
        sleeper: (_) async {},
      );
      final response = await client.post(
        Uri.parse('https://example.com/auth/status'),
        idempotent: true,
      );
      expect(response.statusCode, 200);
      expect(calls, 2);
    });

    test('鉴权注入：provider token 注入且不覆盖显式 Authorization', () async {
      final seen = <String?>[];
      final client = ApiClient(
        client: MockClient((request) async {
          seen.add(request.headers['Authorization']);
          return http.Response('{}', 200);
        }),
        authTokenProvider: () => 'secret-token',
        logger: (_) {},
      );
      await client.get(Uri.parse('https://example.com/a'));
      await client.get(
        Uri.parse('https://example.com/b'),
        headers: {'Authorization': 'Bearer explicit'},
      );
      expect(seen, ['Bearer secret-token', 'Bearer explicit']);
    });

    test('日志脱敏：token/key/check 永不落日志', () async {
      final logs = <String>[];
      final client = ApiClient(
        client: MockClient((_) async => http.Response('{}', 200)),
        authTokenProvider: () => 'super-secret-token',
        logger: logs.add,
      );
      await client.get(
        Uri.parse(
          'https://example.com/api?check=abc123&token=xyz&api=ini',
        ),
        headers: {'Cookie': 'session=cookie-secret'},
      );
      final joined = logs.join('\n');
      expect(joined, isNot(contains('super-secret-token')));
      expect(joined, isNot(contains('abc123')));
      expect(joined, isNot(contains('xyz')));
      expect(joined, isNot(contains('cookie-secret')));
      expect(joined, contains('api=ini'));
      expect(joined, contains('***'));
    });

    test('四类错误映射：network/timeout/http/parse', () async {
      final network = ApiClient(
        client: MockClient(
          (_) async => throw http.ClientException('down'),
        ),
        retryPolicy: ApiRetryPolicy.none,
        logger: (_) {},
      );
      await expectLater(
        network.get(Uri.parse('https://example.com')),
        throwsA(isA<ApiNetworkException>()),
      );

      final httpError = ApiClient(
        client: MockClient((_) async => http.Response('nope', 401)),
        logger: (_) {},
      );
      await expectLater(
        httpError.getJson(Uri.parse('https://example.com')),
        throwsA(
          isA<ApiHttpException>().having((e) => e.statusCode, 'code', 401),
        ),
      );

      final parseError = ApiClient(
        client: MockClient((_) async => http.Response('<html>', 200)),
        logger: (_) {},
      );
      await expectLater(
        parseError.getJson(Uri.parse('https://example.com')),
        throwsA(isA<ApiParseException>()),
      );
    });

    test('getJson 正常解析且 HTTP 状态默认不抛（send 口径）', () async {
      final client = ApiClient(
        client: MockClient(
          (_) async => http.Response(jsonEncode({'ok': true}), 200),
        ),
        logger: (_) {},
      );
      expect(
        await client.getJson(Uri.parse('https://example.com')),
        {'ok': true},
      );
      final raw = await ApiClient(
        client: MockClient((_) async => http.Response('busy', 429)),
        logger: (_) {},
      ).get(Uri.parse('https://example.com'));
      expect(raw.statusCode, 429);
    });

    test('zone 注入：构造在 zone 外、请求在 runWithClient 内命中 Mock', () async {
      final client = ApiClient(logger: (_) {});
      final mock = MockClient(
        (_) async => http.Response('{"from":"mock"}', 200),
      );
      final response = await http.runWithClient(
        () => client.get(Uri.parse('https://example.com/a')),
        () => mock,
      );
      expect(response.body, contains('mock'));
    });
  });
}
