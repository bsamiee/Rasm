# [SWIFT]

Use the package or workspace that builds the Swift target. A nested package can resolve its own dependencies and use a separate build folder.

## [01]-[SKILLS]

| [INDEX] | [TARGET]          | [SKILLS]                      | [CONDITION]                                                  |
| :-----: | :---------------- | :---------------------------- | :----------------------------------------------------------- |
|  [01]   | Any Swift         | `swift:swift-coding`                | Every target, whatever it imports                            |
|  [02]   | Tests             | `swift:swift-testing`, `code:test`  | Test target, or pass changing one                            |
|  [03]   | SDK or SPI member | `tool:inspect`, `search:code` | Framework imports, module maps, or undocumented host members |

## [02]-[SOURCES]

Follow `Package.swift` products and targets to the pins in `Package.resolved`. Read the declarations for the selected SDK and checkout, including relevant DocC topics. A dependency's version range leaves the selected revision open.

- Interfaces: compare the Clang interface, submodules, and Swift overlays. A `.swiftinterface` can expose members absent from synthesis
- SPI: compare the module map and umbrella header with the actual exports of the linked framework
- Availability: use a symbol graph for the matching build, target, module maps, and access level. A stale graph describes the previous interface
- Package products: read the checkout's sources for a module the selected scheme has yet to build. Adopt its product through the consuming target

## [03]-[MAPPING]

Trace callers through SourceKit and the target dependency graph, including `@testable import`. Compare public and package signatures with the access their consumers require.

- Synthesis: coding keys, raw values, property wrapper storage, macro output, and protocol witnesses can have readers absent from a text search
- Graphs: a graph can omit a refining protocol or a private source location. Read the declaration and conformances before narrowing access
- Names: Swift allows a type and value to share a word. Follow their roles through initializers, labels, and call sites
- Syntax: read the source behind incomplete outline nodes. Declaration nesting and the decisions inside an expression measure different things

## [04]-[MECHANISMS]

Swift states a concept once through its type: synthesis and attached macros write members a declaration implies, enums hold exclusive states, extensions attach operations to the type they act on, and access levels narrow each name to its readers. Upcoming features and settings of `Package.swift` decide which forms compile: `ExistentialAny` requires `any` on every existential, `InternalImportsByDefault` keeps imports internal, `MemberImportVisibility` resolves members only through modules the file imports, and `defaultIsolation(MainActor.self)` puts an app module on the main actor. Most reductions delete a member the compiler or a macro writes, or move a free function onto its type.

[NAMES]:
- Initializers: `init` overloads, failable `init?`, and `init(_:) throws(E)` replace builders returning `Self`, as each type is its own constructor
- Labels: argument labels state each parameter's role (`events(of:)`, `events(of:eventMask:)`), and base names join no preposition or noun
- Nested types: parts of a type nest under it (`Download.Phase`, `Cart.Line`), and one exported name holds them
- Implicit members: static members and cases read as `.name` where the type is known, and types need no global constant beside them

[SYNTHESIS]:
- Memberwise: structs take an `init` over stored fields at `internal` or narrower, and an `init` in an extension keeps it
- Limits: preserve construction and decoding rules in the field's type or initializer. Synthesis alone can accept values a custom decoder rejected
- Failures: once an error loses its wrapping, each `as? DecodingError` still compiles and misses it, so the boundary maps every failure there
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
- Chains: a type-checking limit can expose an ambiguous intermediate expression. State its type where inference loses the relation
- Isolation: region isolation and noncopyable move failures can surface during the full build after type checking succeeds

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
- Row [10] -> remove redundant names while preserving wire cases, host witnesses, generated contracts, and public capabilities
- Row [11] -> `make` a protocol requirement names (`makeIterator`, `makeAsyncIterator`, `makeNSView`) stays, as its host calls it by name
- Row [11] -> wire keys stay exact as `CodingKeys` raw values, and a host's own spelling stays in the call reading it

## [06]-[TOOLS]

Failed modules can leave importers reading a stale interface. Trace downstream failures back to the producer, including compiler crashes without an ordinary diagnostic. Review automated edits to initializer calls and catch bindings for changes in meaning.
