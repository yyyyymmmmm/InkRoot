import 'package:flutter_test/flutter_test.dart';
import 'package:inkroot/utils/path_safety.dart';

void main() {
  group('resolveWithinDirectory', () {
    const base = '/data/app/documents';

    test('应用目录内相对路径放行', () {
      expect(
        resolveWithinDirectory(base, 'images/a.png'),
        '/data/app/documents/images/a.png',
      );
    });

    test('images/../../ 穿越拒绝', () {
      expect(resolveWithinDirectory(base, 'images/../../secret.txt'), isNull);
      expect(resolveWithinDirectory(base, '../secret.txt'), isNull);
    });

    test('file:// 指向目录外拒绝', () {
      expect(resolveWithinDirectory(base, 'file:///etc/passwd'), isNull);
    });

    test('绝对路径指向目录外拒绝、目录内放行', () {
      expect(resolveWithinDirectory(base, '/etc/passwd'), isNull);
      expect(
        resolveWithinDirectory(base, '/data/app/documents/images/a.png'),
        '/data/app/documents/images/a.png',
      );
      expect(
        resolveWithinDirectory(base, 'file:///data/app/documents/images/a.png'),
        '/data/app/documents/images/a.png',
      );
    });

    test('同前缀兄弟目录不算目录内', () {
      expect(
        resolveWithinDirectory(base, '/data/app/documents-evil/a.png'),
        isNull,
      );
    });

    test('空路径与 URL 拒绝', () {
      expect(resolveWithinDirectory(base, ''), isNull);
      expect(
        resolveWithinDirectory(base, 'https://example.com/a.png'),
        isNull,
      );
    });
  });

  group('isSafeLaunchUrl', () {
    test('http/https/mailto 放行', () {
      expect(isSafeLaunchUrl('https://example.com'), isTrue);
      expect(isSafeLaunchUrl('http://192.168.1.1:5230'), isTrue);
      expect(isSafeLaunchUrl('mailto:a@example.com'), isTrue);
    });

    test('危险 scheme 拒绝', () {
      expect(isSafeLaunchUrl('javascript:alert(1)'), isFalse);
      expect(isSafeLaunchUrl('file:///etc/passwd'), isFalse);
      expect(isSafeLaunchUrl('intent://scan'), isFalse);
      expect(isSafeLaunchUrl('data:text/html,hi'), isFalse);
      expect(isSafeLaunchUrl(''), isFalse);
    });
  });

  group('usesSecureTransportForUrl', () {
    test('https 与本机/私网 http 放行，公网 http 拒绝', () {
      expect(usesSecureTransportForUrl('https://api.example.com'), isTrue);
      expect(usesSecureTransportForUrl('http://localhost:11434'), isTrue);
      expect(usesSecureTransportForUrl('http://192.168.1.20:8080'), isTrue);
      expect(usesSecureTransportForUrl('http://10.0.0.5'), isTrue);
      expect(usesSecureTransportForUrl('http://172.16.0.9'), isTrue);
      expect(usesSecureTransportForUrl('http://api.example.com'), isFalse);
      expect(usesSecureTransportForUrl('ftp://example.com'), isFalse);
      expect(usesSecureTransportForUrl('not a url'), isFalse);
    });
  });

  group('isTrustedUpdateUrl', () {
    test('https 自有域名与本仓 GitHub 发布页放行', () {
      expect(isTrustedUpdateUrl('https://downloads.didichou.site/app.apk'), isTrue);
      expect(isTrustedUpdateUrl('https://didichou.site/app.apk'), isTrue);
      expect(
        isTrustedUpdateUrl(
          'https://github.com/yyyyymmmmm/InkRoot/releases/download/v1/app.apk',
        ),
        isTrue,
      );
    });

    test('http、仿冒域名、他人仓库拒绝', () {
      expect(isTrustedUpdateUrl('http://downloads.didichou.site/app.apk'), isFalse);
      expect(
        isTrustedUpdateUrl('https://didichou.site.evil.com/app.apk'),
        isFalse,
      );
      expect(
        isTrustedUpdateUrl('https://github.com/evil/InkRoot/app.apk'),
        isFalse,
      );
      expect(isTrustedUpdateUrl('https://example.com/app.apk'), isFalse);
    });
  });

  group('isPrivateOrLocalHost', () {
    test('私网与本机识别', () {
      expect(isPrivateOrLocalHost('127.0.0.1'), isTrue);
      expect(isPrivateOrLocalHost('::1'), isTrue);
      expect(isPrivateOrLocalHost('192.168.0.1'), isTrue);
      expect(isPrivateOrLocalHost('8.8.8.8'), isFalse);
      expect(isPrivateOrLocalHost('example.com'), isFalse);
    });
  });
}
