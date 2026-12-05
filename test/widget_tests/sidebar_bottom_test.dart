// ignore_for_file: deprecated_member_use
// Sidebar bottom-cut regression: the pinned 设置 item must be fully
// visible and tappable without scrolling, on small and large screens,
// in light and dark themes.
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:inkroot/l10n/app_localizations_simple.dart';
import 'package:inkroot/providers/app_provider.dart';
import 'package:inkroot/widgets/sidebar.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

Widget _app(AppProvider provider, Brightness brightness) {
  final router = GoRouter(
    routes: [
      GoRoute(
        path: '/',
        builder: (context, state) => Scaffold(
          drawer: const Sidebar(),
          body: Builder(
            builder: (context) => Center(
              child: ElevatedButton(
                onPressed: () => Scaffold.of(context).openDrawer(),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      ),
      for (final path in [
        '/settings',
        '/help',
        '/notifications',
        '/login',
        '/random-review',
        '/tags',
        '/knowledge-graph',
      ])
        GoRoute(
          path: path,
          builder: (context, state) =>
              Scaffold(body: Center(child: Text('page:$path'))),
        ),
    ],
  );
  return ChangeNotifierProvider<AppProvider>.value(
    value: provider,
    child: MaterialApp.router(
      routerConfig: router,
      theme: ThemeData(brightness: brightness),
      localizationsDelegates: const [
        AppLocalizationsSimple.delegate,
        GlobalMaterialLocalizations.delegate,
        GlobalWidgetsLocalizations.delegate,
        GlobalCupertinoLocalizations.delegate,
      ],
      supportedLocales: const [Locale('zh', 'CN')],
      locale: const Locale('zh', 'CN'),
    ),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final (name, size) in [
    ('small 375x667', const Size(375, 667)),
    ('large 430x932', const Size(430, 932)),
  ]) {
    for (final brightness in [Brightness.light, Brightness.dark]) {
      testWidgets('设置 pinned fully visible: $name $brightness',
          (tester) async {
        SharedPreferences.setMockInitialValues({});
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);

        await tester.pumpWidget(_app(AppProvider(), brightness));
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.text('open'));
        // Drawer slide-in + menu cascade animation: advance in frames,
        // a single long pump does not run the drawer animation.
        for (var i = 0; i < 20; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }

        final settings = find.text('设置');
        expect(settings, findsOneWidget);
        final rect = tester.getRect(settings);
        expect(rect.top, greaterThanOrEqualTo(0));
        expect(rect.bottom, lessThanOrEqualTo(size.height));
        expect(rect.left, greaterThanOrEqualTo(0));
        expect(rect.right, lessThanOrEqualTo(size.width));
        // Not flush against the bottom edge.
        expect(size.height - rect.bottom, greaterThanOrEqualTo(8));
        // Hit-testable without scrolling.
        expect(settings.hitTestable(), findsOneWidget);

        await tester.tap(settings);
        for (var i = 0; i < 20; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(find.text('page:/settings'), findsOneWidget);
      });
    }
  }
}
