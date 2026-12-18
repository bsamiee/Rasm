---
name: ghidra
description: "Use when reading, annotating, or emulating a binary through Ghidra, covering headless scripts and the Serve process"
---

# [TOOL_GHIDRA]

`analyzeHeadless` imports each binary once into one Ghidra project under `$GHIDRA_PROJECT_DIR` named after the binary's file name, with its architecture slices and earlier releases as programs named after their files. Every question on one binary runs bundle scripts on that project's saved programs.

[SCRIPTS]:
- [01]-[SERVE](scripts/Serve.java): Postscript running bundle scripts on request against programs of its project
- [02]-[ANALYZERS](scripts/Analyzers.java): Prescript skipping named analyzers during an import
- [03]-[STUBS](scripts/Stubs.java): Postscript naming and typing Objective-C message-send stubs
- [04]-[CATALOG](scripts/Catalog.java): Postscript writing the program index seeds come from
- [05]-[GRAPH](scripts/Graph.java): Postscript writing every call edge and non-call reference to a function
- [06]-[DECOMPILE](scripts/Decompile.java): Postscript decompiling seeds and their call neighborhood into one file
- [07]-[CALLSITES](scripts/CallSites.java): Postscript listing seed call sites with resolved arguments
- [08]-[RTTI](scripts/Rtti.java): Postscript listing Itanium C++ typeinfo, vtables, slots, and vtable users
- [09]-[EMU](scripts/Emu.java): Postscript emulating a plan of runs with external calls stubbed
- [10]-[APPLY](scripts/Apply.java): Postscript applying names, labels, comments, prototypes, and locals from row files
- [11]-[HEADERS](scripts/Headers.java): Postscript applying C header types and prototypes
- [12]-[DROP](scripts/Drop.java): Postscript removing data types by path

[FACTS]:
- Run: Postscripts take the output path as their first argument, `Serve.java` none
- Run: Runs name one program, as every program of a run writes the same `<out>`
- Run: Refused imports exit 0 with `REPORT: Import failed`, and a script that throws reports `REPORT SCRIPT ERROR` as later postscripts run on
- Run: A script that fails to load skips every later postscript, and an `Error` aborts the run without saving
- Install: Releases omit the decompiler of some platforms, `<decompiler>` being `$GHIDRA_INSTALL_DIR/Ghidra/Features/Decompiler`
- Install: `make -C <decompiler>/src/decompile/cpp ARCH_TYPE= ghidra_opt` builds `ghidra_opt`, moved to `<decompiler>/os/<platform>/decompile`
- Install: `<platform>` is `<os>_<arch>` (`mac_arm_64`, `linux_x86_64`)
- Help: `$GHIDRA_INSTALL_DIR/support/analyzeHeadlessREADME.md` lists every headless flag
- `$GHIDRA_PROJECT_DIR` holds saved analysis under the Mac user's Library or the Linux user's development folder. Ghidra rejects a path component starting with a dot
- Project: `<name>/<folder>` as the project argument imports to `/<folder>` and processes programs there, one folder per slice or release
- Program: Folders refuse a second import of one file name, `-overwrite` replaces the program and its edits
- Lock: One JVM opens a project, `-readOnly` included, a second run aborts with `LockException` while that JVM lives
- Lock: `lsof -t "$GHIDRA_PROJECT_DIR/<name>.lock~"` prints the holding JVM's pid, empty output means lock files a dead run left block nothing
- Lock: Runs stop by that pid, killing the `analyzeHeadless` shell leaves its child JVM holding the lock
- Lock: Imports into one project chain in one Bash call, runs on other projects start in parallel
- Writes: Runs save every script change at exit and `-readOnly` discards them, `Serve.java` saves each changed program with or without `-readOnly`
- Keys: Renames replace the `FUN_<hex>` name, the entry address stays the key, printed with no `0x`
- Analysis: `Apply Data Archives` applies `mac_osx.gdt` to a Mach-O at import, libc and CoreFoundation prototypes need no header
- Analysis: `-process` without `-noanalysis` re-analyzes the whole program
- Analysis: `Objective-C Message Analyzer` decompiles every function of an import, imports skip it for `Stubs.java`
- Memory: `GHIDRA_HEADLESS_MAXMEM=<size>` replaces the heap cap `MAXMEM_DEFAULT` sets in `analyzeHeadless`
- Memory: Decompiles spawn up to min(cores + 1, 10) native `decompile` processes outside the heap, `-max-cpu <n>` caps one run at n + 1
- Time: Imports and `Serve.java` run as background commands and end with a completion notice, `-process` script runs take the foreground
- Bundle: `-scriptPath` compiles each listed directory as one bundle at the JDK `JAVA_HOME` names, subdirectories become packages
- Bundle: Compile failures drop the failing file and every file referencing it
- Files: `<out>`, `<stubs>`, `<catalog>`, and `<report>` go under `<subject>/decompiled/<program>/` of a folder the caller names
- Files: `<macros>`, `<plan>`, and `<rows>` go under `<work>/<name>/`, `<work>` and `<logs>` being ignored folders of the working repository
- Files: Scripts and `-log` create their file's folder, `lipo` and redirects need `mkdir -p`
- Logs: `<logs>/<name>.log` appends each run's messages and printed lines, `<logs>/<name>-script.log` the printed lines alone

Numbered steps consume the step before. Bulleted cases are alternatives, one per command line in order.

## [01]-[READ]

Projects saved under `$GHIDRA_PROJECT_DIR`, a listed project answers from its saved programs, a binary without one takes an import:

```!
[ -n "$GHIDRA_PROJECT_DIR" ] && mkdir -p "$GHIDRA_PROJECT_DIR" && fd -d 1 -e gpr --format '{/.}' . "$GHIDRA_PROJECT_DIR" || echo 'GHIDRA_PROJECT_DIR: unset'
```

`<headless>` opens project `<name>` with the scripts bundle:

```bash
analyzeHeadless "$GHIDRA_PROJECT_DIR" <name> -scriptPath scripts -log <logs>/<name>.log -scriptlog <logs>/<name>-script.log
```

Program paths of project `<name>`:

```bash
<headless> -process -recursive -readOnly -noanalysis 2>/dev/null | rg -or '$1' 'project file: (.+) \('
```

Imports:
- Analysis with the Objective-C message analyzer off, stubs, then catalog
- One architecture of a universal Mach-O, named by `lipo -archs <binary>`, as the file the first line imports
- Headerless bytes with loader, base address without `0x`, and language named, then catalog

```bash
<headless> -import <binary> -preScript Analyzers.java 'Objective-C Message Analyzer' -postScript Stubs.java <stubs> -postScript Catalog.java <catalog>
lipo -thin <arch> <binary> -output <work>/<name>/<file>.<arch>
<headless> -import <file> -loader BinaryLoader -loader-baseAddr <hex> -processor <languageID> -postScript Catalog.java <catalog>
```

`<run>` opens the saved program without analysis:

```bash
<headless> -process <file> -noanalysis
```

After import:
1. Seeds with callers and callees into one file
2. Block dividers with line numbers, then a read of `<out>` from one function's line
3. Failed blocks, seeded again with `timeout=<seconds>` after a timeout and `payload=<megabytes>` after `Response buffer size exceeded`

```bash
<run> -readOnly -postScript Decompile.java <out> 'str:<needle>' 0x<hex> callees=1 callers=1
rg -n '^// --- \[' <out>
sed -n '/^\/\/ --- \[FAILED\]/,/^\/\/ --- \[GLOBALS\]/p' <out>
```

Alternative runs:
- Whole program as the seed
- Call sites of the seeds
- Every call edge and non-call reference
- C++ classes from typeinfo and vtables

```bash
<run> -readOnly -postScript Decompile.java <out> 're:.'
<run> -readOnly -postScript CallSites.java <out> <seed>...
<run> -readOnly -postScript Graph.java <out>
<run> -readOnly -postScript Rtti.java <out>
```

Seeds come from the catalog:
- `[STRINGS]` rows name the functions holding the feature their text belongs to, `[IMPORTS]` rows name the functions calling each library
- `[FUNCTIONS]` rows separate a dispatcher from a leaf by size and callee count, `callers=0` marks a function no call reaches
- Library `<EXTERNAL>` holds symbols bound by flat or weak lookup, C++ `new` and `delete` included
- Stub seeds of `CallSites.java` list one selector's sends, seed `_objc_msgSend` lists every send per selector

Seeds and settings of `Decompile.java` and `CallSites.java`:
- Seed: `0x<hex>` names the function containing the address
- Seed: `<name>` or `<namespace>::<name>` names functions by plain or qualified name, `re:<regex>` those with a matching plain or qualified name
- Seed: `str:<needle>` names functions referencing a defined string holding the needle case-insensitively, through a `__cfstring` struct included
- Seed: `tag:<tag>` names functions with the tag
- Setting: Both replace the program's stored decompiler `timeout=<seconds>` and `payload=<megabytes>` (30 and 50 by default)
- `Decompile.java` accepts `callers=<depth>` and `callees=<depth>`. `CallSites.java` rejects both. Repeated settings are errors
- Neighbors: Thunks and stubs among callers stand for their own callers, among callees for the function each reaches
- Neighbors: Callees expand before callers, so a function reached both ways keeps its callee role
- Targets: `CallSites.java` reads a thunk seed as the function it reaches

## [02]-[SERVE]

Repeated reads and edits on one project run through one `Serve.java` process, as each headless run pays a JVM start, bundle load, and project open:
1. Process in the background on any program of the project
2. One request per connection, the reply printing `ok <seconds>s[ saved <program>]`, `failed <seconds>s <cause>`, or `cancelled <seconds>s`
3. Stop, then the headless run saves and releases the project

```bash
<run> -postScript Serve.java
printf '%s\n' <program> <script> <argument>... | paste -s - | nc -U "$GHIDRA_PROJECT_DIR/<name>.sock"
echo stop | nc -U "$GHIDRA_PROJECT_DIR/<name>.sock"
```

- Requests: `<program>` is a project path (`<file>` or `/<folder>/<file>`), `<script>` any script on `-scriptPath`, tab-split cells keep spaces
- Requests: Run one at a time, a script edited between requests rebuilds before its next run
- Requests: A failed or cancelled request rolls back its edits, the next request saves none of them
- Requests: A refused request replies every fault and the script's usage joined by `; `, the usage keeping its line breaks
- Requests: A script throwing `LinkageError` or `StackOverflowError` fails its request, and `Serve.java` serves on
- Malformed, late, or unterminated requests reply `failed 0.000000000s <cause>`. `stop` sends no reply
- Requests: An empty cell between tabs passes an empty argument
- Socket: Intake and reply each allow five seconds, so an idle connection delays the next request at most that long
- Socket: A request line holds at most 65536 characters before its newline
- Socket: `nc` exits 1 with no reply when no `Serve.java` runs on the project
- Socket: Paths over 102 bytes on macOS fail `Serve.java` with `Unix domain path too long`, import under a shorter `<name>`

## [03]-[LOCATE]

Strings, imports, and functions below the catalog's top rows, by text or name:

```bash
rg -n -i '<regex>' <catalog>
```

## [04]-[ANNOTATE]

Edits from row files, one row per line with tabs between cells, apply names first, then prototypes, local removals, and renames over one decompile, then `Catalog.java` rewrites the catalog in the same process:

```bash
<run> -postScript Apply.java <report> <rows>... -postScript Catalog.java <catalog>
```

`Apply.java` rows:
- Cells: `<address> <namespace> <name> <prototype> <comment> <locals> <kind>`, `-` or an empty cell for none, `#` lines skipped
- Kind: `function` (default) names, comments, and creates a function where none starts, `label` places a primary label and plate comment
- Namespace: `<a>::<b>` creates the hierarchy and turns its innermost namespace into a class
- Prototype: C declaration parsed against the program's types, its function name ignored, an absent type name rejects the row
- Prototype: `struct <name> *` declares an absent struct
- Locals: `<local>=<name>[:<type>]` renames and retypes a local or parameter, `<local>=` or `re:<regex>=` removes stored ones, `;` between entries
- Locals: `re:<regex>=<name>` is refused, as a rename names one local

Types and prototypes absent from `mac_osx.gdt`, from C headers:
1. Predefined macros of the target from clang without blocks, one file of `#define` lines
2. Headers parsed under the macros, a header of `typedef struct <name> <name>;` lines declares types a prototype names

```bash
clang -dM -E -x c /dev/null -target <triple> -fno-blocks -o <macros>
<run> -postScript Headers.java <report> <header>... -I<dir>... -imacros<macros>
```

`Headers.java`:
- Defines: `-D<name>[=<value>]` on the command wins over a macro in the `-imacros` file
- Defines: CParser rejects the `^` block pointers `__BLOCKS__` enables, `-fno-blocks` keeps the macro out of `<macros>`
- Include: CoreFoundation and C library headers parse under `-I` framework `Headers`, `usr/include`, and clang's `include`
- Include: `__has_include` and `::` conditions are rewritten in headers a literal `#include` reaches, a macro-named `#include` skips the rewrite
- Include: Rewritten copies of every reached header precede the `-I` folders on the search path, so `#include_next` finds the next folder's copy
- Prototypes: Definitions apply to functions of their name, on Mach-O with a leading underscore too, and follow a thunk to the thunked function

Types removed by path:

```bash
<run> -postScript Drop.java <report> /<category>/<name>...
```

`AutoVersionTrackingScript.java` copies names, comments, and prototypes from an analyzed earlier release in the same project and saves `<session>` in `/`:

```bash
<run> -postScript AutoVersionTrackingScript.java / <session> /<folder>/<file>
```

## [05]-[EMULATE]

`Emu.java` runs a JSON plan of runs on fresh p-code machines over the program image:

```json
{
    "stubs": { "<external>": "<sleigh>" },
    "runs": [
        {
            "id": "<id>",
            "entry": "<seed> | 0x<hex>",
            "keep": false,
            "registers": { "<register>": "0x<hex>" },
            "memory": { "0x<hex>": "<hex bytes>" },
            "reads": { "0x<hex>": 16 },
            "results": [ "<register>" ]
        }
    ]
}
```

```bash
<run> -readOnly -postScript Emu.java <out> <plan>
```

- Memory: `keep` runs on memory the previous run left
- Steps: Plan `steps` caps each run at 100000 instructions and stub calls by default, a run's `steps` replaces it
- Steps: Every step pays Ghidra's p-code interpreter, so a run raises its `steps` only after an `exhausted` stop
- Values: Addresses in `entry`, `memory`, and `reads` are `0x<hex>` or a seed matching one function
- Reading stops at the first malformed value and reports its JSON path (`$.runs[1].steps`). Bad map keys report their map (`$.runs[1].registers.`)
- Values: Checks of ids, steps, null runs and values, stub names, and stub Sleigh report every fault, a Sleigh fault naming its stub
- Registers: Runs start from the program's register context at the entry, `registers` values replace it
- Steps: The budget suspends between p-code ops, so instructions with no p-code ops run past it
- Steps: A cancel suspends the run at its next step, and the script ends cancelled
- Stubs: Thunks and pointer slots of an external function run the plan's Sleigh for its name or zero the return register, then return
- Stubs: Sleigh writes registers and memory (`x0 = *[ram]:8 0x<hex>:8;`), a heap is a cell the stub advances
- Layout: Sentinel return address, stub traps, and stack sit above the program's last block, inputs go outside program blocks and layout
- Stops: `returned` at the sentinel, `exhausted` at the step budget, `faulted` with the p-code fault
- Results: Default calling convention's return register when a run names none
- Userops: Language operations with no definition run as no-ops and count per name

## [06]-[CLEANUP]

Work ends deleting `<work>/<name>/` and each `<out>` no finding cites, the saved project keeps imports, analysis, and edits

## [07]-[FORMAT]

Every file opens with `// --- [INDEX]` over `// <program> <language> <counts>`, sections with `// --- [NAME]` padded to column 90:
- Index: `args=<arguments>` closes the counts of a script that takes arguments after `<out>`
- Catalog: `[STRINGS]` rows `<address> <text> functions=<count> <name>...`, `[IMPORTS]` rows `<library> <prototype> callers=<count> <name>...`
- Catalog: `[FUNCTIONS]` rows `<address> <name> size=<bytes> callers=<count> callees=<count> source=<source>`
- Catalog: `[STRINGS]` and `[IMPORTS]` rows rank by count and `[FUNCTIONS]` rows by size, names sort by entry address
- Catalog: Callers of a thunk or stub count for the function it reaches, thunks and stubs hold no `[FUNCTIONS]` row
- Graph: `[CALLS]` rows `<address> <name> -> <address> <name>`, `[REFERENCES]` rows `<address> <name> <- <from> <address> <name>|-`
- Decompile: Blocks `// --- [<name>]` over `// <address> size=<bytes> <role> callers=<count>[: <names>]`
- Decompile: `<role>` is `seed`, `caller:<depth>`, or `callee:<depth>`, `<count>` and `<names>` the callers with a block in the file by entry address
- Decompile: `[FAILED]` rows `// <address> <name> <role>: <cause>`, thunk and stub seeds hold `// <address> thunk -> <name>` or `stub -> <name>`
- Decompile: Decompiler prints `$` and `:` of a stub name as `_`, `_objc_msgSend$length` appears as `_objc_msgSend_length` in a block
- Decompile: `[GLOBALS]` holds one row `// <address> <type> <name>[ = <value>]` per global the blocks reference
- Decompile: `[TYPES]` holds Ghidra's built-in typedefs, then every composite, enum, and typedef the blocks name
- CallSites: `// --- [<target>]` over `// <name> @ <address> callers=<count> calls=<count>`
- CallSites: Rows `<address> <caller>: [$<selector> ]<arguments>` sorted by caller entry then address
- CallSites: A line break of the decompiled text reads as one space in `<arguments>`
- CallSites: Stub call arguments open with the receiver, `$?` marks a stub with no selector string resolved
- CallSites: `[FAILED]` rows `// <address> <caller>: <cause>` per caller the decompiler failed on and per call holding no argument list
- Rtti: `[TYPEINFO]` rows `<address> class|si|vmi <type> [<base>@<offset>/<flags>...]`, types in Itanium encoding `c++filt _ZTS<type>` reads
- Rtti: `<flags>` is `virtual`, `public`, both joined by `,`, or `-`
- Rtti: `[VTABLES]` rows `<vtable> <typeinfo> <type> offset=<offset-to-top> slots=<count>`
- Rtti: `[SLOTS]` rows `<vtable> <slot> <target> function|import|code <name>`, `[USERS]` rows `<vtable> <from> <function>|-`
- Rtti: `[FAILED]` rows `// <address> class|si|vmi|vtable|slot: <message>` per unreadable typeinfo, vtable, or slot
- Rtti: An unreadable slot ends its vtable, which keeps the slots before it
- Emu: `[LAYOUT]` rows `sentinel|traps|stack <address>`, `[STUBS]` rows `<address> <name> requested|fallback[ slot=<address>...]`
- Emu: `[RUNS]` rows `<id> <stop> steps=<count> pc=<address>[: <cause>] <register>=0x<hex>...`, `[CALLS]` rows `<id> <step> <name> from <address>`
- Emu: `[READS]` rows `<id> <address> <hex>`, `[USEROPS]` rows `<id> <name> count=<count>`
- Emu: `[EXECUTED]` and `[UNINITIALIZED]` rows `<id> [<first>, <last>]` per range executed or read outside the image and the run's writes
- Apply: `[NAMED]`, `[LABELED]`, `[TYPED]`, `[REMOVED]`, and `[RENAMED]` rows `<address> <result>`, `[REJECTED]` rows `// <address> <step>: <cause>`
- Headers: `[PARSED]` and `[FAILED]` per header, `[PREPROCESSOR]` and `[PARSER]` messages naming the original headers, `[APPLIED]` per function
- Headers: `[REJECTED]` rows `` // <address> <name>: wants `<prototype>`, keeps `<prototype>` ``
- Stubs: `[RENAMED]` rows `<address> <old> -> <new>`, `[TYPED]` rows `<address> <name>` per stub whose name already held its selector
- Stubs: `[UNCHANGED]` and `[UNRESOLVED]` rows `<address> <name>`
- Stubs: `[REJECTED]` rows `// <address> <name>: <cause>`
- Stubs: Renamed stubs take the `__objc_msgSend_stubs` convention where the program declares it, `unknown` elsewhere, and `ID` as `self` and return
- Stubs: Programs without the `ID` type get names alone
- Drop: `[REMOVED]`, `[KEPT]`, and `[ABSENT]` rows per path, `[KEPT]` naming a type the manager refused to remove

## [08]-[EXTEND]

Each new postscript writing a file is one `headless.ReportScript` at the bundle root, its `sections` composing a named package that holds the logic, its `form` stating the operands:
- Layout: `-postScript <Script>.java` resolves at a `-scriptPath` root alone, so entry scripts stay unpackaged and logic goes in a package
- Layout: Package classes compile on the plain classpath of Ghidra's jars too, where JMH and JFR method timing reach them
- Name packages to avoid Ghidra jars (`decompiler`, `generic`, `util`, `db`, `help`). Bundle imports resolve overlapping names to the framework copy
- Build: Ghidra recompiles only files newer than their classes, a changed signature in a shared file takes `touch` on each caller
- Build: Bundles compile without `--enable-preview`, so a preview language feature or API fails the file and every file referencing it
- Profiles: `GHIDRA_HEADLESS_JAVA_OPTIONS='-XX:StartFlightRecording:method-profiling=max,filename=<logs>/<name>.jfr'` before `<run>` samples a script
- Profiles: `jfr print --events jdk.ExecutionSample --stack-depth 128 <logs>/<name>.jfr` prints samples, each owned by its innermost bundle frame
- Profiles: `method-timing=<class>::<method>` takes Ghidra classes alone, as the OSGi loader resolves no `jdk.jfr.tracing` for a bundle class
- Source: `lib/<module>-src.zip` beside each module jar under `$GHIDRA_INSTALL_DIR/Ghidra` holds the installed API's source
- Script: `headless.Script` is the base of a postscript without a file, `body` returning its log line
- Script: `value` throws `Result.Refusal` holding every fault and the usage, which `Result.attempt` turns back into faults
- Script: `Script.MONITOR` binds the run's task monitor for every package member
- Carriers: `Result` holds expected failures as `Fault` cases, `attempt` converts named exceptions, `zip`, `all`, and `unless` collect every fault
- Carriers: `Result.partition` splits results once into values and faults for a report
- Libraries: Guava, Gson, commons-lang3, and commons-io are on the script classpath
- Serve: `end(true)` commits the headless transaction, so each request's `withTransaction` owns its commit and its rollback
- Serve: An aborted inner transaction aborts every transaction around it, so row edits of `Apply.java` open none of their own
- Decompile: `DecompilerCallback` ignores a failed `openProgram`, so `Decompilation` opens one probe first
- Emulation: A write over decoded bytes drops every cached decode, as self-modifying code can rewrite any block
- Headers: CParser takes `f` and `d` float suffixes alone and no unnamed array parameter, so `Frontend` drops `L` and `f16` and reads `*[]` as `**`
- Headers: `DefineTable.getParams` stops a `__VA_ARGS__` read at a nested call's `)`, so `MacroTable` returns every argument after a `,` or the start
- Headers: `DefineTable.getParams` toggles on every quote, so `MacroTable` masks string and character literals before it counts parentheses
- Headers: `PreProcessor` exposes no setter for its `DefineTable`, so `Frontend` writes the private `defs` field
- Headers: `CParserUtils.parseSignature` takes the name after the last space, so `Edits` writes `*` as `* ` in a prototype
- Stubs: `Objective-C Message Analyzer` names a stub `<selector>` in namespace `objc_stub`
- Stubs: `MessageStubs` keeps the linker's `_objc_msgSend$<selector>`, which one seed regex selects
- Rtti: libc++ on Apple arm64 sets bit 63 of a typeinfo's name pointer for a non-unique name, so `Itanium` clears it there alone
