# OHOS hotfix pipeline (product)

Source of truth for the scripts installed under `~/.flutterpatch/tool/ohos_hotfix/`.

- `run_pipeline.py` — baseline / patch → `hotfix.zip`
- `scripts/gen_dynamic_interface.py` — release + broad-sdk (`d2b`) dynamic interface

`dart2bytecode --validate` uses `dynamic_interface_d2b.yaml` (Flutter public
barrels in callable/extendable/can-be-overridden). Release AOT uses the same
barrels for callable/extendable, host-only for can-be-overridden.

**R3 previous-aware (product default ON for `patch`)**:
- `FLUTTERPATCH_PREVIOUS_ELF=1` → `gen_snapshot --previous_elf` + `--previous_instructions_sizes`
  (l\|c\|n byte reuse when the pinned `gen_snapshot` supports it)
- `FLUTTERPATCH_CASCADE_MODE=framework` → Linker cascade bridge for remaining ihash drift
- Patch stage writes `stage_patch/out/previous_aware.json`

Gates:
- A-compiler: `bash scripts/r3_compiler_product_gate.sh`
- B-linker: `bash scripts/r2_linker_product_gate.sh`
- D-updater: `bash scripts/r4_updater_product_gate.sh`

After a toolchain DI fix, re-run **release** so the installed AOT embeds the
widened callable surface, then patch again.

```bash
cp tool/ohos_hotfix/run_pipeline.py ~/.flutterpatch/tool/ohos_hotfix/
cp tool/ohos_hotfix/scripts/gen_dynamic_interface.py ~/.flutterpatch/tool/ohos_hotfix/scripts/
```
