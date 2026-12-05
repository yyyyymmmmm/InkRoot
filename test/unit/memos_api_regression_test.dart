// ============================================================
// P0 回归测试 · Issue #19 根因链（API 层）
// 只使用修复前已存在的公开 API，确保修复前为运行时失败（红），
// 修复后转绿。新增 API 的测试见 memos_version_model_test.dart。
// ============================================================

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:inkroot/models/note_model.dart';
import 'package:inkroot/services/api_service_factory.dart';
import 'package:inkroot/services/memos_api_service_fixed.dart';
import 'package:shared_preferences/shared_preferences.dart';

Map<String, dynamic> _memo029({String uid = 'aB3dE5gH7jK9mN1p'}) => {
      'name': 'memos/$uid',
      'state': 'NORMAL',
      'creator': 'users/alice',
      'createTime': '2026-06-01T08:00:00Z',
      'updateTime': '2026-06-01T09:00:00Z',
      'displayTime': '2026-06-01T09:00:00Z',
      'content': 'hello #test',
      'visibility': 'PRIVATE',
      'tags': ['test'],
      'pinned': false,
      'attachments': [
        {
          'name': 'attachments/xY9zA1bC2dE3fG4h',
          'filename': 'pic.png',
          'type': 'image/png',
          'size': '12345',
        },
      ],
      'relations': [
        {
          'memo': {'name': 'memos/$uid'},
          'relatedMemo': {'name': 'memos/qW2eR4tY6uI8oP0a'},
          'type': 'REFERENCE',
        },
      ],
    };

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
  });

  group('Issue #19 · http IP + Memos 0.29.1 全链路', () {
    test('REG-01 profile→signin→auth/me→memos 全程保持 http 且解析出笔记', () async {
      const baseUrl = 'http://192.168.1.100:5230';
      await MemosApiServiceFixed.invalidateVersionCache(baseUrl);
      final requested = <String>[];

      final mock = MockClient((req) async {
        requested.add('${req.method} ${req.url}');
        switch (req.url.path) {
          case '/api/v1/instance/profile':
            return http.Response(
              jsonEncode({
                'version': '0.29.1',
                'instanceUrl': baseUrl,
              }),
              200,
            );
          case '/api/v1/auth/signin':
            final body = jsonDecode(req.body) as Map<String, dynamic>;
            expect(body['passwordCredentials'], isA<Map>());
            return http.Response(
              jsonEncode({
                'user': {'name': 'users/alice', 'username': 'alice'},
                'access_token': 'tok-029',
                'accessTokenExpiresAt': '2026-06-02T08:00:00Z',
              }),
              200,
            );
          case '/api/v1/auth/me':
            expect(req.headers['Authorization'], 'Bearer tok-029');
            return http.Response(
              jsonEncode({
                'user': {
                  'name': 'users/alice',
                  'username': 'alice',
                  'displayName': 'Alice',
                  'role': 'ADMIN',
                },
              }),
              200,
            );
          case '/api/v1/memos':
            return http.Response(
              jsonEncode({
                'memos': [_memo029()],
                'nextPageToken': '',
              }),
              200,
            );
          default:
            return http.Response('{"code":5,"message":"not found"}', 404);
        }
      });

      final token = await http.runWithClient(
        () => MemosApiServiceFixed(baseUrl: baseUrl)
            .createAccessToken('alice', 'pass123'),
        () => mock,
      );
      expect(token, 'tok-029');

      final svc = MemosApiServiceFixed(baseUrl: baseUrl, token: token);
      final user = await http.runWithClient(svc.getUserInfo, () => mock);
      expect(user.username, 'alice');
      expect(user.nickname, 'Alice');

      final result = await http.runWithClient(svc.getMemos, () => mock);
      final memos = result['memos'] as List<dynamic>;
      expect(memos, hasLength(1));
      final note = Note.fromJson(memos.single as Map<String, dynamic>);
      expect(note.id, 'aB3dE5gH7jK9mN1p');
      expect(note.content, 'hello #test');
      expect(note.rowStatus, 'NORMAL');
      expect(note.resourceList, hasLength(1));
      expect(note.relations, hasLength(1));

      // 全程不得把 http 升级为 https，也不得打旧 workspace/profile
      expect(requested, isNotEmpty);
      for (final line in requested) {
        expect(line, contains('http://192.168.1.100:5230/'));
        expect(line, isNot(contains('workspace/profile')));
      }
      expect(
        requested.any((l) => l.contains('/api/v1/instance/profile')),
        isTrue,
      );
    });

    test('REG-02 已缓存 0.29.1 时登录成功不降级版本缓存', () async {
      const baseUrl = 'http://192.168.1.100:5230';
      await MemosApiServiceFixed.invalidateVersionCache(baseUrl);
      final mock = MockClient((req) async {
        switch (req.url.path) {
          case '/api/v1/instance/profile':
            return http.Response(jsonEncode({'version': '0.29.1'}), 200);
          case '/api/v1/auth/signin':
            return http.Response(
              jsonEncode({'access_token': 'tok'}),
              200,
            );
          case '/api/v1/auth/me':
            return http.Response(
              jsonEncode({
                'user': {'name': 'users/alice', 'username': 'alice'},
              }),
              200,
            );
          default:
            return http.Response('{}', 404);
        }
      });

      final before = await http.runWithClient(
        () => MemosApiServiceFixed.getServerVersion(baseUrl),
        () => mock,
      );
      expect(before, 29);

      await http.runWithClient(
        () => MemosApiServiceFixed(baseUrl: baseUrl)
            .createAccessToken('alice', 'pass123'),
        () => mock,
      );
      await http.runWithClient(
        () =>
            MemosApiServiceFixed(baseUrl: baseUrl, token: 'tok').getUserInfo(),
        () => mock,
      );

      final after = await http.runWithClient(
        () => MemosApiServiceFixed.getServerVersion(baseUrl),
        () => mock,
      );
      expect(after, 29, reason: '登录/取用户成功不得把真版本 29 降级成协议档位 26');
    });

    test('REG-03 profile 探测全失败时不持久化猜测版本', () async {
      const baseUrl = 'http://10.0.0.9:5230';
      await MemosApiServiceFixed.invalidateVersionCache(baseUrl);
      var profileHits = 0;
      final mock = MockClient((req) async {
        if (req.url.path.contains('profile') ||
            req.url.path.endsWith('/status')) {
          profileHits++;
          return http.Response('{"message":"unauthenticated"}', 401);
        }
        return http.Response('{}', 404);
      });

      await http.runWithClient(
        () => MemosApiServiceFixed.getServerVersion(baseUrl),
        () => mock,
      );
      final prefs = await SharedPreferences.getInstance();
      final persisted = prefs
          .getKeys()
          .where((k) => k.contains('memos_server_version'))
          .toList();
      expect(persisted, isEmpty, reason: '探活失败不得把猜测版本落盘钉死');
      expect(profileHits, greaterThan(0));

      // 第二次调用应重新探测，而不是命中被钉死的猜测
      final hitsBefore = profileHits;
      await http.runWithClient(
        () => MemosApiServiceFixed.getServerVersion(baseUrl),
        () => mock,
      );
      expect(profileHits, greaterThan(hitsBefore));
    });
  });

  group('getMemos 响应 schema 校验（防删光本地数据）', () {
    const baseUrl = 'https://memos.example.com';

    Future<Map<String, dynamic>> runGetMemos(
      String body, {
      int status = 200,
    }) async {
      await MemosApiServiceFixed.invalidateVersionCache(baseUrl);
      final mock = MockClient((req) async {
        if (req.url.path.endsWith('/instance/profile')) {
          return http.Response(jsonEncode({'version': '0.29.1'}), 200);
        }
        if (req.url.path.endsWith('/api/v1/memos')) {
          return http.Response(body, status);
        }
        return http.Response('{}', 404);
      });
      final svc = MemosApiServiceFixed(baseUrl: baseUrl, token: 'tok');
      return http.runWithClient(svc.getMemos, () => mock);
    }

    test('REG-04 空壳 {} 不得当作成功空列表', () async {
      await expectLater(runGetMemos('{}'), throwsA(isA<Exception>()));
    });

    test('REG-05 memos:null 抛异常', () async {
      await expectLater(
        runGetMemos('{"memos":null}'),
        throwsA(isA<Exception>()),
      );
    });

    test('REG-06 字段改名（items）抛异常', () async {
      await expectLater(
        runGetMemos('{"items":[]}'),
        throwsA(isA<Exception>()),
      );
    });

    test('REG-07 200 返回 HTML 抛异常', () async {
      await expectLater(
        runGetMemos('<html><body>login</body></html>'),
        throwsA(isA<Exception>()),
      );
    });

    test('REG-08 真空列表 {"memos":[]} 正常返回', () async {
      final result = await runGetMemos('{"memos":[],"nextPageToken":""}');
      expect(result['memos'], isEmpty);
      expect(result['isComplete'], isTrue);
    });

    test('REG-09 nextPageToken 缺失/null/空串均终止分页', () async {
      for (final body in [
        jsonEncode({
          'memos': [_memo029()],
        }),
        jsonEncode({
          'memos': [_memo029()],
          'nextPageToken': null,
        }),
        jsonEncode({
          'memos': [_memo029()],
          'nextPageToken': '',
        }),
      ]) {
        final result = await runGetMemos(body);
        expect(result['memos'], hasLength(1));
        expect(result['isComplete'], isTrue);
      }
    });
  });

  group('服务端连字符 ID 不得误判本地', () {
    const baseUrl = 'https://memos.example.com';

    test('REG-10 连字符 ID 更新走 PATCH、删除走 DELETE', () async {
      await MemosApiServiceFixed.invalidateVersionCache(baseUrl);
      final called = <String>[];
      final mock = MockClient((req) async {
        called.add('${req.method} ${req.url.path}');
        if (req.url.path.endsWith('/instance/profile')) {
          return http.Response(jsonEncode({'version': '0.29.1'}), 200);
        }
        if (req.method == 'PATCH') {
          return http.Response(
            jsonEncode(_memo029(uid: 'abc-def-123')),
            200,
          );
        }
        if (req.method == 'DELETE') {
          return http.Response('', 200);
        }
        return http.Response('{}', 404);
      });

      final svc = MemosApiServiceFixed(baseUrl: baseUrl, token: 'tok');
      await http.runWithClient(
        () => svc.updateMemo('abc-def-123', content: 'edited'),
        () => mock,
      );
      await http.runWithClient(
        () => svc.deleteMemo('abc-def-123'),
        () => mock,
      );

      expect(called, contains('PATCH /api/v1/memos/abc-def-123'));
      expect(called, contains('DELETE /api/v1/memos/abc-def-123'));
      expect(
        called.any((l) => l.startsWith('POST /api/v1/memos')),
        isFalse,
        reason: '更新不得因连字符变成新建',
      );
    });

    test('REG-11 local_ 前缀仍判本地（更新转新建、删除不发请求）', () async {
      await MemosApiServiceFixed.invalidateVersionCache(baseUrl);
      final called = <String>[];
      final mock = MockClient((req) async {
        called.add('${req.method} ${req.url.path}');
        if (req.url.path.endsWith('/instance/profile')) {
          return http.Response(jsonEncode({'version': '0.29.1'}), 200);
        }
        if (req.method == 'POST' && req.url.path.endsWith('/api/v1/memos')) {
          return http.Response(jsonEncode(_memo029()), 201);
        }
        return http.Response('{}', 404);
      });

      final svc = MemosApiServiceFixed(baseUrl: baseUrl, token: 'tok');
      // 同时覆盖 createMemo 接受 201
      final note = await http.runWithClient(
        () => svc.updateMemo('local_123_0', content: 'draft'),
        () => mock,
      );
      expect(note.id, 'aB3dE5gH7jK9mN1p');
      await http.runWithClient(
        () => svc.deleteMemo('local_123_0'),
        () => mock,
      );
      expect(called.any((l) => l.startsWith('DELETE')), isFalse);
    });
  });

  group('URL 规范化（normalizeApiUrl）', () {
    test('REG-12 裸私网 IP:端口默认补 http 而非 https', () {
      expect(
        ApiServiceFactory.normalizeApiUrl('192.168.1.100:5230'),
        'http://192.168.1.100:5230',
      );
      expect(
        ApiServiceFactory.normalizeApiUrl('10.0.0.5:5230'),
        'http://10.0.0.5:5230',
      );
      expect(
        ApiServiceFactory.normalizeApiUrl('172.16.0.8:5230'),
        'http://172.16.0.8:5230',
      );
      expect(
        ApiServiceFactory.normalizeApiUrl('127.0.0.1:5230'),
        'http://127.0.0.1:5230',
      );
      expect(
        ApiServiceFactory.normalizeApiUrl('localhost:5230'),
        'http://localhost:5230',
      );
    });

    test('REG-13 公网域名默认补 https', () {
      expect(
        ApiServiceFactory.normalizeApiUrl('memos.example.com'),
        'https://memos.example.com',
      );
      expect(
        ApiServiceFactory.normalizeApiUrl('8.8.8.8:5230'),
        'https://8.8.8.8:5230',
      );
    });

    test('REG-14 双尾斜杠、子路径、大小写 scheme、query/fragment', () {
      expect(
        ApiServiceFactory.normalizeApiUrl('http://192.168.1.100:5230//'),
        'http://192.168.1.100:5230',
      );
      expect(
        ApiServiceFactory.normalizeApiUrl('https://host.example.com/memos/'),
        'https://host.example.com/memos',
      );
      expect(
        ApiServiceFactory.normalizeApiUrl('HTTP://192.168.1.100:5230/'),
        'http://192.168.1.100:5230',
      );
      expect(
        ApiServiceFactory.normalizeApiUrl(
          'https://host.example.com/memos?x=1#frag',
        ),
        'https://host.example.com/memos',
      );
    });

    test('REG-15 IPv6 方括号保留', () {
      expect(
        ApiServiceFactory.normalizeApiUrl('[::1]:5230'),
        'http://[::1]:5230',
      );
      expect(
        ApiServiceFactory.normalizeApiUrl('http://[fe80::1]:5230/'),
        'http://[fe80::1]:5230',
      );
    });

    test('REG-16 空串/无主机名抛 ApiError', () {
      expect(
        () => ApiServiceFactory.normalizeApiUrl(''),
        throwsA(isA<ApiError>()),
      );
      expect(
        () => ApiServiceFactory.normalizeApiUrl('https://'),
        throwsA(isA<ApiError>()),
      );
    });
  });

  group('validateApiUrl 假阳性', () {
    test('REG-17 任意服务返回 500/401/HTML 不得认定为 Memos', () async {
      for (final (status, body) in [
        (500, '{"error":"boom"}'),
        (401, '{"error":"unauthorized"}'),
        (200, '<html><body>hello</body></html>'),
        (200, '{"hello":"world"}'),
      ]) {
        final mock = MockClient(
          (req) async => http.Response(body, status),
        );
        await expectLater(
          http.runWithClient(
            () => ApiServiceFactory.validateApiUrl('https://example.com'),
            () => mock,
          ),
          throwsA(isA<ApiError>()),
          reason: 'status=$status body=$body 不应被认定为 Memos',
        );
      }
    });

    test('REG-18 真 Memos profile 形状可通过校验', () async {
      final mock = MockClient((req) async {
        if (req.url.path == '/api/v1/instance/profile') {
          return http.Response(
            jsonEncode({'version': '0.29.1', 'instanceUrl': ''}),
            200,
          );
        }
        return http.Response('{}', 404);
      });
      await http.runWithClient(
        () => ApiServiceFactory.validateApiUrl('http://192.168.1.100:5230'),
        () => mock,
      );
    });
  });
}
