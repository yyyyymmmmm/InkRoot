import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:inkroot/services/encrypted_backup.dart';

void main() {
  group('EncryptedBackup v2', () {
    test('加密往返一致', () {
      final plain = Uint8List.fromList(utf8.encode('{"notes":[]}'));
      final envelopeJson = EncryptedBackup.encryptBytes(
        plain,
        'correct horse battery',
        originalFormat: 'JSON',
      );
      final envelope = jsonDecode(envelopeJson) as Map<String, dynamic>;

      final decrypted =
          EncryptedBackup.decryptEnvelope(envelope, 'correct horse battery');

      expect(decrypted.bytes, plain);
      expect(decrypted.originalFormat, 'JSON');
      expect(decrypted.legacyPlaintext, isFalse);
    });

    test('错密码被 MAC 拦下', () {
      final envelopeJson = EncryptedBackup.encryptBytes(
        Uint8List.fromList(utf8.encode('secret notes')),
        'right-password',
        originalFormat: 'JSON',
      );
      final envelope = jsonDecode(envelopeJson) as Map<String, dynamic>;

      expect(
        () => EncryptedBackup.decryptEnvelope(envelope, 'wrong-password'),
        throwsA(isA<Object>()),
      );
    });

    test('密文被篡改被 MAC 拦下', () {
      final envelopeJson = EncryptedBackup.encryptBytes(
        Uint8List.fromList(utf8.encode('secret notes')),
        'right-password',
        originalFormat: 'JSON',
      );
      final envelope = jsonDecode(envelopeJson) as Map<String, dynamic>;
      final cipher = base64Decode(envelope['ciphertext'] as String);
      cipher[0] ^= 0xff;
      envelope['ciphertext'] = base64Encode(cipher);

      expect(
        () => EncryptedBackup.decryptEnvelope(envelope, 'right-password'),
        throwsA(isA<Object>()),
      );
    });

    test('极大 KDF iterations 被拒绝（防卡死）', () {
      final envelopeJson = EncryptedBackup.encryptBytes(
        Uint8List.fromList(utf8.encode('x')),
        'right-password',
        originalFormat: 'JSON',
      );
      final envelope = jsonDecode(envelopeJson) as Map<String, dynamic>;
      envelope['iterations'] = 999999999;

      expect(
        () => EncryptedBackup.decryptEnvelope(envelope, 'right-password'),
        throwsA(
          predicate<Object>((e) => e.toString().contains('超限')),
        ),
      );
    });

    test('salt/IV 长度异常被拒绝', () {
      final envelopeJson = EncryptedBackup.encryptBytes(
        Uint8List.fromList(utf8.encode('x')),
        'right-password',
        originalFormat: 'JSON',
      );
      final envelope = jsonDecode(envelopeJson) as Map<String, dynamic>;
      envelope['iv'] = base64Encode([1, 2, 3]);

      expect(
        () => EncryptedBackup.decryptEnvelope(envelope, 'right-password'),
        throwsA(isA<Object>()),
      );
    });
  });

  group('EncryptedBackup v1 旧格式', () {
    test('v1 明文格式被标记 legacyPlaintext', () {
      final raw = utf8.encode('plain notes');
      final signature =
          Hmac(sha256, utf8.encode('pw')).convert(raw).toString();
      final envelope = <String, dynamic>{
        'inkrootEncryptedBackup': true,
        'version': '1.0',
        'content': base64Encode(raw),
        'signature': signature,
        'originalFormat': 'JSON',
      };

      final decrypted = EncryptedBackup.decryptEnvelope(envelope, 'pw');

      expect(decrypted.bytes, raw);
      expect(decrypted.legacyPlaintext, isTrue);
    });
  });

  group('ZIP 导入上限', () {
    Archive archiveWith(List<int> sizes) {
      final archive = Archive();
      for (var i = 0; i < sizes.length; i++) {
        archive.addFile(
          ArchiveFile('f$i.txt', sizes[i], List<int>.filled(sizes[i], 65)),
        );
      }
      return archive;
    }

    test('正常 zip 放行', () {
      EncryptedBackup.validateZipArchive(archiveWith([10, 20]), 100);
    });

    test('压缩比异常（zip bomb）被拒绝', () {
      // 解压 1MB、压缩包声称只有 100 字节
      expect(
        () => EncryptedBackup.validateZipArchive(
          archiveWith([1024 * 1024]),
          100,
        ),
        throwsA(isA<Object>()),
      );
    });

    test('文件数超限被拒绝', () {
      final archive = Archive();
      for (var i = 0; i <= EncryptedBackup.maxZipFiles; i++) {
        archive.addFile(ArchiveFile('f$i.txt', 1, [65]));
      }
      expect(
        () => EncryptedBackup.validateZipArchive(archive, 1 << 30),
        throwsA(isA<Object>()),
      );
    });
  });

  group('导出密码与 HTML 转义', () {
    test('密码至少 8 位', () {
      expect(EncryptedBackup.validateExportPassword('short'), isNotNull);
      expect(EncryptedBackup.validateExportPassword('long-enough'), isNull);
    });

    test('HTML 标签与脚本被转义', () {
      final escaped =
          EncryptedBackup.escapeHtml('<script>alert("x")</script> & #tag');
      expect(escaped, isNot(contains('<script>')));
      expect(escaped, contains('&lt;script&gt;'));
      expect(escaped, contains('&amp;'));
    });
  });
}
