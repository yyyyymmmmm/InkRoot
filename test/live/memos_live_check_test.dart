// Live end-to-end check of the client API layer against a real
// Memos server. Skipped unless MEMOS_LIVE_BASE_URL is set, so the
// normal test suite and CI stay hermetic.
//
// Run against a scratch instance, e.g.:
//   MEMOS_LIVE_BASE_URL=http://127.0.0.1:15230 \
//   MEMOS_LIVE_USER=contractuser MEMOS_LIVE_PASS='...' \
//   flutter test test/live/memos_live_check_test.dart
//
// Verified 2026-12-05 against official v0.29.1 (port 15230) and
// 26.11.3 (port 15231) binaries. Credentials come from the
// environment only; nothing secret is committed.
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:inkroot/services/memos_api_service_fixed.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  final baseUrl = Platform.environment['MEMOS_LIVE_BASE_URL'];
  final username = Platform.environment['MEMOS_LIVE_USER'];
  final password = Platform.environment['MEMOS_LIVE_PASS'];

  test(
    'live: probe -> login -> me -> list -> create -> delete',
    () async {
      SharedPreferences.setMockInitialValues({});
      final probe = await MemosApiServiceFixed.probeServer(baseUrl!);
      // ignore: avoid_print
      print(
        'probe: version=${probe.version} tier=${probe.tier} '
        'path=${probe.profilePath}',
      );
      expect(probe.isMemos, isTrue);
      expect(probe.version, isNotNull);

      final anon = MemosApiServiceFixed(baseUrl: baseUrl);
      final token = await anon.createAccessToken(username!, password!);
      expect(token, isNotEmpty);
      // ignore: avoid_print
      print('login: token acquired (${token.length} chars)');

      final api = MemosApiServiceFixed(baseUrl: baseUrl, token: token);
      final user = await api.getUserInfo();
      // ignore: avoid_print
      print('auth/me: username=${user.username}');
      expect(user.username, username);

      final before = await api.getMemos();
      final beforeCount = (before['memos'] as List<dynamic>).length;
      // ignore: avoid_print
      print('list: $beforeCount memos, isComplete=${before['isComplete']}');
      expect(before['isComplete'], isTrue);

      final created = await api.createMemo(
        content: 'live contract check ${DateTime.now().toIso8601String()}',
      );
      // ignore: avoid_print
      print('create: id=${created.id}');
      expect(created.id, isNotEmpty);

      final fetched = await api.getMemo(created.id);
      expect(fetched.id, created.id);

      await api.deleteMemo(created.id);
      // ignore: avoid_print
      print('delete: ok');

      final after = await api.getMemos();
      expect((after['memos'] as List<dynamic>).length, beforeCount);
    },
    skip: (baseUrl == null || username == null || password == null)
        ? 'MEMOS_LIVE_BASE_URL/USER/PASS not set'
        : false,
    timeout: const Timeout(Duration(minutes: 2)),
  );
}
