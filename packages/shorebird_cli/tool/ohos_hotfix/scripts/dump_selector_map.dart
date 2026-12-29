// Dump dispatch-table selector id → name mapping from an AOT+TFA app.dill.
//
// sid comes from vm.procedure-attributes.metadata on instance members.
// callCount / flags come from vm.table-selector.metadata (no names there).
//
// Usage:
//   dart --packages=<dart_sdk_third_party>/.dart_tool/package_config.json \
//     scripts/dump_selector_map.dart <app.dill> <out.json> [--compact]
//
// Requires a dill produced with frontend_server `--aot --tfa`
// (vm.procedure-attributes.metadata + vm.table-selector.metadata present).

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:kernel/ast.dart';
import 'package:kernel/binary/ast_from_binary.dart'
    show BinaryBuilderWithMetadata;
import 'package:vm/metadata/procedure_attributes.dart';
import 'package:vm/metadata/table_selector.dart';

void main(List<String> args) {
  if (args.length < 2) {
    stderr.writeln(
      'Usage: dump_selector_map.dart <app.dill> <out.json> [--compact]',
    );
    exit(2);
  }
  final input = args[0];
  final output = args[1];
  final compact = args.contains('--compact');
  // Optional sidecar sha from wrapper: DUMP_SELECTOR_SHA256=...
  final sha = Platform.environment['DUMP_SELECTOR_SHA256'] ?? 'unset';

  final bytes = File(input).readAsBytesSync();

  final component = Component();
  final procRepo = ProcedureAttributesMetadataRepository();
  final tableRepo = TableSelectorMetadataRepository();
  component.addMetadataRepository(procRepo);
  component.addMetadataRepository(tableRepo);
  BinaryBuilderWithMetadata(Uint8List.fromList(bytes)).readComponent(component);

  // Prefer the repository instance registered on the component (builder may
  // replace/lookup by tag).
  final ProcedureAttributesMetadataRepository proc =
      component.metadata[ProcedureAttributesMetadataRepository.repositoryTag]
          as ProcedureAttributesMetadataRepository? ??
      procRepo;
  final TableSelectorMetadataRepository table =
      component.metadata[TableSelectorMetadataRepository.repositoryTag]
          as TableSelectorMetadataRepository? ??
      tableRepo;

  TableSelectorMetadata? tableMeta;
  for (final entry in table.mapping.entries) {
    tableMeta = entry.value;
    break;
  }
  if (tableMeta == null) {
    stderr.writeln(
      'ERR_NO_TABLE_SELECTOR_META: dill missing vm.table-selector.metadata '
      '(need frontend_server --aot --tfa)',
    );
    exit(1);
  }

  final Map<int, _SidAgg> bySid = {};

  void note(int sid, String kind, Member member) {
    if (sid == ProcedureAttributesMetadata.kInvalidSelectorId) return;
    final lib = member.enclosingLibrary.importUri.toString();
    final cls = member.enclosingClass?.name ?? '<top>';
    final name = member.name.text;
    final qualified = '$lib::$cls.$name';
    final slot = bySid.putIfAbsent(sid, () {
      final info = (sid < tableMeta!.selectors.length)
          ? tableMeta.selectors[sid]
          : null;
      return _SidAgg(
        sid: sid,
        callCount: info?.callCount,
        calledOnNull: info?.calledOnNull,
        tornOff: info?.tornOff,
      );
    });
    slot.names.add(name);
    slot.kinds.add(kind);
    if (slot.members.length < 32) {
      slot.members.add('$kind $qualified');
    } else if (slot.members.length == 32) {
      slot.members.add('...truncated...');
    }
  }

  for (final lib in component.libraries) {
    for (final cls in lib.classes) {
      for (final member in cls.members) {
        if (!member.isInstanceMember) continue;
        final attrs = proc.mapping[member];
        if (attrs == null) continue;
        note(attrs.methodOrSetterSelectorId, 'methodOrSetter', member);
        note(attrs.getterSelectorId, 'getter', member);
      }
    }
  }

  if (bySid.isEmpty) {
    stderr.writeln(
      'ERR_NO_PROCEDURE_ATTRS: no instance-member selector ids found '
      '(need frontend_server --aot --tfa)',
    );
    exit(1);
  }

  final tableLen = tableMeta.selectors.length;
  final sids = bySid.keys.toList()..sort();
  final selectors = <Map<String, dynamic>>[];
  for (final sid in sids) {
    final agg = bySid[sid]!;
    final names = agg.names.toList()..sort();
    if (compact) {
      selectors.add({'sid': sid, 'names': names});
    } else {
      final kinds = agg.kinds.toList()..sort();
      selectors.add({
        'sid': sid,
        'names': names,
        'kinds': kinds,
        'callCount': agg.callCount,
        'calledOnNull': agg.calledOnNull,
        'tornOff': agg.tornOff,
        'memberSample': agg.members,
      });
    }
  }

  int namedInRange = 0;
  for (final sid in sids) {
    if (sid >= 0 && sid < tableLen) namedInRange++;
  }

  // S13: pad reserved selector sids after TFA table (gen_snapshot pads runtime
  // table by the same count). Override with HOTFIX_RESERVED_SELECTORS.
  final reserved = int.tryParse(
        Platform.environment['HOTFIX_RESERVED_SELECTORS'] ?? '1024',
      ) ??
      1024;
  final reservedStart = tableLen;
  final reservedEnd = tableLen + reserved;

  final result = <String, dynamic>{
    'input': input,
    'inputSha256': sha,
    'tableSelectorCount': tableLen,
    'runtimeTableSelectorCount': reservedEnd,
    'namedSelectorCount': selectors.length,
    'namedInTableRange': namedInRange,
    'invalidSid': ProcedureAttributesMetadata.kInvalidSelectorId,
    'reservedSidCount': reserved,
    'reservedSidRange': {'start': reservedStart, 'end': reservedEnd},
    // S14 plumbing: base may declare reserved CID window in engine manifest.
    // N02: product SLA — per-Apply new-class burst budget (ClassTable grows;
    // multi-patch accumulation until VM cid max). Historical demo default was 8.
    'reservedCidCount':
        int.tryParse(Platform.environment['HOTFIX_RESERVED_CIDS'] ?? '2048') ??
            2048,
    'note':
        'sid→name from procedure-attributes on instance members; '
        'one sid may union multiple override/interface names. '
        'TableSelectorInfo itself has no name field. '
        'reservedSidRange is S13 pad after TFA tableLen.',
    'selectors': selectors,
  };

  File(output)
    ..createSync(recursive: true)
    ..writeAsStringSync('${const JsonEncoder.withIndent('  ').convert(result)}\n');

  stdout.writeln(
    jsonEncode({
      'wrote': output,
      'inputSha256': sha,
      'tableSelectorCount': tableLen,
      'namedSelectorCount': selectors.length,
      'namedInTableRange': namedInRange,
    }),
  );
}

class _SidAgg {
  _SidAgg({
    required this.sid,
    required this.callCount,
    required this.calledOnNull,
    required this.tornOff,
  });

  final int sid;
  final int? callCount;
  final bool? calledOnNull;
  final bool? tornOff;
  final Set<String> names = {};
  final Set<String> kinds = {};
  final List<String> members = [];
}
