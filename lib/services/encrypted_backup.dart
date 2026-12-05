import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:pointycastle/export.dart' as pc;

/// 加密备份（v2: PBKDF2-HMAC-SHA256 + AES-256-CBC + Encrypt-then-MAC）
///
/// 从本地备份屏抽出的纯逻辑，便于单测。导入侧对不可信文件做参数上限校验：
/// KDF iterations、salt/IV 长度、ZIP 文件数/体积/压缩比，防恶意文件卡死或撑爆。
class EncryptedBackup {
  static const int kdfIterations = 100000;
  static const int minKdfIterations = 10000;
  static const int maxKdfIterations = 2000000;
  static const int minSaltBytes = 8;
  static const int maxSaltBytes = 64;
  static const int ivBytes = 16;

  /// ZIP 导入上限。
  static const int maxZipFiles = 10000;
  static const int maxZipSingleFileBytes = 100 * 1024 * 1024;
  static const int maxZipTotalBytes = 500 * 1024 * 1024;
  static const int maxZipCompressionRatio = 100;

  /// 导出密码最低要求：至少 8 位。
  static String? validateExportPassword(String password) {
    if (password.length < 8) {
      return '备份密码至少需要 8 位';
    }
    return null;
  }

  /// HTML 导出转义（标签与正文统一走这里）。
  static String escapeHtml(String value) =>
      const HtmlEscape(HtmlEscapeMode.element).convert(value);

  static String encryptBytes(
    Uint8List bytes,
    String password, {
    required String originalFormat,
  }) {
    final salt = _secureRandomBytes(16);
    final iv = _secureRandomBytes(ivBytes);
    final keys = _deriveKeys(
      password: password,
      salt: salt,
      iterations: kdfIterations,
    );
    final cipherText = _aesCbcCrypt(
      input: bytes,
      key: keys.encryptionKey,
      iv: iv,
      encrypt: true,
    );
    final mac = Hmac(sha256, keys.macKey).convert(
      _macPayload(salt, iv, cipherText),
    );

    return jsonEncode({
      'inkrootEncryptedBackup': true,
      'version': '2.0',
      'algorithm': 'AES-256-CBC-HMAC-SHA256',
      'kdf': 'PBKDF2-HMAC-SHA256',
      'iterations': kdfIterations,
      'originalFormat': originalFormat,
      'salt': base64Encode(salt),
      'iv': base64Encode(iv),
      'ciphertext': base64Encode(cipherText),
      'mac': mac.toString(),
      'timestamp': DateTime.now().millisecondsSinceEpoch,
    });
  }

  /// 是否为加密备份信封（v1/v2）。
  static bool isEnvelope(Map<String, dynamic> decoded) =>
      decoded['inkrootEncryptedBackup'] == true;

  /// 解密信封。v1 旧格式是 base64 明文 + HMAC（无加密），
  /// 返回结果带 [DecryptedBackup.legacyPlaintext] 标记，调用方必须警告用户。
  static DecryptedBackup decryptEnvelope(
    Map<String, dynamic> envelope,
    String password,
  ) {
    final version = envelope['version']?.toString() ?? '1.0';
    if (version == '2.0') {
      final salt = _decodeRequiredBase64(envelope, 'salt');
      final iv = _decodeRequiredBase64(envelope, 'iv');
      final cipherText = _decodeRequiredBase64(envelope, 'ciphertext');
      final mac = envelope['mac']?.toString();
      final iterations =
          int.tryParse(envelope['iterations']?.toString() ?? '') ??
              kdfIterations;
      if (mac == null || mac.isEmpty) {
        throw Exception('加密备份格式不完整');
      }
      if (salt.length < minSaltBytes || salt.length > maxSaltBytes) {
        throw Exception('加密备份参数不安全：salt 长度异常');
      }
      if (iv.length != ivBytes) {
        throw Exception('加密备份参数不安全：IV 长度异常');
      }
      _validateIterations(iterations);

      final keys = _deriveKeys(
        password: password,
        salt: salt,
        iterations: iterations,
      );
      final expectedMac = Hmac(sha256, keys.macKey)
          .convert(_macPayload(salt, iv, cipherText))
          .toString();
      if (!_constantTimeStringEquals(expectedMac, mac)) {
        throw Exception('备份密码错误或文件已损坏');
      }

      return DecryptedBackup(
        bytes: _aesCbcCrypt(
          input: cipherText,
          key: keys.encryptionKey,
          iv: iv,
          encrypt: false,
        ),
        originalFormat: envelope['originalFormat']?.toString(),
        legacyPlaintext: false,
      );
    }

    // v1：base64 明文 + HMAC 签名，并非加密。
    final encodedContent = envelope['content']?.toString();
    final signature = envelope['signature']?.toString();
    if (encodedContent == null || signature == null) {
      throw Exception('加密备份格式不完整');
    }
    final rawBytes = base64Decode(encodedContent);
    final expectedDigest = Hmac(sha256, utf8.encode(password)).convert(
      rawBytes,
    );
    if (!_constantTimeStringEquals(expectedDigest.toString(), signature)) {
      throw Exception('备份密码错误或文件已损坏');
    }
    return DecryptedBackup(
      bytes: Uint8List.fromList(rawBytes),
      originalFormat: envelope['originalFormat']?.toString(),
      legacyPlaintext: true,
    );
  }

  /// ZIP 导入上限校验：文件数、单文件、总解压体积、压缩比。
  /// 超限抛错，调用方中止导入。
  static void validateZipArchive(Archive archive, int compressedBytes) {
    final files = archive.files.where((file) => file.isFile).toList();
    if (files.length > maxZipFiles) {
      throw Exception('ZIP 文件数量超限（>$maxZipFiles），已拒绝导入');
    }
    var total = 0;
    for (final file in files) {
      if (file.size > maxZipSingleFileBytes) {
        throw Exception('ZIP 内单个文件体积超限，已拒绝导入');
      }
      total += file.size;
      if (total > maxZipTotalBytes) {
        throw Exception('ZIP 解压总体积超限，已拒绝导入');
      }
    }
    if (compressedBytes > 0 &&
        total > compressedBytes * maxZipCompressionRatio) {
      throw Exception('ZIP 压缩比异常（疑似 zip bomb），已拒绝导入');
    }
  }

  static void _validateIterations(int iterations) {
    if (iterations < minKdfIterations) {
      throw Exception('加密备份参数不安全');
    }
    if (iterations > maxKdfIterations) {
      throw Exception('加密备份参数异常：KDF 迭代次数超限，已拒绝');
    }
  }

  static Uint8List _decodeRequiredBase64(
    Map<String, dynamic> envelope,
    String key,
  ) {
    final value = envelope[key]?.toString();
    if (value == null || value.isEmpty) {
      throw Exception('加密备份格式不完整');
    }
    return Uint8List.fromList(base64Decode(value));
  }

  static Uint8List _secureRandomBytes(int length) {
    final random = Random.secure();
    return Uint8List.fromList(
      List<int>.generate(length, (_) => random.nextInt(256)),
    );
  }

  static _KeyMaterial _deriveKeys({
    required String password,
    required Uint8List salt,
    required int iterations,
  }) {
    _validateIterations(iterations);
    final passwordBytes = utf8.encode(password);
    final output = <int>[];
    var blockIndex = 1;
    while (output.length < 64) {
      final block = Uint8List(salt.length + 4)..setRange(0, salt.length, salt);
      block[salt.length] = (blockIndex >> 24) & 0xff;
      block[salt.length + 1] = (blockIndex >> 16) & 0xff;
      block[salt.length + 2] = (blockIndex >> 8) & 0xff;
      block[salt.length + 3] = blockIndex & 0xff;

      var u = Hmac(sha256, passwordBytes).convert(block).bytes;
      final t = List<int>.from(u);
      for (var i = 1; i < iterations; i++) {
        u = Hmac(sha256, passwordBytes).convert(u).bytes;
        for (var j = 0; j < t.length; j++) {
          t[j] ^= u[j];
        }
      }
      output.addAll(t);
      blockIndex++;
    }

    return _KeyMaterial(
      encryptionKey: Uint8List.fromList(output.sublist(0, 32)),
      macKey: Uint8List.fromList(output.sublist(32, 64)),
    );
  }

  static Uint8List _macPayload(
    Uint8List salt,
    Uint8List iv,
    Uint8List cipherText,
  ) {
    final header = utf8.encode('InkRootEncryptedBackupV2');
    return Uint8List.fromList([...header, ...salt, ...iv, ...cipherText]);
  }

  static Uint8List _aesCbcCrypt({
    required Uint8List input,
    required Uint8List key,
    required Uint8List iv,
    required bool encrypt,
  }) {
    final cipher = pc.PaddedBlockCipherImpl(
      pc.PKCS7Padding(),
      pc.CBCBlockCipher(pc.AESEngine()),
    );
    cipher.init(
      encrypt,
      pc.PaddedBlockCipherParameters(
        pc.ParametersWithIV(pc.KeyParameter(key), iv),
        null,
      ),
    );
    return cipher.process(input);
  }

  static bool _constantTimeStringEquals(String a, String b) {
    if (a.length != b.length) {
      return false;
    }
    var diff = 0;
    for (var i = 0; i < a.length; i++) {
      diff |= a.codeUnitAt(i) ^ b.codeUnitAt(i);
    }
    return diff == 0;
  }
}

class DecryptedBackup {
  const DecryptedBackup({
    required this.bytes,
    required this.originalFormat,
    required this.legacyPlaintext,
  });

  final Uint8List bytes;
  final String? originalFormat;

  /// true 表示 v1 旧格式（base64 明文，并非加密），导入前必须警告用户。
  final bool legacyPlaintext;
}

class _KeyMaterial {
  const _KeyMaterial({required this.encryptionKey, required this.macKey});

  final Uint8List encryptionKey;
  final Uint8List macKey;
}
