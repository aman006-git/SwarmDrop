import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:basic_utils/basic_utils.dart';
import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
// pointycastle types come via basic_utils exports, import explicitly for clarity.
import 'package:pointycastle/export.dart' as pc;

/// Holds this device's TLS X.509 certificate + ECDSA private key and builds
/// BoringSSL [SecurityContext]s for encrypted P2P transfers.
class TlsIdentity {
  final String certPem;
  final String keyPem;
  final Uint8List certBytes;
  final Uint8List keyBytes;
  final String fingerprint;

  TlsIdentity._({
    required this.certPem,
    required this.keyPem,
    required this.certBytes,
    required this.keyBytes,
    required this.fingerprint,
  });

  factory TlsIdentity.fromPem({
    required String certPem,
    required String keyPem,
  }) {
    final der = _pemToDer(certPem);
    final fp = _sha256Hex(der);
    return TlsIdentity._(
      certPem: certPem,
      keyPem: keyPem,
      certBytes: Uint8List.fromList(utf8.encode(certPem)),
      keyBytes: Uint8List.fromList(utf8.encode(keyPem)),
      fingerprint: fp,
    );
  }

  /// Generates a fresh ECDSA P-256 self-signed identity inside a background
  /// isolate so UI startup never stutters.
  static Future<TlsIdentity> generate({String commonName = 'SwarmDrop'}) async {
    final pair = await Isolate.run(() => _generatePemSync(commonName));
    return TlsIdentity.fromPem(certPem: pair.certPem, keyPem: pair.keyPem);
  }

  /// Loads a cached cert/key pair from [storageDir] or generates and persists
  /// a new one so the peer's TLS fingerprint remains stable across restarts.
  static Future<TlsIdentity> loadOrCreate(
    Directory storageDir, {
    String commonName = 'SwarmDrop',
  }) async {
    final certFile = File(p.join(storageDir.path, 'swarmdrop_cert.pem'));
    final keyFile = File(p.join(storageDir.path, 'swarmdrop_key.pem'));

    if (await certFile.exists() && await keyFile.exists()) {
      try {
        final certPem = await certFile.readAsString();
        final keyPem = await keyFile.readAsString();
        final identity = TlsIdentity.fromPem(certPem: certPem, keyPem: keyPem);
        // Validate BoringSSL accepts both PEMs before returning cached identity.
        identity.buildServerContext();
        return identity;
      } catch (_) {
        // Corrupt or unreadable cached cert — regenerate cleanly below.
      }
    }

    final created = await generate(commonName: commonName);
    try {
      if (!await storageDir.exists()) {
        await storageDir.create(recursive: true);
      }
      await certFile.writeAsString(created.certPem, flush: true);
      await keyFile.writeAsString(created.keyPem, flush: true);
    } catch (_) {
      // Non-fatal if disk write fails; in-memory identity still secures session.
    }
    return created;
  }

  static ({String certPem, String keyPem}) _generatePemSync(
      String commonName) {
    final pair = CryptoUtils.generateEcKeyPair(curve: 'prime256v1');
    final priv = pair.privateKey as pc.ECPrivateKey;
    final pub = pair.publicKey as pc.ECPublicKey;
    final safeCn =
        commonName.trim().isEmpty ? 'SwarmDrop' : commonName.trim();
    final csr = X509Utils.generateEccCsrPem({'CN': safeCn}, priv, pub);
    final certPem = X509Utils.generateSelfSignedCertificate(priv, csr, 3650);
    final keyPem = CryptoUtils.encodeEcPrivateKeyToPem(priv);
    return (certPem: certPem, keyPem: keyPem);
  }

  SecurityContext buildServerContext() {
    final ctx = SecurityContext(withTrustedRoots: false);
    ctx.useCertificateChainBytes(certBytes);
    ctx.usePrivateKeyBytes(keyBytes);
    return ctx;
  }

  /// Client context with our own identity so peers can also inspect client
  /// certs when desired, without trusting public system CAs for LAN self-signed
  /// peers (trust is enforced via fingerprint pinning in [onBadCertificate]).
  SecurityContext buildClientContext({bool includeClientCert = false}) {
    final ctx = SecurityContext(withTrustedRoots: false);
    if (includeClientCert) {
      ctx.useCertificateChainBytes(certBytes);
      ctx.usePrivateKeyBytes(keyBytes);
    }
    return ctx;
  }

  static String certificateFingerprint(X509Certificate cert) =>
      _sha256Hex(cert.der);

  static String formatShortFingerprint(String hex) {
    final clean = hex.replaceAll(':', '').toUpperCase();
    if (clean.length < 12) return clean;
    final head = clean.substring(0, 12);
    return '${head.substring(0, 4)}:${head.substring(4, 8)}:${head.substring(8, 12)}';
  }

  static Uint8List _pemToDer(String pem) {
    final lines = const LineSplitter()
        .convert(pem)
        .map((l) => l.trim())
        .where((l) =>
            l.isNotEmpty &&
            !l.startsWith('-----BEGIN ') &&
            !l.startsWith('-----END '))
        .join();
    return Uint8List.fromList(base64.decode(lines));
  }

  static String _sha256Hex(List<int> bytes) {
    final digest = sha256.convert(bytes).bytes;
    final sb = StringBuffer();
    for (final b in digest) {
      sb.write(b.toRadixString(16).padLeft(2, '0'));
    }
    return sb.toString();
  }
}
