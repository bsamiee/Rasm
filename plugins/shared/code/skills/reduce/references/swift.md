# [SWIFT]

Swift targets hold `.swift` files of root `Package.swift` modules, which `xcodebuild` builds through workspace `<workspace>`, and of nested SwiftPM roots. Placeholders: `<Module>` names a target as `Package.swift` prints it, `<package>` its checkout folder, `<paths>` files each pass edits, `<dir>` session scratch folder, `<roots>` folders holding Swift code, `<maps>` folder of the repository's module maps over private frameworks, `<SPI>` module one of them declares, `<config>` the folder holding the repository's checker configuration, `$D` this checkout's Xcode build folder, `$B` its built products, `$MM` module map arguments a built module's symbol graph reads, and `sg <Module> <level>` writes one module's symbol graph at one access level to `<dir>/sg/<Module>/`, with a row per symbol (path, kind, level, first doc line) in `<dir>/sg/<Module>.tsv`:

```bash
D=$(dirname "$(rg -l -a -F "$PWD/<workspace><" ~/Library/Developer/Xcode/DerivedData/*/info.plist)") && B="$D/Build/Products/Debug"
MM=$(fd -e modulemap . "$D/SourcePackages/checkouts" <maps> "$D/Build/Intermediates.noindex/GeneratedModuleMaps" | sed 's/^/-Xcc -fmodule-map-file=/')
sg() { mkdir -p <dir>/sg/$1 && xcrun swift-symbolgraph-extract -module-name "$1" -target "arm64-apple-macos$(xcrun --show-sdk-version)" -sdk "$(xcrun --show-sdk-path)" \
    -I "$B" -F "$B" $MM -minimum-access-level "$2" -skip-synthesized-members -output-dir <dir>/sg/$1 &&
    jq -r '.symbols[] | [(.pathComponents | join(".")), .kind.identifier, .accessLevel, (.docComment.lines[0].text // "")] | @tsv' <dir>/sg/$1/*.symbols.json > <dir>/sg/$1.tsv; }
```

Nested SwiftPM roots build apart, and targets of root folder `<root>` run `B=$(swift build --package-path <root> --show-bin-path) MM= sg <Module> <level>`.

## [01]-[SKILLS]

| [INDEX] | [TARGET]          | [SKILLS]                      | [CONDITION]                                                  |
| :-----: | :---------------- | :---------------------------- | :----------------------------------------------------------- |
|  [01]   | Any Swift         | `swift:coding`                | Every target, whatever it imports                            |
|  [02]   | Tests             | `swift:testing`, `code:test`  | Test target, or pass changing one                            |
|  [03]   | SDK or SPI member | `tool:inspect`, `search:code` | Imports `<SPI>`, or framework member its documentation omits |

Core modules take no skill of their own, as the `swift:coding` module table names each module's field and its references name each module's forms.

## [02]-[SOURCES]

Swift targets read the standard library, each module `swift:coding` lists, SDK, and repository module maps over private frameworks every session, whatever they import, at their build's resolved release. Package reads, one command per step:
1. Version: Xcode, Swift, and SDK the build selects, and each pin of root `Package.resolved`, never a `from:` range of `Package.swift`
2. Guide: package checkout's agent guide, else its DocC root article with topic groups, as checkouts hold DocC catalogs and no `AGENTS.md`
3. Language: `Swift`, `_Concurrency`, `_StringProcessing`, `RegexBuilder`, `Synchronization`, and `Observation`
4. Collections: `OrderedCollections` and `DequeModule` from `$B`, then `HeapModule`, `HashTreeCollections`, and `BitCollections` from checkout source
5. Async sequences: `AsyncAlgorithms`
6. Enum cases: `CasePaths` and `CasePathsCore`
7. Files and processes: SDK `System` and `Subprocess`
8. Settings and lifecycle: `Configuration`, `ServiceLifecycle`, and `UnixSignals`
9. Observability: `Logging`, `Tracing`, `Instrumentation`, `OTel`, `OTelSemanticConventions`, and `SystemMetrics`
10. Updates: `Sparkle`, binary framework the extractor reads from `$B`
11. Command lines: `ArgumentParser` for command-line targets, from the build holding it
12. SDK: `Foundation`, `AppKit`, `Darwin`, and each further framework the target imports
13. SPI: umbrella header of each module map under `<maps>` read whole, its Swift view, then exports of the framework it links
14. Workspace: modules `<Module>` depends on with their folders from `Package.swift`, each read whole and at its `package` level
15. Candidates: dependencies, pin products, SDK frameworks, Swift modules, and SPI listed whole, each module doing a target job read deeply and added

```bash
xcodebuild -version && swift --version && xcrun --show-sdk-version && jq -r '.pins[] | "\(.identity)\t\(.state.version // .state.revision[0:8])"' Package.resolved
fd -d 2 -i '^(agents\.md|llms.*\.txt)$' "$D/SourcePackages/checkouts/<package>"; rg -l --no-ignore '^# ``<Module>``' "$D/SourcePackages/checkouts/<package>" -g '*.md' | xargs rg -n '^#{2,3} '
for m in Swift _Concurrency _StringProcessing RegexBuilder Synchronization Observation; do sg $m public; done
for m in OrderedCollections DequeModule; do sg $m public; done
rg -n '\bpublic (\w+ )*(func|var|let|init|subscript|struct|enum|class|protocol|typealias|case)\b' "$D/SourcePackages/checkouts/swift-collections/Sources/<Module>"
sg AsyncAlgorithms public
for m in CasePaths CasePathsCore; do sg $m public; done
for m in System Subprocess; do sg $m public; done
for m in Configuration ServiceLifecycle UnixSignals; do sg $m public; done
for m in Logging Tracing Instrumentation OTel OTelSemanticConventions SystemMetrics; do sg $m public; done
sg Sparkle public
B=$(swift build --package-path <root> --show-bin-path) MM= sg ArgumentParser public
for m in Foundation AppKit Darwin; do sg $m public; done
xcrun swift-synthesize-interface -module-name <SPI> -sdk "$(xcrun --show-sdk-path)" -target "arm64-apple-macos$(xcrun --show-sdk-version)" -I <maps>
F=$(rg -oN 'link framework "(\w+)"' -r '$1' <maps>/module.modulemap) && dyld_info -exports "/System/Library/PrivateFrameworks/$F.framework/$F"
swift package --scratch-path <dir>/spm dump-package > <dir>/package.json && jq -r --arg m '<Module>' '.targets as $t | ($t[] | select(.name == $m) | .dependencies[] | (.byName // .target // .product)[0]) as $d
    | $t[] | select(.name == $d) | "\(.name)\t\(.path // "Sources/\(.name)")"' <dir>/package.json
sed -n '/^    dependencies: \[/,/^    \]/p' Package.swift
for p in $(jq -r '.pins[].identity' Package.resolved); do swift package --package-path "$D/SourcePackages/checkouts/$p" --scratch-path <dir>/spm dump-package |
    jq -r --arg p "$p" '.products[] | "\($p)\t\(.name)\t\(.targets | join(","))"'; done
ls "$(xcrun --show-sdk-path)/System/Library/Frameworks" "$(xcrun --show-sdk-path)/usr/lib/swift" "$(xcrun --show-sdk-platform-path)/Developer/Library/Frameworks" <maps>
```

Reads hold under conditions below:
- Built: `sg` reads modules a scheme target builds, and collections modules no target depends on read from their `public` source lines and DocC
- Synthesis: `swift-synthesize-interface` with `-module-name <Module> -include-submodules` prints SDK modules as Swift where a row lacks a signature
- Overlays: overlay `.swiftinterface` files under a framework hold Swift-only members synthesis omits
- Products: `dump-package` takes `--scratch-path`, as runs without it write `.build` into the checkout
- Adoption: modules from a pin no target names join through their `Package.swift` product row, then read through `sg` after next build

## [03]-[MAPPING]

Maps list what each module of the target declares, at which access level, and who reads it, one command per step, each run once:
1. Levels: declarations per module at each access level, top-level declarations counted apart, from symbol graph of the last workspace build
2. Wide access: `package` declarations no file outside their module names, each an `internal` candidate a build confirms
3. Unread: declarations with a name the repository spells once, at the declaration itself
4. Protocols: conformance sites per repository protocol, a count of 1 marking a protocol with one conformer
5. Constants: module-scope and `static let` values, each traced to its readers and to the source owning its value
6. Name families: names differing by builder word, affix, plural, or initialism case, each family read whole
7. Suites: test files reading `internal` members through `@testable import`
8. Dependents: modules depending on `<Module>`, from `<dir>/package.json` that `dump-package` writes
9. Text: sites spelling a member, key, host constant, or message a declaration holds, and mentions in docs, skills, and manifests
10. Like work: clone pairs touching the target across `<roots>`, ranked by lines times similarity
11. Nesting: deepest block per member from the compiler's parse tree, deepest first

```bash
sg <Module> private && awk -F'\t' '{ n[$3]++; if ($1 !~ /\./) t[$3]++ } END { for (a in n) print a "\t" n[a] "\ttop " t[a] + 0 }' <dir>/sg/<Module>.tsv
P=$(jq -r --arg m '<Module>' '.targets[] | select(.name == $m) | .path // "Sources/\($m)"' <dir>/package.json) && awk -F'\t' 'NR == FNR { w[$0]; next } !($1 in w) { print $2 "\t" $3 }' \
    <(rg -ow --no-filename -g '*.swift' -g "!$P/**" '[A-Za-z_]\w*' <roots> | sort -u) <(jq -r --arg r "file://$PWD/" '.symbols[] | select(.accessLevel == "package" and .location != null)
    | [(.pathComponents[-1] | sub("\\(.*"; "")), (.pathComponents | join(".")), "\(.location.uri | ltrimstr($r)):\(.location.position.line + 1)"] | @tsv' <dir>/sg/<Module>/*.symbols.json)
awk -F'\t' 'NR == FNR { c[$2] = $1; next } c[$1] == 1' <(rg -ow --no-filename -g '*.swift' '[A-Za-z_]\w*' <roots> | sort | uniq -c | awk '{ print $1 "\t" $2 }') \
    <(jq -r '.symbols[] | select(.accessLevel != "public" and (.kind.identifier | test("init|subscript|deinit|op$") | not))
    | [(.pathComponents[-1] | sub("\\(.*"; "")), .accessLevel, (.pathComponents | join("."))] | @tsv' <dir>/sg/<Module>/*.symbols.json) | sort -u
ast-grep outline $(git ls-files <roots> | rg '\.swift$') --items structure --json=stream | jq -r '.items[] | select(.symbolType == "interface") | .name' | sort -u | while read -r p; do
    printf '%s\t%s\n' "$(rg -c --no-filename "^\s*(\w+ )*(struct|enum|class|actor|extension) [\w.]+(<[^>]*>)?:[^{]*\b$p\b" -g '*.swift' <roots> | awk '{ s += $1 } END { print s + 0 }')" "$p"; done | sort -n
rg -n '^(\w+ )*let \w+|^\s+(@\w+ )*(\w+ )*static let \w+' <paths>
ast-grep outline <paths> --items structure --view expanded --json=stream | jq -r 'select(.path | endswith(".swift")) | .items[] | select(.isImport | not) | .name, (.members[]?.name | sub("^.*\\."; ""))' |
    sort -u | awk '{ k = $1; if (k ~ /^(make|create|build|new|run|to|from|get|with)[A-Z]/) sub(/^(make|create|build|new|run|to|from|get|with)/, "", k); k = tolower(k); sub(/(of|for|with|from|s|es)$/, "", k)
    v = tolower(substr($1, 1, 1)) substr($1, 2); sub(/s$/, "", v); if (!((k, v) in seen)) { seen[k, v]; d[k]++ } g[k] = g[k] " " $1 } END { for (k in g) if (d[k] > 1) print g[k] }'
rg -l '@testable import <Module>\b' <roots>
jq -r --arg m '<Module>' '.targets[] | select(any(.dependencies[]; (.byName // .target // .product)[0] == $m)) | .name' <dir>/package.json
rg -nw '<name>' .
jscpd --config <config>/jscpd.json --similarity 0.6 --min-nodes 60 --format swift --reporters json --output <dir>/jscpd <roots>;
    jq -r --arg t "$PWD/<target>/" '[.duplicates[] | select((.firstFile.name | startswith($t)) or (.secondFile.name | startswith($t)))] | sort_by(-(.lines * .similarity))[]
    | "\(.lines)\t\(.similarity)\t\(.firstFile.name):\(.firstFile.start)\t\(.secondFile.name):\(.secondFile.start)"' <dir>/jscpd/jscpd-report.json
xcrun swiftc -dump-parse -swift-version 6 <paths> 2>&1 | awk '{ match($0, /^ */); i = RLENGTH; while (n && b[n] >= i) n--; while (m && d[m] >= i) m-- }
    /^ *\((func|constructor|accessor)_decl / { d[++m] = i; match($0, /"[^"]*"|for="[^"]*"/); f[m] = substr($0, RSTART, RLENGTH) }
    /^ *\(closure_expr .*single_expression/ { e = 1 }
    /^ *\((if|guard|for_each|while|repeat_while|switch|do|do_catch)_stmt / { w[n] = 1 }
    /^ *\(brace_stmt / { b[++n] = i; w[n] = !e; e = 0; t = 0; for (j = 1; j <= n; j++) t += w[j]
        if (t > 2 && match($0, /range=\[[^:]+:[0-9]+/)) { r = substr($0, RSTART + 7, RLENGTH - 7); k = f[m] "\t" r; sub(/:[0-9]+$/, "", k)
            if (t - 1 > x[k]) { x[k] = t - 1; s[k] = r } } }
    END { for (k in x) print x[k] "\t" s[k] "\t" substr(k, 1, index(k, "\t") - 1) }' | sort -rn
```

Command outputs read by their own rules:
- Levels: libraries exporting at `package` hold graph `public` rows of macro output alone (`@CasePathable`'s `AllCasePaths`)
- Graph: private declarations have no source location, per-file counts of them come from the outline, and graph counts are per module
- Dropped: symbol graphs omit `package` protocols refining a protocol of a `package import` module, and step 4 reads source
- Build: symbol graphs read last build, and modules the extractor aborts on below `public` take their map from outline
- Wide access: compiler rejects narrowings a wider signature exposes, and each printed row is a candidate a build of its narrowed form proves
- Unread: macro and wrapper storage (`_name`, `_$observationRegistrar`, `$name`) lacks source text, and count 1 keeps hand-written declarations alone
- Witnesses: stored fields a synthesized coder reads, cases a raw value decodes, and members a host calls by protocol have readers no text shows
- Readers: no reference index runs outside SourceKit, `rg -nw` finds candidate sites, and a build of the narrowed or removed form names each reader
- Families: type and value sharing a word (`kind: Kind`) follow Swift convention and print nothing, and each group is one concept spelled apart
- Outline: tree-sitter fails on constructs (`where` on an `associatedtype`, `catch` pattern lists) and prints an `ERROR` name, its span read whole
- Clones: jscpd exits 1 whenever a pair prints, and the ranking reads its report regardless
- Nesting: swiftlint `nesting` counts nested declarations alone and measures no logic depth
- Blocks: `{}` blocks below a member body count one level each (branch, `guard` else, loop, `do`, `catch`, `switch` case), an `else if` chain one
- Closures: single-expression closures count no level unless their own body holds a branch, as a branch in a closure nested inside counts there
- Parse: `-dump-parse` reads syntax with no imports or build, `-swift-version 6` accepts bare slash regex literals, and output goes to stderr

## [04]-[MECHANISMS]

Swift states a concept once through its type: synthesis and attached macros write members a declaration implies, enums hold exclusive states, extensions attach operations to the type they act on, and access levels narrow each name to its readers. Upcoming features and settings of `Package.swift` decide which forms compile: `ExistentialAny` requires `any` on every existential, `InternalImportsByDefault` keeps imports internal, `MemberImportVisibility` resolves members only through modules the file imports, and `defaultIsolation(MainActor.self)` puts an app module on the main actor. Most reductions delete a member the compiler or a macro writes, or move a free function onto its type.

[NAMES]:
- Initializers: `init` overloads, failable `init?`, and `init(_:) throws(E)` replace builders returning `Self`, as each type is its own constructor
- Labels: argument labels state each parameter's role (`events(of:)`, `events(of:eventMask:)`), and base names join no preposition or noun
- Nested types: parts of a type nest under it (`FileError.Reason`, `Download.Phase`), and one exported name holds them
- Implicit members: static members and cases read as `.name` where the type is known, and types need no global constant beside them

[SYNTHESIS]:
- Memberwise: structs take an `init` over stored fields at `internal` or narrower, and an `init` in an extension keeps it
- Codable: synthesized coders read `CodingKeys`, with raw values holding wire names apart from field names and a case subset leaving fields out
- Strategies: `keyEncodingStrategy` and `keyDecodingStrategy` convert every key a coder writes, in place of a raw value per key
- Conformances: `Equatable`, `Hashable`, `Comparable` for enums, and `CaseIterable.allCases` synthesize on a type or its extension in the same file
- Raw values: `String` enum raw values default to their case name, and `RawRepresentable` over a `Codable` raw value codes through it
- Conditional: `extension X: P where T: P {}` synthesizes `P` for each generic argument that holds it (`Pair: Hashable`)

[CASES]:
- Sums: enums with associated values hold exclusive states, `indirect` cases hold recursion, and a `switch` missing a new case fails to compile
- Uninhabited: `Never` removes a case at its type (`Result<T, Never>`, `throws(Never)`), in place of a case no value reaches
- Case paths: `@CasePathable` writes case reads (`.is(\.x)`, `[case: \.x]`), and `@dynamicMemberLookup` reads a case as a property
- Matching: tuple subjects decide over many values, `case let` binds in a condition list, and `where` holds a test one arm reads

[EXTENSIONS]:
- Protocol extensions: default members written once serve every conformer (`errorDescription` of an error protocol, `encode(to:)` of a wire protocol)
- Constraints: `extension Sequence<UInt8>` and `where` clauses add members to every matching type, and a conformance adapts a host type
- Placement: members sit on the type they act on, in their concept's file, in place of type-first free functions
- Markers: protocols with a defaulted `associatedtype RawValue = Never where RawValue == Never` reject raw-value enums

[ACCESS]:
- Levels: `private` reaches its declaration and same-file extensions, `fileprivate` its file, `internal` its module, `package` its package
- Setters: `private(set)` and `package private(set)` keep a read wide and its write narrow, in place of a computed property over private storage
- Imports: `package import` names a module only where a `package` signature states its type, and `@testable import` reaches `internal` from suites

[EFFECTS]:
- Failure: `throws(E)` states one module error, `throws(Never)` none, and a generic `E` lets a higher-order function rethrow its closure's error
- Isolation: `actor` holds state its updates suspend over, `Mutex` and `Atomic` synchronous state, `async let` and task groups child work
- Default isolation: modules under `defaultIsolation(MainActor.self)` run declarations on the main actor, and `nonisolated` on a type covers its members
- Ownership: structs and enums copy, classes hold identity alone, `~Copyable` holds a single-owner handle, `sending` moves a value across regions

[TYPES]:
- Generics: `some P<Assoc>` for one concrete type per call or result, `any P<Assoc>` for mixed values, parameter packs for many distinct types
- Key paths: act as functions (`map(\.name)`), `KeyPathComparator` states a sort, and a `WritableKeyPath` parameter replaces a setter per field
- Wrappers: `@propertyWrapper` types and accessor macros state one get and set pair for every property using them, and `$name` reads its projection
- Builders: `@resultBuilder` types (`ViewBuilder`) state a declarative tree as statements, in place of arrays built by hand

Host rules apply where the compiler checks code, each proved by a probe or a build of root `Package.swift`:
- Coders: hand-written `init(from:)` keeps synthesized `encode(to:)` over the same `CodingKeys`, and a hand-written encoder matching it goes alone
- Enums: synthesized `Codable` writes `{"<case>": {"<label>": ..., "_1": ...}}` and `{"<case>": {}}`, a shape apart from a `_tag` field form
- Observable: synthesized `Codable` of an `@Observable` class writes `_<field>` keys, and its warning on `_$observationRegistrar` fails the build
- Observable keys: `CodingKeys` of `case _<field> = "<field>"` rows keep synthesis for an `@Observable` class with wire names and no warning
- Snake case: `.convertToSnakeCase` writes `traceID` as `trace_id` and leaves `[String: V]` keys as written
- Chains: `-Xfrontend -warn-long-expression-type-checking-scopes <n>` under warnings as errors fails an expression past `<n>` type-check scopes, and flattened chains over `Result` and optionals state closure types
- Case paths: `[case:]` subscript on a `Result` with a tuple success type crashes IR generation with no `error:` line, and non-tuple successes pass
- Isolation: `swiftc -typecheck` passes region isolation and noncopyable move errors that `xcodebuild` reports, and only a build proves a pass

## [05]-[PATTERNS]

Swift code repeats patterns below, each a candidate the map confirms before any rebuild:

| [INDEX] | [PATTERN]              | [LOOK_FOR]                                                     | [REBUILD]                                     |
| :-----: | :--------------------- | :------------------------------------------------------------- | :-------------------------------------------- |
|  [01]   | Flag records           | `Bool` fields beside optionals one mode sets                   | Case per state, facts as its values           |
|  [02]   | Case accessors         | `isX` and `x: T?` per case, `if case` repeated                 | `@CasePathable`, `.is(\.x)`, `[case: \.x]`    |
|  [03]   | Hand-written coders    | Coder matching synthesis, raw value per key restating one rule | Synthesis, `CodingKeys` names, key strategy   |
|  [04]   | Memberwise copies      | `init` assigning each stored field of an `internal` struct     | Memberwise `init`, others in an extension     |
|  [05]   | Protocol per type      | Protocol with one conformer, `any P` field holding one type    | Concrete type, `some P<Assoc>` where generic  |
|  [06]   | Function namespaces    | Free functions taking a type first, caseless `enum` of statics | Members in an extension of the type           |
|  [07]   | Host tokens            | `let` renaming a host value, `Set<String>` of `kAX…` constants | Host constant, enum classifying once          |
|  [08]   | Manual synchronization | Class around a lock, `@unchecked Sendable`, queue sync         | `actor`, `Mutex`, `async let`, task group     |
|  [09]   | Untyped throws         | `throws`, `any Error`, or `try?` beside a module error type    | `throws(E)` over the module error             |
|  [10]   | Unread declarations    | Name spelled once, macro output no reader reads                | Candidate, removed where it restates a source |
|  [11]   | Name spellings         | `makeX` returning `Self`, `processOfSerial`, `accountId`       | `init`, one base name with labels, `ID`       |
|  [12]   | Nested statements      | `if let` in `if let`, `do` per host call, `switch` in `switch` | Condition list, `do throws(E)`, tuple arm     |

Rows hold under conditions below:
- Row [01] -> `Bool` a wire or host format states stays a field of its boundary type, and decodes into its case once
- Row [03] -> hand-written coders stay where stored types lack `Codable`, fields derive from host values, or other types decode from their container
- Row [03] -> wire shapes apart from synthesis (`_tag` fields) take a protocol whose default `encode(to:)` writes them, each reader rebuilt in one pass
- Row [03] -> key strategies hold where one coder serves every type of a wire, and shared coders keep per-key raw values
- Row [04] -> classes, actors, `package` structs another module constructs, and structs needing labels or defaults memberwise lacks keep their `init`
- Row [05] -> protocols stay where another module fills them, generic code constrains on them, or an extension serves every conformer
- Row [06] -> generic functions over closures (`race`, `withTimeout`, `combine`) stay free, as no type owns them
- Row [07] -> values the SDK headers lack (`"AXFrame"`) stay one constant, file-private where one file reads them
- Row [08] -> `Mutex` fields inside an actor stay where nonisolated host callbacks read them, with `withCheckedContinuation` at one callback boundary
- Row [10] -> declarations renaming a host value (`sectionsAttribute`), repeating another, or generated with no reader go, with readers moved
- Row [10] -> declarations stating their own fact stay, rebuilt to their source: wire case a host decodes, witness a host calls, planned capability
- Row [11] -> `make` a protocol requirement names (`makeIterator`, `makeAsyncIterator`, `makeNSView`) stays, as its host calls it by name
- Row [11] -> wire keys stay exact as `CodingKeys` raw values, and a host's own spelling stays in the call reading it

## [06]-[CHECK]

Checks run per pass, each command in its own background call, one Xcode build at a time, `<fix>` and `<check>` naming the repository's own fix and check commands and `<scheme>` the workspace scheme building every module:

```bash
<fix> <paths>
<check> <paths>
xcodebuild test -workspace <workspace> -scheme <scheme> -destination 'platform=macOS' -only-testing:<Target>[/<Suite>]
```

- Autofix: swiftlint fixes rewrite `catch let name` to `catch` and `Type.init(` to `Self.init(`, and each file is read again after `<fix>`
- Build: `<check>` builds `<scheme>` and each app reading the module in `xcodebuild`
- Log: build logs read at "The following build commands failed" and "Please submit a bug report", never at `error:` lines alone
- Stale: failed modules leave importers on a stale interface, and importer errors can be false until the first cause is fixed
- Suites: pass changing a suite or code under test -> test line naming its target, its other forms in `swift:testing`
- Scope: repository-wide checks (clone and unused-export scans) stay out of pass checks, as they report findings outside pass paths
- Nested roots: SwiftPM roots outside `<scheme>` build apart through `swift build --package-path <root>`
