// Regression tests for the sync/provider chain (Issue #19 family):
// pagination footer stuck on "加载中", pull-to-refresh fake success,
// empty-remote deletion guard, and the token lifecycle.
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:inkroot/models/app_config_model.dart';
import 'package:inkroot/models/load_more_state.dart';
import 'package:inkroot/models/note_model.dart';
import 'package:inkroot/models/user_model.dart';
import 'package:inkroot/providers/app_provider.dart';
import 'package:inkroot/services/database_service.dart';
import 'package:inkroot/services/memos_api_service_fixed.dart';
import 'package:inkroot/services/preferences_service.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sqflite_common_ffi/sqflite_ffi.dart';

class FakeSecureStorage extends FlutterSecureStorage {
  final Map<String, String> values = {};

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
      values.remove(key);
    } else {
      values[key] = value;
    }
  }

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
      values[key];

  @override
  Future<void> delete({
    required String key,
    IOSOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    MacOsOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    values.remove(key);
  }

  @override
  Future<void> deleteAll({
    IOSOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    MacOsOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    values.clear();
  }

  @override
  Future<Map<String, String>> readAll({
    IOSOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    MacOsOptions? mOptions,
    WindowsOptions? wOptions,
  }) async =>
      Map.of(values);

  @override
  Future<bool> containsKey({
    required String key,
    IOSOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    MacOsOptions? mOptions,
    WindowsOptions? wOptions,
  }) async =>
      values.containsKey(key);
}

class FakeMemosApi extends MemosApiServiceFixed {
  FakeMemosApi({
    this.memosResponse = const {'memos': <dynamic>[], 'isComplete': true},
    this.failCreate = false,
  }) : super(baseUrl: 'http://192.168.1.100:5230', token: 'tok');

  Map<String, dynamic> memosResponse;
  bool failCreate;
  int createCalls = 0;
  int getMemosCalls = 0;

  @override
  Future<Map<String, dynamic>> getMemos({int pageSize = 1000}) async {
    getMemosCalls++;
    return memosResponse;
  }

  @override
  Future<Note> createMemo({
    required String content,
    String visibility = 'PRIVATE',
  }) async {
    createCalls++;
    if (failCreate) {
      throw Exception('create failed');
    }
    final now = DateTime.now();
    return Note(
      id: 'srv$createCalls',
      content: content,
      createdAt: now,
      updatedAt: now,
      creator: 'users/1',
      isSynced: true,
      visibility: visibility,
    );
  }

  @override
  Future<bool> logout() async => true;
}

Note makeNote({
  required String id,
  String content = 'hello',
  bool isSynced = false,
  String creator = 'local',
  String rowStatus = 'NORMAL',
  DateTime? updatedAt,
}) {
  final now = updatedAt ?? DateTime(2026, 1, 1);
  return Note(
    id: id,
    content: content,
    createdAt: now,
    updatedAt: now,
    creator: creator,
    isSynced: isSynced,
    rowStatus: rowStatus,
  );
}

Future<Database> openTestDb() async {
  sqfliteFfiInit();
  databaseFactory = databaseFactoryFfi;
  return databaseFactory.openDatabase(
    inMemoryDatabasePath,
    options: OpenDatabaseOptions(
      version: DatabaseService.schemaVersion,
      onConfigure: (db) => db.execute('PRAGMA foreign_keys = ON'),
      onCreate: (db, version) => DatabaseService.createSchema(db),
    ),
  );
}

User loggedInUser() => User(
      id: '1',
      username: 'alice',
      token: 'tok',
      serverUrl: 'http://192.168.1.100:5230',
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Database db;
  late DatabaseService databaseService;
  late FakeSecureStorage storage;
  late PreferencesService preferencesService;

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    db = await openTestDb();
    databaseService = DatabaseService.forTesting(db);
    storage = FakeSecureStorage();
    preferencesService = PreferencesService.forTesting(storage);
  });

  tearDown(() async {
    await db.close();
  });

  AppProvider makeProvider({FakeMemosApi? api, User? user}) => AppProvider(
        databaseService: databaseService,
        preferencesService: preferencesService,
        memosApiService: api,
        user: user,
        appConfig: AppConfig(
          memosApiUrl: 'http://192.168.1.100:5230',
          isLocalMode: false,
        ),
      );

  group('pagination state (footer 加载中)', () {
    test('loadNotesFromLocal full load leaves hasMoreData false / noMore',
        () async {
      await databaseService.saveNotes([
        makeNote(id: 'a', isSynced: true, creator: 'users/1'),
        makeNote(id: 'b', isSynced: true, creator: 'users/1'),
      ]);
      final provider = makeProvider(user: loggedInUser());

      await provider.loadNotesFromLocal(reset: true);

      expect(provider.hasMoreData, isFalse);
      expect(provider.loadMoreState, LoadMoreState.noMore);
      expect(provider.isLoadingMore, isFalse);
    });

    test('loadMore failure keeps failed state for retry (no spinner)',
        () async {
      // Seed more than one page so loadMore is allowed, then break the DB.
      await databaseService.saveNotes(
        List.generate(
          60,
          (i) => makeNote(id: 'n$i', isSynced: true, creator: 'users/1'),
        ),
      );
      final provider = makeProvider(user: loggedInUser());
      await provider.loadInitialNotes();
      expect(provider.hasMoreData, isTrue);

      await db.execute('DROP TABLE notes');
      await expectLater(provider.loadMoreNotes(), throwsA(anything));

      expect(provider.loadMoreState, LoadMoreState.failed);
      expect(provider.isLoadingMore, isFalse);
    });
  });

  group('sync result honesty', () {
    test('refreshFromServerFast throws when API not initialized', () async {
      // Logged in but no server config at all: initialization cannot
      // succeed, so refresh must throw instead of faking success.
      final provider = AppProvider(
        databaseService: databaseService,
        preferencesService: preferencesService,
        user: loggedInUser(),
        appConfig: AppConfig(isLocalMode: false),
      );
      await expectLater(
        provider.refreshFromServerFast(),
        throwsA(anything),
      );
      expect(provider.lastSyncError, isNotNull);
    });

    test('refreshFromServerFast throws when not logged in', () async {
      final provider = makeProvider(api: FakeMemosApi());
      await expectLater(
        provider.refreshFromServerFast(),
        throwsA(anything),
      );
    });

    test('syncWithServer reports per-note upload failures', () async {
      await databaseService.saveNote(makeNote(id: 'local_1'));
      final api = FakeMemosApi(failCreate: true);
      final provider = makeProvider(api: api, user: loggedInUser());

      final result = await provider.syncWithServer();

      expect(result.isSuccess, isFalse);
      expect(result.failedCount, 1);
      expect(result.uploadedCount, 0);
      expect(provider.lastSyncError, isNotNull);
    });

    test('syncLocalDataToServer reports upload failures, not true',
        () async {
      await databaseService.saveNote(makeNote(id: 'local_1'));
      final api = FakeMemosApi(failCreate: true);
      final provider = makeProvider(api: api, user: loggedInUser());

      final result = await provider.syncLocalDataToServer();

      expect(result.isSuccess, isFalse);
      expect(result.failedCount, 1);
    });

    test('delayed sync UI reset does not clear a newer sync', () async {
      final api = FakeMemosApi(
        memosResponse: const {'memos': <dynamic>[], 'isComplete': true},
      );
      final provider = makeProvider(api: api, user: loggedInUser());

      // First sync completes and schedules its delayed UI reset.
      await provider.fetchNotesFromServer();
      // A second sync starts immediately; the first reset must not
      // flip isSyncing off while the second is still the latest.
      final second = provider.fetchNotesFromServer();
      await Future<void>.delayed(const Duration(milliseconds: 600));
      await second;
      // After everything settles the flag is off and the message from
      // the latest sync is what remains visible until its own reset.
      expect(provider.isSyncing, isFalse);
    });
  });

  group('empty-remote deletion guard', () {
    test('remote empty + local synced non-empty keeps local notes',
        () async {
      await databaseService.saveNotes([
        makeNote(id: 'srv1', isSynced: true, creator: 'users/1'),
        makeNote(id: 'srv2', isSynced: true, creator: 'users/1'),
      ]);
      final api = FakeMemosApi(
        memosResponse: const {'memos': <dynamic>[], 'isComplete': true},
      );
      final provider = makeProvider(api: api, user: loggedInUser());

      final result = await provider.fetchNotesFromServer();

      final remaining = await databaseService.getNotes();
      expect(remaining.map((n) => n.id), containsAll(['srv1', 'srv2']));
      expect(result.isSuccess, isFalse);
      expect(provider.lastSyncError, isNotNull);
    });
  });

  group('token lifecycle', () {
    test('AppConfig.copyWith can clear lastToken with explicit null', () {
      final config = AppConfig(lastToken: 'tok');
      final cleared = config.copyWith(lastToken: null, updateLastToken: true);
      expect(cleared.lastToken, isNull);
      // Omitting the argument keeps the old value.
      expect(config.copyWith().lastToken, 'tok');
    });

    test('saveUser with remember=false does not persist token', () async {
      await preferencesService.saveUser(loggedInUser(), remember: false);
      expect(await preferencesService.getSavedToken(), isNull);
      final stored = await preferencesService.getUser();
      expect(stored?.token, isNull);
    });

    test('saveUser with remember=true persists token', () async {
      await preferencesService.saveUser(loggedInUser(), remember: true);
      expect(await preferencesService.getSavedToken(), 'tok');
    });

    test('clearAllSecureData keeps integration credentials', () async {
      storage.values.addAll({
        'auth_token': 'tok',
        'refresh_token': 'ref',
        'server_url': 'http://x',
        'username': 'alice',
        'password': 'pw',
        'ai_api_key': 'ai-key',
        'iflytek_api_key': 'xf-key',
        'iflytek_api_secret': 'xf-secret',
        'webdav_password': 'dav-pw',
        'notion_access_token': 'notion-tok',
      });

      await preferencesService.clearAllSecureData();

      expect(storage.values.containsKey('auth_token'), isFalse);
      expect(storage.values.containsKey('password'), isFalse);
      expect(storage.values['ai_api_key'], 'ai-key');
      expect(storage.values['iflytek_api_secret'], 'xf-secret');
      expect(storage.values['webdav_password'], 'dav-pw');
      expect(storage.values['notion_access_token'], 'notion-tok');
    });

    test('clearLoginInfo also clears username and password', () async {
      storage.values.addAll({
        'auth_token': 'tok',
        'refresh_token': 'ref',
        'server_url': 'http://x',
        'username': 'alice',
        'password': 'pw',
        'ai_api_key': 'ai-key',
      });

      await preferencesService.clearLoginInfo();

      expect(storage.values.containsKey('username'), isFalse);
      expect(storage.values.containsKey('password'), isFalse);
      expect(storage.values['ai_api_key'], 'ai-key');
    });

    test('logout does not resurrect token via saveAppConfig', () async {
      storage.values['ai_api_key'] = 'ai-key';
      final provider = AppProvider(
        databaseService: databaseService,
        preferencesService: preferencesService,
        memosApiService: FakeMemosApi(),
        user: loggedInUser(),
        appConfig: AppConfig(
          memosApiUrl: 'http://192.168.1.100:5230',
          lastToken: 'tok',
          rememberLogin: false,
          aiApiKey: 'ai-key',
        ),
      );
      await preferencesService.saveUser(loggedInUser(), remember: true);
      expect(await preferencesService.getSavedToken(), 'tok');

      final (ok, _) = await provider.logout(force: true);

      expect(ok, isTrue);
      expect(await preferencesService.getSavedToken(), isNull);
      expect(provider.appConfig.lastToken, isNull);
      expect(storage.values['ai_api_key'], 'ai-key');
    });
  });
}
