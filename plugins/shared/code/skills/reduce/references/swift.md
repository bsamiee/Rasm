# [SWIFT]

Swift targets hold `.swift` files of root `Package.swift` modules, which `xcodebuild` builds through workspace `<workspace>`, and of nested SwiftPM roots. Placeholders: `<Module>` names a target as `Package.swift` prints it, `<package>` its checkout folder, `<paths>` files each pass edits, `<dir>` session scratch folder, `<roots>` folders holding Swift code, `<maps>` folder of the repository's module maps over private frameworks, `<SPI>` module one of them declares, `<config>` the folder holding the repository's checker configuration, `$D` this checkout's Xcode build folder, `$B` its built products, `$MM` module map arguments a built module's symbol graph reads, and `sg <Module> <level>` writes one module's symbol graph at one access level to `<dir>/sg/<Module>/`, with a row per symbol (path, kind, level, first doc line) in `<dir>/sg/<Module>.tsv`:

```bash
D=${ rg -l -a -F "$PWD/<workspace><" ~/Library/Developer/Xcode/DerivedData/*/info.plist;} && D=${D%/*} && B=$D/Build/Products/Debug
S=${ xcrun --show-sdk-path;} && T=${ uname -m;}-apple-macos${ xcrun --show-sdk-version;}
MM=${ fd -e modulemap . "$D/SourcePackages/checkouts" <maps> "$D/Build/Intermediates.noindex/GeneratedModuleMaps" | sed 's/^/-Xcc -fmodule-map-file=/';}
sg() { mkdir -p "<dir>/sg/$1" && xcrun swift-symbolgraph-extract -module-name "$1" -target "$T" -sdk "$S" \
    -I "$B" -F "$B" $MM -minimum-access-level "$2" -skip-synthesized-members -output-dir "<dir>/sg/$1" &&
    jq -r '.symbols[] | [(.pathComponents | join(".")), .kind.identifier, .accessLevel, (.docComment.lines[0].text // "")] | @tsv' "<dir>/sg/$1"/*.symbols.json > "<dir>/sg/$1.tsv"; }
export -f sg && export B MM S T
```

Nested SwiftPM roots build apart, and targets of root folder `<root>` run `swift build --package-path <root> --scratch-path <dir>/spm/<root>`, then `B=<dir>/spm/<root>/out/Products/Debug MM= sg <Module> <level>`, as `--show-bin-path` leaves a swift-driver temporary folder behind each call.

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
9. Observability: `Logging`, `Tracing`, `Instrumentation`, `OTel`, and `OTelSemanticConventions`
10. Updates: `Sparkle`, binary framework the extractor reads from `$B`
11. Command lines: `ArgumentParser` for command-line targets, from the build holding it
12. SDK: `Foundation`, `AppKit`, `Darwin`, and each further framework the target imports
13. SPI: umbrella header of each module map under `<maps>` read whole, its Swift view, then exports of the framework it links
14. Workspace: modules `<Module>` depends on with their folders from `Package.swift`, each read whole and at its `package` level
15. Candidates: dependencies, pin products, SDK frameworks, Swift modules, and SPI listed whole, each module doing a target job read deeply and added

```bash
xcodebuild -version && swift --version && xcrun --show-sdk-version && jq -r --argjson w 8 '.pins[] | "\(.identity)\t\(.state.version // .state.revision[:$w])"' Package.resolved
fd -d 2 -i '^(agents\.md|llms.*\.txt)$' "$D/SourcePackages/checkouts/<package>"; rg -l --no-ignore '^# ``<Module>``' "$D/SourcePackages/checkouts/<package>" -g '*.md' | xargs rg -n '^#{2,3} '
parallel --halt now,fail=1 sg {} public ::: Swift _Concurrency _StringProcessing RegexBuilder Synchronization Observation
parallel --halt now,fail=1 sg {} public ::: OrderedCollections DequeModule
rg -n '\bpublic (\w+ )*(func|var|let|init|subscript|struct|enum|class|protocol|typealias|case)\b' "$D/SourcePackages/checkouts/swift-collections/Sources/<Module>"
sg AsyncAlgorithms public
parallel --halt now,fail=1 sg {} public ::: CasePaths CasePathsCore
parallel --halt now,fail=1 sg {} public ::: System Subprocess
parallel --halt now,fail=1 sg {} public ::: Configuration ServiceLifecycle UnixSignals
parallel --halt now,fail=1 sg {} public ::: Logging Tracing Instrumentation OTel OTelSemanticConventions
sg Sparkle public
swift build --package-path <root> --scratch-path <dir>/spm/<root> && B=<dir>/spm/<root>/out/Products/Debug MM= sg ArgumentParser public
parallel --halt now,fail=1 sg {} public ::: Foundation AppKit Darwin
xcrun swift-synthesize-interface -module-name <SPI> -sdk "$S" -target "$T" -I <maps>
F=${ rg -oN 'link framework "(\w+)"' -r '$1' <maps>/module.modulemap;} && dyld_info -exports "/System/Library/PrivateFrameworks/$F.framework/$F"
swift package --scratch-path <dir>/spm dump-package > <dir>/package.json && jq -r --arg m '<Module>' 'INDEX(.targets[]; .name) as $t
    | $t[$m].dependencies[] | $t[(.byName // .target // .product)[0]] | values | "\(.name)\t\(.path // "Sources/\(.name)")"' <dir>/package.json
sed -n '/^    dependencies: \[/,/^    \]/p' Package.swift
Pin.products() { swift package --package-path "$D/SourcePackages/checkouts/$2" --scratch-path <dir>/spm dump-package |
    jq -r --arg p "$2" '.products[] | "\($p)\t\(.name)\t\(.targets | join(","))"'; }
mapfile -t -C Pin.products -c 1 pins < <(jq -r '.pins[].identity' Package.resolved)
ls "$S/System/Library/Frameworks" "$S/usr/lib/swift" "${ xcrun --show-sdk-platform-path;}/Developer/Library/Frameworks" <maps>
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
sg <Module> private && jq -nrR '[inputs / "\t"] | group_by(.[2])[] | "\(.[0][2])\t\(length)\ttop \(map(select(.[0] | contains(".") | not)) | length)"' <dir>/sg/<Module>.tsv
P=${ jq -r --arg m '<Module>' '.targets[] | select(.name == $m) | .path // "Sources/\($m)"' <dir>/package.json;} && jq -nr --arg r "file://$PWD/" \
    --rawfile w <(rg -ow --no-filename -g '*.swift' -g "!$P/**" '[A-Za-z_]\w*' <roots> | sort -u) 'INDEX($w | splits("\n"); .) as $seen | inputs | .symbols[]
    | select(.accessLevel == "package" and .location != null and ($seen[.pathComponents[-1] | sub("\\(.*"; "")] | not))
    | "\(.pathComponents | join("."))\t\(.location.uri | ltrimstr($r)):\(.location.position.line + 1)"' <dir>/sg/<Module>/*.symbols.json
jq -nr --rawfile c <(rg -ow --no-filename -g '*.swift' '[A-Za-z_]\w*' <roots> | sort | uniq -c) 'INDEX($c | splits("\n") | capture("^ *1 (?<w>.+)$").w; .) as $once
    | [inputs | .symbols[] | select(.accessLevel != "public" and (.kind.identifier | test("init|subscript|deinit|op$") | not))
    | (.pathComponents[-1] | sub("\\(.*"; "")) as $n | select($once[$n]) | [$n, .accessLevel, (.pathComponents | join("."))] | @tsv] | unique[]' <dir>/sg/<Module>/*.symbols.json
mapfile -t files < <(git ls-files <roots> | rg '\.swift$')
Proto.count() { printf '%s\t%s\n' "${ rg -c --no-filename "^\s*(\w+ )*(struct|enum|class|actor|extension) [\w.]+(<[^>]*>)?:[^{]*\b$2\b" -g '*.swift' <roots> | jq -n 'add(0, inputs)';}" "$2"; }
mapfile -t -C Proto.count -c 1 protocols < <(ast-grep outline "${files[@]}" --items structure --json=stream | jq -r '.items[] | select(.symbolType == "interface") | .name' | sort -u) | sort -n
rg -n '^(\w+ )*let \w+|^\s+(@\w+ )*(\w+ )*static let \w+' <paths>
ast-grep outline <paths> --items structure --view expanded --json=stream | jq -nr '[inputs | select(.path | endswith(".swift")) | .items[] | select(.isImport | not)
    | .name, (.members[]?.name | sub("^.*\\."; ""))] | unique | group_by(sub("^(make|create|build|new|run|to|from|get|with)(?=[A-Z])"; "") | ascii_downcase | sub("(of|for|with|from|s|es)$"; ""))[]
    | select(map((.[:1] | ascii_downcase) + .[1:] | sub("s$"; "")) | unique | length > 1) | join(" ")'
rg -l '@testable import <Module>\b' <roots>
jq -r --arg m '<Module>' '.targets[] | select(any(.dependencies[]; (.byName // .target // .product)[0] == $m)) | .name' <dir>/package.json
rg -nw '<name>' .
jscpd --config <config>/jscpd.json --similarity 0.6 --min-nodes 60 --format swift --reporters json --output <dir>/jscpd <roots>;
    jq -r --arg t "$PWD/<target>/" '[.duplicates[] | select(any(.firstFile.name, .secondFile.name; startswith($t)))] | sort_by(-(.lines * .similarity))[]
    | "\(.lines)\t\(.similarity)\t\(.firstFile.name):\(.firstFile.start)\t\(.secondFile.name):\(.secondFile.start)"' <dir>/jscpd/jscpd-report.json
xcrun swiftc -dump-parse -swift-version 6 <paths> 2>&1 | jq -nRr 'reduce (inputs | {l: ., i: (match("^ *").length)}) as {$l, $i} ({b: [], d: [], e: false, x: {}};
    (.b, .d) |= map(select(.i < $i))
    | select($l | test("^ *\\((func|constructor|accessor)_decl ")) |= (.d += [{$i, f: (first($l | match("\"[^\"]*\"|for=\"[^\"]*\"").string) // "")}])
    | select($l | test("^ *\\(closure_expr .*single_expression")) |= (.e = true)
    | select($l | test("^ *\\((if|guard|for_each|while|repeat_while|switch|do|do_catch)_stmt ")) |= (.b = .b[:-1] + (.b[-1:] | map(.w = true)))
    | select($l | test("^ *\\(brace_stmt ")) |= (.b += [{$i, w: (.e | not)}] | .e = false
        | ([.b[] | select(.w)] | length - 1) as $t | (first($l | capture("range=\\[(?<r>[^:]+:[0-9]+)").r) // null) as $r
        | "\(.d[-1].f // "")\t\($r // "" | sub(":[0-9]+$"; ""))" as $k
        | select($r and $t > 1 and $t > (.x[$k].t // 0)) |= (.x[$k] = {$t, $r})))
    | .x | to_entries[] | "\(.value.t)\t\(.value.r)\t\(.key | split("\t")[0])"' | sort -rn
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
- Clones: jscpd exits with the configuration's `exitCode` when a pair prints, and the ranking reads its report regardless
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
- Default isolation: `defaultIsolation(MainActor.self)` modules run declarations on the main actor, and `nonisolated` on a type covers its members
- Ownership: structs and enums copy, classes hold identity alone, `~Copyable` holds a single-owner handle, `sending` moves a value across regions

[TYPES]:
- Generics: `some P<Assoc>` for one concrete type per call or result, `any P<Assoc>` for mixed values, parameter packs for many distinct types
- Key paths: act as functions (`map(\.name)`), `KeyPathComparator` states a sort, and a `WritableKeyPath` parameter replaces a setter per field
- Wrappers: `@propertyWrapper` types and accessor macros state one get and set pair for every property using them, and `$name` reads its projection
- Builders: `@resultBuilder` types (`ViewBuilder`) state a declarative tree in builder blocks, in place of arrays built by hand

Host rules apply where the compiler checks code:
- Coders: hand-written `init(from:)` keeps synthesized `encode(to:)` over the same `CodingKeys`, and a hand-written encoder matching it goes alone
- Enums: synthesized `Codable` writes `{"<case>": {"<label>": ..., "_1": ...}}` and `{"<case>": {}}`, a shape apart from a `_tag` field form
- Observable: synthesized `Codable` of an `@Observable` class writes `_<field>` keys, and its warning on `_$observationRegistrar` fails the build
- Observable keys: `CodingKeys` of `case _<field> = "<field>"` rows keep synthesis for an `@Observable` class with wire names and no warning
- Snake case: `.convertToSnakeCase` writes `traceID` as `trace_id` and leaves `[String: V]` keys as written
- Chains: `-Xfrontend -warn-long-expression-type-checking-scopes <n>` under warnings as errors fails an expression past `<n>` type-check scopes
- Flattened chains over `Result` and optionals state closure types
- Case paths: `[case:]` subscript on a `Result` with a tuple success type crashes IR generation with no `error:` line, and non-tuple successes pass
- Isolation: `swiftc -typecheck` passes region isolation and noncopyable move errors that `xcodebuild` reports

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
- Row [03] -> wire shapes apart from synthesis (`_tag` fields) take a protocol with a default `encode(to:)`, each reader rebuilt in one pass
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

## [06]-[TOOLS]

Tool behavior passes meet:
- Autofix: swiftlint fixes rewrite `catch let name` to `catch` and `Type.init(` to `Self.init(`
- Log: build logs read at "The following build commands failed" and "Please submit a bug report", never at `error:` lines alone
- Stale: failed modules leave importers on a stale interface, and importer errors can be false until the first cause is fixed
- Nested roots: SwiftPM roots outside the workspace scheme build apart through `swift build --package-path <root> --scratch-path <dir>/spm/<root>`
