import 'package:mason_logger/mason_logger.dart';
import 'package:shorebird_cli/src/auth/auth.dart';
import 'package:shorebird_cli/src/code_push_client_wrapper.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';
import 'package:shorebird_cli/src/third_party/flutter_tools/lib/flutter_tools.dart';
import 'package:shorebird_code_push_client/shorebird_code_push_client.dart';

const _upgradeHint =
    '请升级到企业授权（或以上）后再使用鸿蒙热更（下载引擎 / 打包 / 发布补丁）。';

/// Ensures the current Bearer token's license includes enterprise+
/// `ohos_hotfix` before downloading the OHOS engine or publishing releases.
///
/// [baseUrlOverride] is used when there is no `shorebird.yaml` (e.g.
/// `flutter install --ohos --base-url=…`).
Future<void> ensureOhosHotfixEntitled({Uri? baseUrlOverride}) async {
  if (!auth.isAuthenticated) {
    logger.err(
      '鸿蒙热更需要登录。请先设置 $shorebirdTokenEnvVar， '
      '或运行 `flutterpatch login --base-url=<control_api>`。',
    );
    throw ProcessExit(ExitCode.noUser.code);
  }

  final hostedUri = baseUrlOverride ?? shorebirdEnv.hostedUri;
  if (hostedUri == null) {
    logger.err(
      '缺少 control_api 地址。请在 shorebird.yaml 设置 base_url， '
      '或传入 --base-url=https://your-control-api。',
    );
    throw ProcessExit(ExitCode.usage.code);
  }

  final progress = logger.progress('Checking HarmonyOS hotfix entitlement');
  try {
    final client = CodePushClient(
      httpClient: auth.client,
      hostedUri: hostedUri,
    );
    await client.ensureOhosHotfixEntitled();
    progress.complete('HarmonyOS hotfix entitled');
  } on CodePushForbiddenException catch (e) {
    progress.fail('HarmonyOS hotfix not entitled');
    logger.err('${e.message}\n$_upgradeHint');
    throw ProcessExit(ExitCode.software.code);
  } on CodePushException catch (e) {
    progress.fail('Entitlement check failed');
    logger.err('无法校验鸿蒙热更授权: ${e.message}');
    throw ProcessExit(ExitCode.software.code);
  } on Exception catch (e) {
    progress.fail('Entitlement check failed');
    logger.err('无法校验鸿蒙热更授权: $e');
    throw ProcessExit(ExitCode.software.code);
  }
}

/// Same as [ensureOhosHotfixEntitled] using project [codePushClientWrapper].
Future<void> ensureOhosHotfixEntitledForProject() async {
  if (!auth.isAuthenticated) {
    logger.err(
      '鸿蒙热更需要登录。请先设置 $shorebirdTokenEnvVar， '
      '或运行 `flutterpatch login`。',
    );
    throw ProcessExit(ExitCode.noUser.code);
  }

  final progress = logger.progress('Checking HarmonyOS hotfix entitlement');
  try {
    await codePushClientWrapper.codePushClient.ensureOhosHotfixEntitled();
    progress.complete('HarmonyOS hotfix entitled');
  } on CodePushForbiddenException catch (e) {
    progress.fail('HarmonyOS hotfix not entitled');
    logger.err('${e.message}\n$_upgradeHint');
    throw ProcessExit(ExitCode.software.code);
  } on CodePushException catch (e) {
    progress.fail('Entitlement check failed');
    logger.err('无法校验鸿蒙热更授权: ${e.message}');
    throw ProcessExit(ExitCode.software.code);
  } on Exception catch (e) {
    progress.fail('Entitlement check failed');
    logger.err('无法校验鸿蒙热更授权: $e');
    throw ProcessExit(ExitCode.software.code);
  }
}
