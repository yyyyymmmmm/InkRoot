// UI-chain regression tests for Issue #19 (workstream 2):
// settings probe source, login URL validation, share-link guards.
import 'package:flutter/material.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:inkroot/models/note_model.dart';
import 'package:inkroot/providers/app_provider.dart';
import 'package:inkroot/screens/login_screen.dart';
import 'package:inkroot/screens/server_info_screen.dart';
import 'package:inkroot/services/database_service.dart';
import 'package:inkroot/services/note_actions_service.dart';
import 'package:inkroot/services/preferences_service.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class _FakeSecureStorage extends FlutterSecureStorage {
  final Map<String, String> store = {};
  @override
  Future<String?> read({
    required String key,
    IOSOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    MacOsOptions? mOptions,
    WindowsOptions? wOptions,
  }) async =>
      store[key];
  @override
  Future<void> write({
    required String key,
    required String? value,
    IOSOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    MacOsOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (value == null) {
      store.remove(key);
    } else {
      store[key] = value;
    }
  }

  @override
  Future<void> delete({
    required String key,
    IOSOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    MacOsOptions? mOptions,
    WindowsOptions? wOptions,
  }) async =>
      store.remove(key);
}

class _FakeLoginProvider extends AppProvider {
  _FakeLoginProvider(
      {required super.databaseService, required super.preferencesService,});
  String? capturedServerUrl;
  int attempts = 0;
  @override
  Future<(bool, String?)> loginWithPassword(
    String serverUrl,
    String username,
    String password, {
    bool remember = true,
  }) async {
    attempts++;
    capturedServerUrl = serverUrl;
    return (false, '服务器连不上（测试）');
  }
}

Note _note({String id = 'abc123', bool synced = true}) => Note(
      id: id,
      content: 'x',
      createdAt: DateTime(2026),
      updatedAt: DateTime(2026),
      isSynced: synced,
      visibility: 'PUBLIC',
    );

void main() {
  group('probeMemosConnection (settings page, item 5)', () {
    test(
        'auth/me 200 with current token reports connected even when '
        'profile would 401', () async {
      final seen = <String>[];
      final client = MockClient((request) async {
        seen.add('${request.url.path} ${request.headers['Authorization']}');
        if (request.url.path.endsWith('/auth/me')) {
          return http.Response('{"name":"users/1"}', 200);
        }
        return http.Response('unauthorized', 401);
      });
      final healthy = await probeMemosConnection(
        baseUrl: 'http://192.168.1.100:5230/',
        token: 'live-token',
        client: client,
      );
      expect(healthy, isTrue);
      expect(seen.first, '/api/v1/auth/me Bearer live-token');
    });

    test('26.x prefix fallback: /api/auth/me', () async {
      final client = MockClient((request) async {
        return request.url.path == '/api/auth/me'
            ? http.Response('{}', 200)
            : http.Response('gone', 410);
      });
      expect(
        await probeMemosConnection(
          baseUrl: 'https://memos.example.com',
          token: 't',
          client: client,
        ),
        isTrue,
      );
    });

    test('no token falls back to instance profile, sub-path preserved',
        () async {
      String? seenPath;
      final client = MockClient((request) async {
        seenPath = request.url.path;
        return http.Response('{"version":"0.29.1"}', 200);
      });
      final healthy = await probeMemosConnection(
        baseUrl: 'http://192.168.1.100:5230/memos',
        client: client,
      );
      expect(healthy, isTrue);
      expect(seenPath, '/memos/api/v1/instance/profile');
    });

    test('all endpoints failing reports unhealthy', () async {
      final client = MockClient((_) async => http.Response('no', 500));
      expect(
        await probeMemosConnection(
          baseUrl: 'http://192.168.1.100:5230',
          token: 't',
          client: client,
        ),
        isFalse,
      );
    });
  });

  group('login server URL (item 6)', () {
    test('bare private IP:port normalizes to http', () {
      expect(normalizeServerUrlInput('192.168.1.100:5230'),
          'http://192.168.1.100:5230',);
      expect(
          normalizeServerUrlInput('localhost:5230'), 'http://localhost:5230',);
      expect(normalizeServerUrlInput('[::1]:5230'), 'http://[::1]:5230');
    });

    test('bare public host defaults to https, path kept, slashes trimmed', () {
      expect(normalizeServerUrlInput('memos.example.com/memos///'),
          'https://memos.example.com/memos',);
      expect(normalizeServerUrlInput('HTTP://192.168.1.100:5230/'),
          'http://192.168.1.100:5230',);
    });

    test('validator accepts http IP, rejects empty/garbage', () {
      expect(validateServerUrlInput('192.168.1.100:5230'), isNull);
      expect(validateServerUrlInput('http://10.0.0.5:5230'), isNull);
      expect(validateServerUrlInput(''), isNotNull);
      expect(validateServerUrlInput('not a url'), isNotNull);
    });

    test('cleartext detection', () {
      expect(isCleartextServerUrl('192.168.1.100:5230'), isTrue);
      expect(isCleartextServerUrl('https://memos.example.com'), isFalse);
    });
  });

  group('share link guards (item 9)', () {
    test('buildMemoShareUrl never produces null/m/id', () {
      expect(buildMemoShareUrl(null, 'abc'), isNull);
      expect(buildMemoShareUrl('', 'abc'), isNull);
      expect(
          buildMemoShareUrl('http://h:5230/', 'a/b'), 'http://h:5230/m/a%2Fb',);
    });

    test('block reasons: logged out, local note, no server', () {
      expect(
        shareLinkBlockReason(
            note: _note(), serverUrl: 'http://h', isLoggedIn: false,),
        isNotNull,
      );
      expect(
        shareLinkBlockReason(
            note: _note(id: 'local_1', synced: false),
            serverUrl: 'http://h',
            isLoggedIn: true,),
        isNotNull,
      );
      expect(
        shareLinkBlockReason(note: _note(), serverUrl: null, isLoggedIn: true),
        isNotNull,
      );
      expect(
        shareLinkBlockReason(
            note: _note(), serverUrl: 'http://h', isLoggedIn: true,),
        isNull,
      );
    });

    test('anonymous access: 401 means private mode, 200 reachable', () async {
      final privateClient =
          MockClient((_) async => http.Response('login required', 401));
      expect(
        await verifyMemoAnonymousAccess(
          serverUrl: 'http://h:5230',
          noteId: 'abc',
          client: privateClient,
        ),
        isFalse,
      );
      final publicClient = MockClient((_) async => http.Response('{}', 200));
      expect(
        await verifyMemoAnonymousAccess(
          serverUrl: 'http://h:5230',
          noteId: 'abc',
          client: publicClient,
        ),
        isTrue,
      );
    });
  });

  testWidgets(
      'login: http IP submittable, cleartext warned, error shown, '
      'loading resets', (tester) async {
    sqfliteFfiInit();
    SharedPreferences.setMockInitialValues({});
    // Real async IO must run outside the FakeAsync zone of testWidgets.
    late final Database db;
    late final _FakeLoginProvider provider;
    await tester.runAsync(() async {
      db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
      await DatabaseService.createSchema(db);
      provider = _FakeLoginProvider(
        databaseService: DatabaseService.forTesting(db),
        preferencesService: PreferencesService.forTesting(_FakeSecureStorage()),
      );
    });
    tester.view.physicalSize = const Size(800, 1800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      ChangeNotifierProvider<AppProvider>.value(
        value: provider,
        child: const MaterialApp(home: LoginScreen()),
      ),
    );
    await tester.pump(const Duration(milliseconds: 600));

    // Custom-server-only login: no official/custom selector, the
    // server field is always visible and starts empty (no default
    // server is ever pre-filled or silently connected to).
    expect(find.byType(DropdownButton<bool>), findsNothing);
    expect(find.text('官方服务器'), findsNothing);
    expect(find.text('立即注册'), findsNothing);
    final fields = find.byType(TextFormField);
    final serverField = tester.widget<TextFormField>(fields.at(0));
    expect(serverField.controller?.text ?? '', isEmpty);

    // Empty server address cannot log in: validation error, no attempt.
    await tester.enterText(fields.at(1), 'alice');
    await tester.enterText(fields.at(2), 'secret');
    await tester.pump(const Duration(milliseconds: 100));
    final loginButtonEmpty = find.text('登录');
    await tester.ensureVisible(loginButtonEmpty);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(loginButtonEmpty);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.ensureVisible(fields.at(0));
    await tester.pump(const Duration(milliseconds: 400));
    expect(provider.attempts, 0);
    expect(find.textContaining('请填写服务器地址'), findsOneWidget);

    await tester.enterText(fields.at(0), '192.168.1.100:5230');
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.textContaining('http 明文'), findsOneWidget);

    await tester.enterText(fields.at(1), 'alice');
    await tester.enterText(fields.at(2), 'secret');
    await tester.pump(const Duration(milliseconds: 100));

    final loginButton = find.text('登录');
    await tester.ensureVisible(loginButton);
    await tester.tap(loginButton);
    await tester.pump(const Duration(milliseconds: 400));
    await tester.pump(const Duration(milliseconds: 400));

    expect(provider.attempts, 1);
    expect(provider.capturedServerUrl, 'http://192.168.1.100:5230');
    expect(find.textContaining('服务器连不上'), findsWidgets);

    // Loading reset: the button accepts another tap.
    await tester.tap(loginButton);
    await tester.pump(const Duration(milliseconds: 400));
    expect(provider.attempts, 2);

    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(() => db.close());
  });

  testWidgets('login: saved custom server address is refilled',
      (tester) async {
    sqfliteFfiInit();
    SharedPreferences.setMockInitialValues({
      'custom_server_url': 'https://memos.example.com',
    });
    late final Database db;
    late final _FakeLoginProvider provider;
    await tester.runAsync(() async {
      db = await databaseFactoryFfi.openDatabase(inMemoryDatabasePath);
      await DatabaseService.createSchema(db);
      provider = _FakeLoginProvider(
        databaseService: DatabaseService.forTesting(db),
        preferencesService: PreferencesService.forTesting(_FakeSecureStorage()),
      );
    });
    tester.view.physicalSize = const Size(800, 1800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      ChangeNotifierProvider<AppProvider>.value(
        value: provider,
        child: const MaterialApp(home: LoginScreen()),
      ),
    );
    await tester.pump(const Duration(milliseconds: 600));

    final fields = find.byType(TextFormField);
    final serverField = tester.widget<TextFormField>(fields.at(0));
    expect(serverField.controller?.text, 'https://memos.example.com');
    expect(provider.attempts, 0);

    await tester.pumpWidget(const SizedBox());
    await tester.runAsync(() => db.close());
  });
}
