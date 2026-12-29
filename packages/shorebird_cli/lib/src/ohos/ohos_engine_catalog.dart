import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:mason_logger/mason_logger.dart';
import 'package:shorebird_cli/src/auth/auth.dart';
import 'package:shorebird_cli/src/http_client/http_client.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/ohos/ohos_flutter_pin.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';
import 'package:shorebird_cli/src/third_party/flutter_tools/lib/flutter_tools.dart';
import 'package:shorebird_code_push_client/shorebird_code_push_client.dart';

/// Default Appwrite execution endpoint for OHOS engine latest.
const kDefaultOhosEngineEndpoint =
    'https://appwrite.flutterpatch.cn/v1/functions/meta_ota_ohos_engine/executions';

/// Default Appwrite project id (same as license / download_release).
const kDefaultOhosEngineProjectId = '6a97bce0001ab547c5f8';

/// Env overrides for the Appwrite function URL / project.
const kOhosEngineEndpointEnv = 'FLUTTERPATCH_OHOS_ENGINE_ENDPOINT';
const kOhosEngineProjectEnv = 'FLUTTERPATCH_OHOS_ENGINE_PROJECT_ID';

/// Resolves the latest entitled OHOS engine pin via control_api → Appwrite.
///
/// Flow:
/// 1. Bearer token → `GET /admin/v1/license` → `tenant_id`
/// 2. `tenant_id` → Appwrite `meta_ota_ohos_engine` → signed download URL
class OhosEngineCatalog {
  /// Creates a catalog using the ambient [httpClient] / [auth] / [logger].
  OhosEngineCatalog({
    http.Client? client,
    Uri? baseUrlOverride,
  })  : _client = client ?? httpClient,
        _baseUrlOverride = baseUrlOverride;

  final http.Client _client;
  final Uri? _baseUrlOverride;

  Uri get _endpoint {
    final fromEnv = Platform.environment[kOhosEngineEndpointEnv]?.trim();
    final raw = (fromEnv != null && fromEnv.isNotEmpty)
        ? fromEnv
        : kDefaultOhosEngineEndpoint;
    return Uri.parse(raw);
  }

  String get _projectId {
    final fromEnv = Platform.environment[kOhosEngineProjectEnv]?.trim();
    if (fromEnv != null && fromEnv.isNotEmpty) return fromEnv;
    final legacy = Platform.environment['FLUTTERPATCH_LICENSE_PROJECT_ID']
            ?.trim() ??
        Platform.environment['LICENSE_APPWRITE_PROJECT_ID']?.trim();
    if (legacy != null && legacy.isNotEmpty) return legacy;
    return kDefaultOhosEngineProjectId;
  }

  /// Fetch latest engine metadata for [flutterVersion] (or [engineRev]).
  ///
  /// Throws [ProcessExit] on auth / entitlement failures so CLI stops cleanly.
  Future<OhosFlutterPin> fetchLatestPin({
    required String flutterVersion,
    String? engineRev,
    OhosFlutterPin? basePin,
  }) async {
    if (!auth.isAuthenticated) {
      throw Exception(
        'not authenticated; set $shorebirdTokenEnvVar or flutterpatch login',
      );
    }

    final hostedUri = _baseUrlOverride ?? shorebirdEnv.hostedUri;
    if (hostedUri == null) {
      throw Exception(
        'missing control_api base_url (shorebird.yaml or --base-url)',
      );
    }

    final progress = logger.progress('Resolving OHOS engine via Appwrite');
    try {
      final codePush = CodePushClient(
        httpClient: auth.client,
        hostedUri: hostedUri,
      );
      final tenantId = await codePush.getLicenseTenantId();
      if (tenantId == null || tenantId.isEmpty) {
        progress.fail('No license tenant_id');
        throw Exception(
          'control_api did not return tenant_id '
          '(set META_OTA_LICENSE_TENANT_ID on the control plane)',
        );
      }

      final payload = <String, dynamic>{
        'action': 'latest',
        'tenant_id': tenantId,
        'flutter_version': flutterVersion,
        if (engineRev != null && engineRev.trim().isNotEmpty)
          'engine_rev': engineRev.trim(),
      };

      final execBody = jsonEncode({
        'body': jsonEncode(payload),
        'async': false,
        'method': 'POST',
      });

      final response = await _client.post(
        _endpoint,
        headers: {
          'content-type': 'application/json',
          'x-appwrite-project': _projectId,
        },
        body: execBody,
      );

      final inner = _unwrapExecution(response);
      final ok = inner['ok'] == true;
      if (!ok) {
        progress.fail('OHOS engine resolve failed');
        final reason = '${inner['reason'] ?? 'rejected'}';
        final message = '${inner['message'] ?? ''}'.trim();
        if (reason == 'feature_required' ||
            reason == 'not_found' ||
            reason == 'expired') {
          logger.err(
            message.isNotEmpty
                ? message
                : '请先开通企业授权，或升级到企业档及以上后再下载鸿蒙热更引擎',
          );
          throw ProcessExit(ExitCode.software.code);
        }
        if (reason == 'no_artifact') {
          logger.err(
            message.isNotEmpty
                ? message
                : '未找到可用的鸿蒙热更引擎制品（flutter_version=$flutterVersion）',
          );
          throw ProcessExit(ExitCode.software.code);
        }
        logger.err('Appwrite ohos engine error: $reason ${message}');
        throw ProcessExit(ExitCode.software.code);
      }

      final pin = _pinFromResponse(inner, basePin: basePin);
      progress.complete(
        'OHOS engine ${pin.engineRev} '
        '(via Appwrite, tenant=${_maskTenant(tenantId)})',
      );
      return pin;
    } on ProcessExit {
      rethrow;
    } on CodePushException catch (e) {
      progress.fail('License lookup failed');
      // Soft: allow thin-repo / CDN fallback when control_api is unreachable.
      throw Exception('license tenant_id lookup failed: ${e.message}');
    } on Exception catch (e) {
      progress.fail('OHOS engine resolve failed');
      // Soft: network / parse → caller may fall back to thin-repo pin.
      throw Exception('Appwrite ohos engine request failed: $e');
    }
  }

  Map<String, dynamic> _unwrapExecution(http.Response response) {
    if (response.body.isEmpty) {
      throw Exception('empty Appwrite response (${response.statusCode})');
    }
    final decoded = jsonDecode(response.body);
    if (decoded is! Map) {
      throw Exception('Appwrite response is not a JSON object');
    }
    final outer = Map<String, dynamic>.from(decoded);
    final status = outer['responseStatusCode'] ?? outer['statusCode'] ?? response.statusCode;
    final raw = outer['responseBody'] ?? outer['response'] ?? outer;
    Map<String, dynamic> inner;
    if (raw is String) {
      if (raw.trim().isEmpty) {
        throw Exception('empty Appwrite responseBody');
      }
      final parsed = jsonDecode(raw);
      if (parsed is! Map) {
        throw Exception('Appwrite responseBody is not a JSON object');
      }
      inner = Map<String, dynamic>.from(parsed);
    } else if (raw is Map) {
      inner = Map<String, dynamic>.from(raw);
    } else {
      throw Exception('unexpected Appwrite response shape');
    }
    final statusInt = status is int
        ? status
        : int.tryParse('$status') ?? response.statusCode;
    if (statusInt < 200 || statusInt >= 300) {
      if (inner['ok'] != true) {
        return {
          ...inner,
          'ok': false,
          'reason': inner['reason'] ?? 'http_$statusInt',
        };
      }
    }
    return inner;
  }

  OhosFlutterPin _pinFromResponse(
    Map<String, dynamic> json, {
    OhosFlutterPin? basePin,
  }) {
    final engineRev = '${json['engine_rev'] ?? json['engineRev'] ?? ''}'.trim();
    if (engineRev.isEmpty) {
      throw Exception('Appwrite response missing engine_rev');
    }
    final artifactPath =
        '${json['artifact_path'] ?? json['artifactPath'] ?? ''}'.trim();
    final zipSha =
        '${json['zip_sha256'] ?? json['zipSha256'] ?? ''}'.trim().toLowerCase();
    final flutterVersionRaw =
        '${json['flutter_version'] ?? json['flutterVersion'] ?? ''}'.trim();
    final communityTagRaw =
        '${json['community_tag'] ?? json['communityTag'] ?? ''}'.trim();

    // Appwrite historically returned `3.41.9 ohos-…` after form-urlencoded
    // `+`→space corruption. Prefer base pin labels when the remote tag has a
    // space, else restore the known `N.N.N ohos-` shape.
    var flutterVersion = flutterVersionRaw.isNotEmpty
        ? restoreOhosPlusBuildMetadata(flutterVersionRaw)
        : (basePin?.flutterVersion ?? '');
    var communityTag = communityTagRaw.isNotEmpty
        ? restoreOhosPlusBuildMetadata(communityTagRaw)
        : (basePin?.communityTag ??
            (flutterVersion.endsWith('-hotfix')
                ? flutterVersion.substring(
                    0,
                    flutterVersion.length - '-hotfix'.length,
                  )
                : flutterVersion));

    if (basePin != null) {
      if (_looksFormDecodedOhosLabel(flutterVersionRaw) &&
          basePin.flutterVersion.isNotEmpty) {
        flutterVersion = basePin.flutterVersion;
      }
      if (_looksFormDecodedOhosLabel(communityTagRaw) &&
          basePin.communityTag.isNotEmpty) {
        communityTag = basePin.communityTag;
      }
    }

    final pinId = '${json['pin_id'] ?? json['pinId'] ?? ''}'.trim().isNotEmpty
        ? '${json['pin_id'] ?? json['pinId']}'.trim()
        : (basePin?.pinId ?? _pinIdOf(flutterVersion));
    final downloadUrl =
        '${json['download_url'] ?? json['downloadUrl'] ?? ''}'.trim();
    final zipSizeRaw = json['zip_size'] ?? json['zipSize'];
    final zipSize = zipSizeRaw is int
        ? zipSizeRaw
        : int.tryParse('${zipSizeRaw ?? ''}');

    if (flutterVersion.isEmpty || communityTag.isEmpty) {
      throw Exception(
        'Appwrite response missing flutter_version/community_tag '
        'and no base pin to fill them',
      );
    }

    return OhosFlutterPin(
      pinId: pinId.isEmpty ? 'ohos' : pinId,
      flutterVersion: flutterVersion,
      communityTag: communityTag,
      engineRev: engineRev,
      artifactPath: artifactPath.isNotEmpty
          ? artifactPath
          : 'ohos-engine/$engineRev/ohos-arm64-release.zip',
      zipSha256: zipSha,
      zipSize: zipSize,
      deliveryId: basePin?.deliveryId,
      note: 'via Appwrite meta_ota_ohos_engine',
      libflutterSha256: basePin?.libflutterSha256,
      downloadUrl: downloadUrl.isEmpty ? null : downloadUrl,
    );
  }

  /// `3.41.9 ohos-1.0.4` → `3.41.9+ohos-1.0.4` (form-urlencoded `+` → space).
  static String restoreOhosPlusBuildMetadata(String raw) {
    final t = raw.trim();
    if (t.isEmpty || t.contains('+')) return t;
    return t.replaceFirstMapped(
      RegExp(r'^(\d+\.\d+\.\d+)\s+(ohos-.*)'),
      (m) => '${m[1]}+${m[2]}',
    );
  }

  static bool _looksFormDecodedOhosLabel(String raw) {
    final t = raw.trim();
    return RegExp(r'^\d+\.\d+\.\d+\s+ohos-').hasMatch(t);
  }

  static String _pinIdOf(String label) {
    final beforePlus = label.split('+').first.trim();
    final m = RegExp(r'^(\d+\.\d+\.\d+)').firstMatch(beforePlus);
    return m?.group(1) ?? beforePlus;
  }

  static String _maskTenant(String tenantId) {
    if (tenantId.length <= 8) return '***';
    return '${tenantId.substring(0, 4)}…${tenantId.substring(tenantId.length - 4)}';
  }
}
