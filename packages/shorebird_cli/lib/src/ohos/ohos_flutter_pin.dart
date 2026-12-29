import 'dart:convert';

/// A published HarmonyOS hotfix-engine pin (thin-repo `versions/*.json`).
class OhosFlutterPin {
  /// Creates a pin from decoded JSON fields.
  const OhosFlutterPin({
    required this.pinId,
    required this.flutterVersion,
    required this.communityTag,
    required this.engineRev,
    required this.artifactPath,
    required this.zipSha256,
    this.zipSize,
    this.deliveryId,
    this.note,
    this.libflutterSha256,
    this.downloadUrl,
  });

  /// Parses a pin JSON object. [pinId] is the versions/ file stem (e.g. `3.41.9`).
  factory OhosFlutterPin.fromJson(
    Map<String, dynamic> json, {
    required String pinId,
  }) {
    String req(String key) {
      final value = (json[key] as String?)?.trim();
      if (value == null || value.isEmpty) {
        throw FormatException('ohos pin missing $key');
      }
      return value;
    }

    String? libflutterSha() {
      final direct = (json['libflutterSha256'] as String?)?.trim();
      if (direct != null && direct.isNotEmpty) return direct;
      final files = json['files'];
      if (files is Map && files['libflutter.so'] is Map) {
        return ((files['libflutter.so'] as Map)['sha256'] as String?)?.trim();
      }
      return null;
    }

    return OhosFlutterPin(
      pinId: pinId,
      flutterVersion: req('flutterVersion'),
      communityTag: req('communityTag'),
      engineRev: req('engineRev'),
      artifactPath: req('artifactPath'),
      zipSha256: ((json['zipSha256'] as String?) ?? '').trim(),
      zipSize: json['zipSize'] is int ? json['zipSize'] as int : null,
      deliveryId: (json['deliveryId'] as String?)?.trim(),
      note: (json['note'] as String?)?.trim(),
      libflutterSha256: libflutterSha(),
      downloadUrl: (json['downloadUrl'] as String?)?.trim() ??
          (json['download_url'] as String?)?.trim(),
    );
  }

  /// Convenience from a JSON string.
  factory OhosFlutterPin.fromJsonString(
    String source, {
    required String pinId,
  }) {
    final decoded = jsonDecode(source);
    if (decoded is! Map<String, dynamic>) {
      throw const FormatException('ohos pin JSON must be an object');
    }
    return OhosFlutterPin.fromJson(decoded, pinId: pinId);
  }

  /// Thin-repo pin id / filename stem (`3.41.9`).
  final String pinId;

  /// FlutterPatch hotfix label (e.g. `3.41.9+ohos-1.0.4-hotfix`).
  final String flutterVersion;

  /// CPF community SDK tag/branch (e.g. `3.41.9+ohos-1.0.4`).
  final String communityTag;

  /// Hotfix engine revision (stored in
  /// `bin/cache/artifacts/engine/ohos-arm64-release/.engine_rev`).
  ///
  /// Must not be written to CPF `bin/internal/engine.ohos.version` — that file
  /// drives host Dart SDK downloads from Huawei OBS.
  final String engineRev;

  /// Path under the engine CDN (no leading slash).
  final String artifactPath;

  /// Expected sha256 of the zip (empty = skip verify).
  final String zipSha256;

  /// Optional declared zip size.
  final int? zipSize;

  /// Optional delivery / build id.
  final String? deliveryId;

  /// Optional operator note.
  final String? note;

  /// Optional sha256 of stripped `libflutter.so` (from CDN manifest).
  final String? libflutterSha256;

  /// Optional short-lived signed download URL (Appwrite). When set,
  /// Install prefers this over the public CDN path when present.
  final String? downloadUrl;

  /// Display label preferred for CLI output.
  String get displayVersion => communityTag;

  /// Whether [query] matches this pin (id, community tag, or flutterVersion).
  bool matches(String query) {
    final q = query.trim();
    if (q.isEmpty) return false;
    return q == pinId ||
        q == communityTag ||
        q == flutterVersion ||
        q == engineRev;
  }

  /// JSON map suitable for caching beside the installed engine.
  Map<String, dynamic> toJson() => {
        'schema': 'flutterpatch-ohos-sdk-meta/v1',
        'flutterVersion': flutterVersion,
        'communityTag': communityTag,
        'engineRev': engineRev,
        'artifactPath': artifactPath,
        'zipSha256': zipSha256,
        if (zipSize != null) 'zipSize': zipSize,
        if (deliveryId != null) 'deliveryId': deliveryId,
        if (note != null) 'note': note,
        if (libflutterSha256 != null) 'libflutterSha256': libflutterSha256,
        if (downloadUrl != null) 'downloadUrl': downloadUrl,
      };
}
