import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:inkroot/config/app_config.dart';
import 'package:inkroot/models/remote_config.dart';
import 'package:inkroot/services/http/api_client.dart';
import 'package:inkroot/services/remote_config_service.dart';

ApiClient _mockApi(MockClient client) =>
    ApiClient(client: client, logger: (_) {});

void main() {
  group('RemoteConfig 解析', () {
    test('完整字段解析', () {
      final config = RemoteConfig.fromJson({
        'latestVersion': '1.2.0',
        'downloadUrl':
            'https://github.com/yyyyymmmmm/InkRoot/releases/tag/v1.2.0',
        'releaseNotes': ['新功能', ' 修复 ', ''],
        'announcement': {
          'title': '维护通知',
          'body': '今晚维护',
          'url': 'https://example.com/notice',
        },
        'minSupportedVersion': '1.1.0',
      });
      expect(config.latestVersion, '1.2.0');
      expect(config.releaseNotes, ['新功能', '修复']);
      expect(config.announcement?.title, '维护通知');
      expect(config.announcement?.isEmpty, isFalse);
      expect(config.minSupportedVersion, '1.1.0');
    });

    test('公告为空/null/缺字段不展示', () {
      expect(RemoteConfig.fromJson({}).announcement, isNull);
      expect(
        RemoteConfig.fromJson({'announcement': null}).announcement,
        isNull,
      );
      final empty = RemoteConfig.fromJson({
        'announcement': {'title': 'x', 'body': '  '},
      });
      expect(empty.announcement?.isEmpty, isTrue);
    });

    test('形状写错的字段按缺省处理不崩', () {
      final config = RemoteConfig.fromJson({
        'latestVersion': 123,
        'releaseNotes': 'not-a-list',
        'announcement': 'not-a-map',
      });
      expect(config.latestVersion, '');
      expect(config.releaseNotes, isEmpty);
      expect(config.announcement, isNull);
      expect(config.hasUpdate('1.0.0'), isFalse);
    });
  });

  group('版本比较', () {
    test('新旧判定', () {
      expect(compareVersions('1.1.13', '1.2.0'), lessThan(0));
      expect(compareVersions('1.2.0', '1.1.13'), greaterThan(0));
      expect(compareVersions('1.2.0', '1.2.0'), 0);
      expect(compareVersions('1.2', '1.2.0'), 0);
      expect(compareVersions('v1.2.1', '1.2.0'), greaterThan(0));
      expect(compareVersions('1.2.0+10120', '1.2.0'), 0);
      expect(compareVersions('26.11.3', '26.11.10'), lessThan(0));
    });

    test('hasUpdate / isForceUpdate', () {
      const config = RemoteConfig(
        latestVersion: '1.2.0',
        minSupportedVersion: '1.1.0',
      );
      expect(config.hasUpdate('1.1.13'), isTrue);
      expect(config.hasUpdate('1.2.0'), isFalse);
      expect(config.hasUpdate('1.3.0'), isFalse);
      expect(config.isForceUpdate('1.0.9'), isTrue);
      expect(config.isForceUpdate('1.1.0'), isFalse);
      expect(const RemoteConfig().hasUpdate('1.0.0'), isFalse);
      expect(const RemoteConfig().isForceUpdate('1.0.0'), isFalse);
    });
  });

  group('RemoteConfigService 双源', () {
    final primary = Uri.parse('https://cdn.example.com/remote-config.json');
    final fallback = Uri.parse('https://raw.example.com/remote-config.json');

    test('主源成功不碰备源', () async {
      final seen = <Uri>[];
      final service = RemoteConfigService(
        apiClient: _mockApi(
          MockClient((request) async {
            seen.add(request.url);
            return http.Response(
              jsonEncode({'latestVersion': '9.9.9'}),
              200,
            );
          }),
        ),
        sources: [primary, fallback],
      );
      final config = await service.fetch();
      expect(config?.latestVersion, '9.9.9');
      expect(seen, [primary]);
    });

    test('主源 404/网络失败自动切备源', () async {
      final seen = <Uri>[];
      final service = RemoteConfigService(
        apiClient: _mockApi(
          MockClient((request) async {
            seen.add(request.url);
            if (request.url == primary) {
              return http.Response('not found', 404);
            }
            return http.Response(
              jsonEncode({'latestVersion': '2.0.0'}),
              200,
            );
          }),
        ),
        sources: [primary, fallback],
      );
      expect((await service.fetch())?.latestVersion, '2.0.0');
      expect(seen, [primary, fallback]);
    });

    test('双源皆失败静默返回 null', () async {
      final service = RemoteConfigService(
        apiClient: _mockApi(
          MockClient((_) async => throw http.ClientException('offline')),
        ),
        sources: [primary, fallback],
      );
      expect(await service.fetch(), isNull);
    });

    test('主源返回非法 JSON 切备源', () async {
      final service = RemoteConfigService(
        apiClient: _mockApi(
          MockClient((request) async {
            if (request.url == primary) {
              return http.Response('<html>blocked</html>', 200);
            }
            return http.Response(
              jsonEncode({'latestVersion': '2.0.0'}),
              200,
            );
          }),
        ),
        sources: [primary, fallback],
      );
      expect((await service.fetch())?.latestVersion, '2.0.0');
    });

    test('默认双源为 jsDelivr 主、GitHub raw 备', () {
      const urls = AppConfig.remoteConfigUrlStrings;
      expect(urls.length, 2);
      expect(
        urls[0],
        contains('cdn.jsdelivr.net/gh/yyyyymmmmm/InkRoot@main/'),
      );
      expect(
        urls[1],
        contains('raw.githubusercontent.com/yyyyymmmmm/InkRoot/'),
      );
    });
  });
}
