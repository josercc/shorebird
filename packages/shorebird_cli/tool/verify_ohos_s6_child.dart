/// Child probe: resolve must fail without ohos/ + bundleName (project-rooted).
import 'dart:io';

import 'package:shorebird_cli/src/ohos/ohos_build.dart';

void main(List<String> args) {
  final project = Directory(args.single);
  try {
    OhosBuildConfig.resolve(projectRoot: project);
    stderr.writeln('FAIL_MISSING: resolve unexpectedly succeeded');
    exit(1);
  } on StateError catch (e) {
    final msg = e.toString();
    if (msg.contains('ohos/') ||
        msg.contains('bundleName') ||
        msg.contains('pubspec.yaml') ||
        msg.contains('missing') ||
        msg.contains('Not a Flutter project')) {
      stdout.writeln('PASS_MISSING: $msg');
      exit(0);
    }
    stderr.writeln('FAIL_MISSING unexpected: $msg');
    exit(1);
  }
}
