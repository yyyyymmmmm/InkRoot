// ============================================================
// 新增 API 测试 · 语义化版本模型 / 26.10+ 前缀 / 410 切换 /
// 超时重试 / 注册分档 / 附件前缀
// ============================================================

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:inkroot/models/note_model.dart';
import 'package:inkroot/services/memos_api_service_fixed.dart';
import 'package:inkroot/services/memos_resource_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
  });

  group('MemosServerVersion 解析矩阵', () {
    test('VER-01 各版本档位与 API 前缀', () {
      final cases = <String, (MemosProtocolTier, String)>{
        '0.21.0': (MemosProtocolTier.legacy21, '/api/v1'),
        'v0.22.5': (MemosProtocolTier.cookie22To25, '/api/v1'),
        '0.25.3': (MemosProtocolTier.cookie22To25, '/api/v1'),
        '0.26.2': (MemosProtocolTier.modern26To31, '/api/v1'),
        '0.29.1': (MemosProtocolTier.modern26To31, '/api/v1'),
        '0.30.0': (MemosProtocolTier.modern26To31, '/api/v1'),
        '0.31.0': (MemosProtocolTier.modern26To31, '/api/v1'),
        '26.10.0': (MemosProtocolTier.current26Plus, '/api'),
        '26.11.3': (MemosProtocolTier.current26Plus, '/api'),
      };
      for (final entry in cases.entries) {
        final v = MemosServerVersion.tryParse(entry.key);
        expect(v, isNotNull, reason: entry.key);
        expect(v!.tier, entry.value.$1, reason: entry.key);
        expect(v.apiPrefix, entry.value.$2, reason: entry.key);
      }
    });

    test('VER-02 26.11.3 不再被误判为 minor=11 旧版', () {
      final v = MemosServerVersion.tryParse('26.11.3')!;
      expect(v.major, 26);
      expect(v.minor, 11);
      expect(v.patch, 3);
      expect(v.legacyInt, 2611);
      expect(v.legacyInt, greaterThan(27));
      expect(
        MemosServerVersion.fromLegacyInt(2611),
        const MemosServerVersion(26, 11, 0),
      );
      expect(
        MemosServerVersion.fromLegacyInt(29),
        const MemosServerVersion(0, 29, 0),
      );
    });

    test('VER-03 无法解析返回 null', () {
      expect(MemosServerVersion.tryParse(null), isNull);
      expect(MemosServerVersion.tryParse(''), isNull);
      expect(MemosServerVersion.tryParse('unknown'), isNull);
      expect(MemosServerVersion.tryParse('v1'), isNull);
    });
  });

  group('26.11.3 全链路（/api 前缀）', () {
    test('VER-04 profile→signin→auth/me→memos→relations 全走 /api', () async {
      const baseUrl = 'https://memos.example.com';
      await MemosApiServiceFixed.invalidateVersionCache(baseUrl);
      final requested = <String>[];

      final mock = MockClient((req) async {
        requested.add('${req.method} ${req.url.path}');
        switch (req.url.path) {
          case '/api/instance/profile':
            return http.Response(
              jsonEncode({'version': '26.11.3', 'instanceUrl': baseUrl}),
              200,
            );
          case '/api/auth/signin':
            final body = jsonDecode(req.body) as Map<String, dynamic>;
            expect(body['passwordCredentials'], isA<Map>());
            return http.Response(
              jsonEncode({
                'user': {'name': 'users/alice', 'username': 'alice'},
                'accessToken': 'tok-26',
                'accessTokenExpireTime': '2026-12-06T08:00:00Z',
              }),
              200,
            );
          case '/api/auth/me':
            return http.Response(
              jsonEncode({
                'user': {
                  'name': 'users/alice',
                  'username': 'alice',
                  'displayName': 'Alice L',
                  'role': 'ADMIN',
                },
              }),
              200,
            );
          case '/api/memos':
            if (req.method == 'GET') {
              return http.Response(
                jsonEncode({
                  'memos': [
                    {
                      'name': 'memos/AbC123xYz',
                      'creator': 'users/alice',
                      'content': 'from 26',
                      'visibility': 'PRIVATE',
                      'state': 'NORMAL',
                      'pinned': true,
                      'attachments': <dynamic>[],
                      'relations': <dynamic>[],
                      'createTime': '2026-12-01T08:00:00Z',
                      'updateTime': '2026-12-01T09:00:00Z',
                    },
                  ],
                  'nextPageToken': '',
                }),
                200,
              );
            }
            return http.Response('{}', 404);
          case '/api/memos/AbC123xYz/relations':
            if (req.method == 'GET') {
              return http.Response(jsonEncode({'relations': []}), 200);
            }
            final body = jsonDecode(req.body) as Map<String, dynamic>;
            expect(body['name'], 'memos/AbC123xYz');
            expect(body['relations'], hasLength(1));
            return http.Response(
              jsonEncode({'relations': body['relations']}),
              200,
            );
          default:
            return http.Response('{"code":5,"message":"not found"}', 404);
        }
      });

      final probe = await http.runWithClient(
        () => MemosApiServiceFixed.probeServer(baseUrl),
        () => mock,
      );
      expect(probe.version, const MemosServerVersion(26, 11, 3));
      expect(probe.profilePath, '/api/instance/profile');

      final token = await http.runWithClient(
        () => MemosApiServiceFixed(baseUrl: baseUrl)
            .createAccessToken('alice', 'pass123'),
        () => mock,
      );
      expect(token, 'tok-26');

      final svc = MemosApiServiceFixed(baseUrl: baseUrl, token: token);
      final user = await http.runWithClient(svc.getUserInfo, () => mock);
      expect(user.username, 'alice');
      expect(user.nickname, 'Alice L');

      final result = await http.runWithClient(svc.getMemos, () => mock);
      final note = Note.fromJson(
        (result['memos'] as List<dynamic>).single as Map<String, dynamic>,
      );
      expect(note.content, 'from 26');
      expect(note.isPinned, isTrue);

      final ok = await http.runWithClient(
        () => svc.addMemoReference('AbC123xYz', 'QwErTy456'),
        () => mock,
      );
      expect(ok, isTrue);

      for (final line in requested) {
        expect(line, isNot(contains('/api/v1/')), reason: line);
      }
    });

    test('VER-05 旧前缀 410 自动切 /api 重试并更新缓存', () async {
      const baseUrl = 'https://upgraded.example.com';
      await MemosApiServiceFixed.invalidateVersionCache(baseUrl);
      var upgraded = false;
      final requested = <String>[];

      final mock = MockClient((req) async {
        requested.add('${req.method} ${req.url.path}');
        if (!upgraded) {
          if (req.url.path == '/api/v1/instance/profile') {
            return http.Response(jsonEncode({'version': '0.31.0'}), 200);
          }
          return http.Response('{}', 404);
        }
        switch (req.url.path) {
          case '/api/instance/profile':
            return http.Response(jsonEncode({'version': '26.11.3'}), 200);
          case '/api/v1/memos':
            return http.Response('{"code":12,"message":"gone"}', 410);
          case '/api/memos':
            return http.Response(jsonEncode({'memos': []}), 200);
          default:
            return http.Response('{"code":12,"message":"gone"}', 410);
        }
      });

      // 升级前：缓存 0.31.0
      final before = await http.runWithClient(
        () => MemosApiServiceFixed.detectServerVersion(baseUrl),
        () => mock,
      );
      expect(before, const MemosServerVersion(0, 31, 0));

      // 服务器升级到 26.11.3 后，旧前缀请求 410 应自动切新前缀
      upgraded = true;
      requested.clear();
      final svc = MemosApiServiceFixed(baseUrl: baseUrl, token: 'tok');
      final result = await http.runWithClient(svc.getMemos, () => mock);
      expect(result['memos'], isEmpty);
      expect(requested, contains('GET /api/v1/memos'));
      expect(requested, contains('GET /api/memos'));

      final detected = await http.runWithClient(
        () => MemosApiServiceFixed.detectServerVersion(baseUrl),
        () => mock,
      );
      expect(detected!.tier, MemosProtocolTier.current26Plus);
    });

    test('VER-06 缓存键稳定：尾斜杠形态共享同一缓存', () async {
      const baseUrl = 'http://192.168.1.100:5230';
      await MemosApiServiceFixed.invalidateVersionCache(baseUrl);
      var profileHits = 0;
      final mock = MockClient((req) async {
        if (req.url.path.endsWith('/instance/profile')) {
          profileHits++;
          return http.Response(jsonEncode({'version': '0.29.1'}), 200);
        }
        return http.Response('{}', 404);
      });

      final a = await http.runWithClient(
        () => MemosApiServiceFixed.detectServerVersion('$baseUrl//'),
        () => mock,
      );
      final b = await http.runWithClient(
        () => MemosApiServiceFixed.detectServerVersion(baseUrl),
        () => mock,
      );
      expect(a, const MemosServerVersion(0, 29, 1));
      expect(b, a);
      expect(profileHits, 1, reason: '规范化后应命中同一缓存，不重复探测');
    });
  });

  group('超时与重试', () {
    test('VER-07 请求挂起时按 requestTimeout 抛 TimeoutException', () async {
      const baseUrl = 'https://slow.example.com';
      await MemosApiServiceFixed.invalidateVersionCache(baseUrl);
      final mock = MockClient((req) async {
        if (req.url.path.endsWith('/instance/profile')) {
          return http.Response(jsonEncode({'version': '0.29.1'}), 200);
        }
        await Future<void>.delayed(const Duration(seconds: 5));
        return http.Response(jsonEncode({'memos': []}), 200);
      });

      final svc = MemosApiServiceFixed(
        baseUrl: baseUrl,
        token: 'tok',
        requestTimeout: const Duration(milliseconds: 100),
        retryBaseDelay: Duration.zero,
      );
      await expectLater(
        http.runWithClient(svc.getMemos, () => mock),
        throwsA(isA<TimeoutException>()),
      );
    });

    test('VER-08 幂等 GET 对 503 有限重试后成功', () async {
      const baseUrl = 'https://flaky.example.com';
      await MemosApiServiceFixed.invalidateVersionCache(baseUrl);
      var memosHits = 0;
      final mock = MockClient((req) async {
        if (req.url.path.endsWith('/instance/profile')) {
          return http.Response(jsonEncode({'version': '0.29.1'}), 200);
        }
        if (req.url.path.endsWith('/api/v1/memos')) {
          memosHits++;
          if (memosHits < 3) {
            return http.Response('{"message":"unavailable"}', 503);
          }
          return http.Response(jsonEncode({'memos': []}), 200);
        }
        return http.Response('{}', 404);
      });

      final svc = MemosApiServiceFixed(
        baseUrl: baseUrl,
        token: 'tok',
        retryBaseDelay: Duration.zero,
      );
      final result = await http.runWithClient(svc.getMemos, () => mock);
      expect(result['memos'], isEmpty);
      expect(memosHits, 3);
    });

    test('VER-09 非幂等 POST 不重试', () async {
      const baseUrl = 'https://flaky2.example.com';
      await MemosApiServiceFixed.invalidateVersionCache(baseUrl);
      var postHits = 0;
      final mock = MockClient((req) async {
        if (req.url.path.endsWith('/instance/profile')) {
          return http.Response(jsonEncode({'version': '0.29.1'}), 200);
        }
        if (req.method == 'POST') {
          postHits++;
          return http.Response('{"message":"unavailable"}', 503);
        }
        return http.Response('{}', 404);
      });

      final svc = MemosApiServiceFixed(
        baseUrl: baseUrl,
        token: 'tok',
        retryBaseDelay: Duration.zero,
      );
      await expectLater(
        http.runWithClient(
          () => svc.createMemo(content: 'hi'),
          () => mock,
        ),
        throwsA(isA<MemosApiException>()),
      );
      expect(postHits, 1);
    });
  });

  group('注册分档', () {
    test('VER-10 现代版走 POST /api/v1/users 且 body 为 user 字段直传', () async {
      const baseUrl = 'https://memos.example.com';
      await MemosApiServiceFixed.invalidateVersionCache(baseUrl);
      String? calledPath;
      Map<String, dynamic>? body;
      final mock = MockClient((req) async {
        if (req.url.path.endsWith('/instance/profile')) {
          return http.Response(jsonEncode({'version': '0.29.1'}), 200);
        }
        calledPath = req.url.path;
        body = jsonDecode(req.body) as Map<String, dynamic>;
        return http.Response(
          jsonEncode({
            'name': 'users/bob',
            'username': 'bob',
            'displayName': 'Bob',
            'role': 'USER',
          }),
          200,
        );
      });

      final user = await http.runWithClient(
        () => MemosApiServiceFixed(baseUrl: baseUrl)
            .register(username: 'bob', password: 'pass12345'),
        () => mock,
      );
      expect(calledPath, '/api/v1/users');
      expect(body?['username'], 'bob');
      expect(body?['password'], 'pass12345');
      expect(body, isNot(contains('user')), reason: 'proto body:"user" 是字段直传');
      expect(user.username, 'bob');
    });

    test('VER-11 26.x 走 POST /api/users', () async {
      const baseUrl = 'https://memos26.example.com';
      await MemosApiServiceFixed.invalidateVersionCache(baseUrl);
      String? calledPath;
      final mock = MockClient((req) async {
        if (req.url.path == '/api/instance/profile') {
          return http.Response(jsonEncode({'version': '26.11.3'}), 200);
        }
        calledPath = req.url.path;
        return http.Response(
          jsonEncode({'name': 'users/bob', 'username': 'bob'}),
          201,
        );
      });

      await http.runWithClient(
        () => MemosApiServiceFixed(baseUrl: baseUrl)
            .register(username: 'bob', password: 'pass12345'),
        () => mock,
      );
      expect(calledPath, '/api/users');
    });

    test('VER-12 users 端点 404 时回退旧 signup；409 不回退', () async {
      const baseUrl = 'https://old.example.com';
      await MemosApiServiceFixed.invalidateVersionCache(baseUrl);
      final called = <String>[];
      final mock = MockClient((req) async {
        called.add(req.url.path);
        if (req.url.path.endsWith('/instance/profile') ||
            req.url.path.endsWith('/workspace/profile')) {
          return http.Response(jsonEncode({'version': '0.24.0'}), 200);
        }
        if (req.url.path == '/api/v1/users') {
          return http.Response('{}', 404);
        }
        if (req.url.path == '/api/v1/auth/signup') {
          return http.Response(
            jsonEncode({'id': 7, 'username': 'bob'}),
            200,
          );
        }
        return http.Response('{}', 404);
      });

      final user = await http.runWithClient(
        () => MemosApiServiceFixed(baseUrl: baseUrl)
            .register(username: 'bob', password: 'pass12345'),
        () => mock,
      );
      expect(user.username, 'bob');
      expect(called, contains('/api/v1/auth/signup'));

      // 409 用户名已存在：真实拒绝，不得再打 signup
      await MemosApiServiceFixed.invalidateVersionCache(baseUrl);
      called.clear();
      final mock409 = MockClient((req) async {
        called.add(req.url.path);
        if (req.url.path.endsWith('/instance/profile')) {
          return http.Response(jsonEncode({'version': '0.29.1'}), 200);
        }
        return http.Response(
          jsonEncode({'code': 6, 'message': 'username already exists'}),
          409,
        );
      });
      await expectLater(
        http.runWithClient(
          () => MemosApiServiceFixed(baseUrl: baseUrl)
              .register(username: 'bob', password: 'pass12345'),
          () => mock409,
        ),
        throwsA(
          isA<MemosApiException>()
              .having((e) => e.statusCode, 'statusCode', 409),
        ),
      );
      expect(called, isNot(contains('/api/v1/auth/signup')));
    });
  });

  group('附件上传前缀', () {
    test('VER-13 26.x 附件走 /api/attachments', () async {
      const baseUrl = 'https://memos26.example.com';
      await MemosApiServiceFixed.invalidateVersionCache(baseUrl);
      final tmp = await Directory.systemTemp.createTemp('inkroot_w1');
      final file = File('${tmp.path}/pic.png');
      await file.writeAsBytes([1, 2, 3]);
      addTearDown(() => tmp.delete(recursive: true));

      String? calledPath;
      final mock = MockClient((req) async {
        if (req.url.path == '/api/instance/profile') {
          return http.Response(jsonEncode({'version': '26.11.3'}), 200);
        }
        calledPath = req.url.path;
        return http.Response(
          jsonEncode({
            'name': 'attachments/AbC123',
            'filename': 'pic.png',
            'type': 'image/png',
            'size': '3',
          }),
          200,
        );
      });

      final svc = MemosResourceService(baseUrl: baseUrl, token: 'tok');
      final result = await http.runWithClient(
        () => svc.uploadImage(file),
        () => mock,
      );
      expect(calledPath, '/api/attachments');
      expect(result['success'], isTrue);
      expect(result['serverPath'], '/file/attachments/AbC123/pic.png');
    });
  });

  group('updateUserInfo 现代字段', () {
    test('VER-14 0.29 改昵称走 users/{username} + displayName', () async {
      const baseUrl = 'https://memos.example.com';
      await MemosApiServiceFixed.invalidateVersionCache(baseUrl);
      String? patchPath;
      String? updateMask;
      Map<String, dynamic>? body;
      final mock = MockClient((req) async {
        if (req.url.path.endsWith('/instance/profile')) {
          return http.Response(jsonEncode({'version': '0.29.1'}), 200);
        }
        if (req.url.path == '/api/v1/auth/me') {
          return http.Response(
            jsonEncode({
              'user': {'name': 'users/alice', 'username': 'alice'},
            }),
            200,
          );
        }
        if (req.method == 'PATCH') {
          patchPath = req.url.path;
          updateMask = req.url.queryParameters['updateMask'];
          body = jsonDecode(req.body) as Map<String, dynamic>;
          return http.Response(
            jsonEncode({
              'name': 'users/alice',
              'username': 'alice',
              'displayName': body?['displayName'],
            }),
            200,
          );
        }
        return http.Response('{}', 404);
      });

      final svc = MemosApiServiceFixed(baseUrl: baseUrl, token: 'tok');
      final user = await http.runWithClient(
        () => svc.updateUserInfo(nickname: 'New Name'),
        () => mock,
      );
      expect(patchPath, '/api/v1/users/alice');
      expect(updateMask, 'display_name');
      expect(body?['displayName'], 'New Name');
      expect(user.nickname, 'New Name');
    });
  });
}
