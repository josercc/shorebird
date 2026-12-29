import 'dart:io';
import 'package:scoped_deps/scoped_deps.dart';
import 'package:shorebird_cli/src/logging/logging.dart';
import 'package:shorebird_cli/src/ohos/ohos_flutter.dart';
import 'package:shorebird_cli/src/shorebird_env.dart';
void main() {
  runScoped(() {
    OhosFlutter().patchAutofillForHostSdk(
      flutterRoot: Directory('/Users/king/.flutterpatch/bin/cache/flutter_ohos/3.41.9+ohos-1.0.4'),
      projectOhosDir: Directory('/Users/king/Downloads/ohos_hotfix_counter/ohos'),
    );
  }, values: {
    loggerRef.overrideWith(ShorebirdLogger.new),
    shorebirdEnvRef.overrideWith(ShorebirdEnv.new),
  });
}
