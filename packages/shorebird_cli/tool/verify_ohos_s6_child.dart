/// Child probe: resolve must fail when workspace env is empty and yaml points
/// at a missing path (proves no hardcoded default workspace).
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
    if (msg.contains('ohos workspace') ||
        msg.contains('FLUTTERPATCH_OHOS_WORKSPACE') ||
        msg.contains('missing')) {
      stdout.writeln('PASS_MISSING: $msg');
      exit(0);
    }
    stderr.writeln('FAIL_MISSING unexpected: $msg');
    exit(1);
  }
}
