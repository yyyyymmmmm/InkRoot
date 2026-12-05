// Contract tests against real Memos server responses.
//
// Fixtures under test/fixtures/memos/ were recorded 2026-12-05 from
// official release binaries (v0.29.1 and 26.11.3, linux/amd64,
// checksums verified). See test/fixtures/memos/README.md for how to
// re-record. These tests pin the client parser to actual server
// shapes so a Memos field rename breaks CI, not user sync.
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:inkroot/models/note_model.dart';
import 'package:inkroot/services/memos_api_service_fixed.dart';

Map<String, dynamic> fixture(String version, String name) {
  final file = File('test/fixtures/memos/$version/$name.json');
  return json.decode(file.readAsStringSync()) as Map<String, dynamic>;
}

void main() {
  group('Memos contract fixtures (recorded 2026-12-05)', () {
    for (final (version, expected, tier, prefix) in [
      (
        'v0.29.1',
        const MemosServerVersion(0, 29, 1),
        MemosProtocolTier.modern26To31,
        '/api/v1',
      ),
      (
        'v26.11.3',
        const MemosServerVersion(26, 11, 3),
        MemosProtocolTier.current26Plus,
        '/api',
      ),
    ]) {
      group(version, () {
        test('profile version parses to the expected tier and prefix', () {
          final profile = fixture(version, 'profile');
          final parsed = MemosServerVersion.tryParse(
            profile['version'] as String,
          );
          expect(parsed, expected);
          expect(parsed!.tier, tier);
          expect(parsed.apiPrefix, prefix);
        });

        test('signin carries accessToken and a user object', () {
          final signin = fixture(version, 'signin');
          expect(signin['accessToken'], isA<String>());
          expect(signin['accessToken'] as String, isNotEmpty);
          final user = signin['user'] as Map<String, dynamic>;
          expect(user['username'], 'contractuser');
          expect(user['displayName'], 'Contract User');
          expect(user.containsKey('nickname'), isFalse);
        });

        test('auth/me user uses displayName, never nickname', () {
          final me = fixture(version, 'auth_me');
          final user = me['user'] as Map<String, dynamic>;
          expect(user['name'], 'users/contractuser');
          expect(user['displayName'], isA<String>());
          expect(user.containsKey('nickname'), isFalse);
        });

        test('nickname update is rejected by the real server', () {
          final error = fixture(version, 'user_update_nickname_error');
          expect(error['code'], 3);
          expect(error['message'] as String, contains('nickname'));
        });

        test('empty memo list is {"memos":[],"nextPageToken":""}', () {
          // Pins the schema-guard assumption: a genuinely empty
          // account returns the memos key, so rejecting {} is safe.
          final empty = fixture(version, 'memos_empty');
          expect(empty['memos'], isEmpty);
          expect(empty['nextPageToken'], '');
        });

        test('memo list parses through Note.fromJson with all fields', () {
          final list = fixture(version, 'memos_list');
          final memos = list['memos'] as List<dynamic>;
          expect(memos, hasLength(2));
          final notes = memos
              .map((m) => Note.fromJson(m as Map<String, dynamic>))
              .toList();
          final edited = notes.firstWhere(
            (n) => n.content.contains('edited'),
          );
          expect(edited.id, isNotEmpty);
          expect(edited.id.contains('/'), isFalse);
          expect(edited.isPinned, isTrue);
          expect(edited.visibility, 'PRIVATE');
          expect(edited.rowStatus, 'NORMAL');
          expect(edited.tags, contains('contract'));
          expect(edited.creator, 'users/contractuser');
          expect(edited.createdAt.year, greaterThan(2020));
          expect(edited.relations, isNotEmpty);
          final relation = edited.relations.first;
          expect(relation['type'], 'REFERENCE');
          final other = notes.firstWhere((n) => n.id != edited.id);
          expect(other.visibility, 'PUBLIC');
          expect(other.isPinned, isFalse);
        });

        test('memo_get attachment shape matches the parser', () {
          final memo = fixture(version, 'memo_get');
          final note = Note.fromJson(memo);
          expect(note.resourceList, hasLength(1));
          final attachment = note.resourceList.first;
          expect(attachment['name'], startsWith('attachments/'));
          expect(attachment['filename'], 'contract.png');
          expect(attachment['type'], 'image/png');
          // size is a JSON string (int64) on the wire.
          expect(attachment['size'], isA<String>());
        });

        test('relations list shape', () {
          final relations = fixture(version, 'memo_relations_list');
          final list = relations['relations'] as List<dynamic>;
          expect(list, hasLength(1));
          final relation = list.first as Map<String, dynamic>;
          expect(relation['type'], 'REFERENCE');
          expect(
            (relation['memo'] as Map<String, dynamic>)['name'],
            startsWith('memos/'),
          );
          expect(
            (relation['relatedMemo'] as Map<String, dynamic>)['name'],
            startsWith('memos/'),
          );
        });

        test('wrong-password error shape is code+message', () {
          final error = fixture(version, 'signin_wrong_password');
          expect(error['code'], isA<int>());
          expect(error['message'], isA<String>());
        });
      });
    }

    test('expiry field was renamed between 0.29.1 and 26.11.3', () {
      final old = fixture('v0.29.1', 'signin');
      final current = fixture('v26.11.3', 'signin');
      expect(old.containsKey('accessTokenExpiresAt'), isTrue);
      expect(old.containsKey('accessTokenExpireTime'), isFalse);
      expect(current.containsKey('accessTokenExpireTime'), isTrue);
      expect(current.containsKey('accessTokenExpiresAt'), isFalse);
    });

    test('26.11.3 private mode: profile public, memos need auth', () {
      final profile = fixture('v26.11.3', 'profile_private');
      expect(profile['version'], '26.11.3');
      expect(profile['accessMode'], 'INSTANCE_ACCESS_MODE_PRIVATE');
      final anon = fixture('v26.11.3', 'memos_anon_private');
      expect(anon['code'], 16);
    });
  });
}
