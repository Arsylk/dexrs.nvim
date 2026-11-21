# dexrs.nvim progress

Resume notes for an interrupted build. Brief: Neovim navigator for `dexrs export` output.

## Findings (checked)
- Map format (`<Unit>.java.map`, dexrs-ast source_map.rs): header `dexrs-java-map 1`;
  `class|field|method <start> <end> <id>`, `expr <start> <end> <MethodId> <CodeUnit>`,
  `synthesised <kind> <s> <e> <id>`, `absorbed <kind> <id> <kind> <id>`. Offsets are UTF-16
  code units from file start, half-open, properly nested. Lambda bodies are `absorbed` by the
  enclosing method and keep expr spans with the lambda's MethodId.
- Ids are dex-rs program-global interning order (dexrs-model program.rs `load`): per DEX in load
  order (classes.dex, classes2.dex, ... numeric; nested dirs only if no top-level), intern
  strings, types, protos, fields (field_ids order), methods (method_ids order); dedup by
  (class desc, name, type/proto). TypeId 0/1 = Object/Throwable pre-interned. ClassId = class_defs
  order across DEX files, first definition wins. Framework join happens after, so program ids
  are unaffected. Verified: multidex fixture Caller.call = MethodId 729 = classes.dex method_ids[729].
- `expr` provenance code unit = instruction offset in the method's insns (matches `dexrs dump`).
- report.json has no input path: plugin stores it in `.dexrs-nvim/input`.
- report.json: `fallbacks[] {method: descriptor, tier, reasons, details}`, `class_fallbacks`,
  `stage.methods[] {method, outcome, folds, ...}` with plugins. Deobf notes print as a
  `/* dex-rs deobf: ... */` comment right before the method span.
- `dexrs disasm --class` = baksmali text; instruction lines are `^    [a-z]`, payloads
  `^    .(packed-switch|sparse-switch|array-data)`; annotation bodies are indented deeper.
- hink export: 5 s, 2651 units, 335k map lines, 35 MB (`.scratch/hink`).
- nvim 0.13 has `nvim_echo(..., {kind='progress', status=..., percent=...})`.
- snacks picker `source.proc` streams a command's lines; use it over cached TSV lists.

## Design
- Go tool `indexer/` -> `bin/dexrs-nav`: `index`, `serve` (JSON lines on stdio), `list`.
  Index cached in `<export>/.dexrs-nvim/`, keyed by report.json size/mtime/sha256 + input + version.
- Lua `lua/dexrs/*`: root detection, server client, definition, references, pickers, smali,
  info, statusline, export command.

## Done
- [x] data study (above)
- [x] indexer/internal/dex/dex.go (header, tables, class data, code, call sites, handles)
- [x] indexer/internal/dex/insn.go (instruction widths, refs, payloads)

- [x] dex/artifact.go (APK/container entry order), program/ (id mirror, sites, JVM resolution)
- [x] srcmap/ (map parser, UTF-16 text, decl names), index/ (build, gob, TSV lists, check)
- [x] server/ ops: status outline at definition references implementations info search
      smali_target smali_locate from_smali (built; manual queries OK on fixtures)
- [x] CHECKED: `dexrs-nav check -exprs` on multidex and hink: 0 id mismatches, every expr cu is
      an instruction start (hink 291,459 exprs). hink index 0.44 s, 10 MB.
- [x] tests/fixture/{multidex,indy} exports + inputs committed for tests

- [x] go tests pass: index (ids vs maps, decoder vs `dexrs dump`, smali line counts = code
      insn counts, staleness), server (definition/refs/impls/lambdas/name fallback/info/outline/
      smali round trip/coverage), srcmap. `DEXRS_NAV_EXPORTS=<export>=<apk>` adds hink etc.
      hink: smali 22,050 methods 0 mismatched; 133,986 reference exprs all located.

## Next
- [x] Lua plugin, doc, tests, README
- hink checks: 133,986 reference expressions located; 22,050 smali methods matched
- Headless select/snacks tests pass, export command included
- Large scratch exports removed; fixture inputs retained
- Committed as initial navigator

## Review pass (2026-11-21)
- [x] removed `nice -n 19` everywhere (export, config, docs, Go test); export.threads defaults
      to 0 (dexrs CLI default)
- [x] name fallback restored per design: also where the map identifies nothing (labelled)
- [x] definition jumps push the tag stack (CTRL-T)
- [x] smali cache persistent: .dexrs-nvim/smali/<key>/ keyed by report SHA + input stamp
- [x] export root requires report.json with "tool": "dex-rs ..."
- [x] Subtypes / TypeUses indexes replace per-request whole-program scans
      (implementations, overrides, class signature uses); checked against the scans in tests
