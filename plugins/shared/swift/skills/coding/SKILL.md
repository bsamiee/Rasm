---
name: coding
description: "Use when writing or reviewing Swift, covering pure expression-oriented functions, algebraic types, collections, typed errors, concurrency, and streams"
---

# [SWIFT_CODING]

Swift 6.4 expression-oriented design with pure functions, algebraic value types, collections, and typed failures. Modules below supply domain primitives before custom code:

| [INDEX] | [DOMAIN]         | [MODULES]                                                                                  |
| :-----: | :--------------- | :----------------------------------------------------------------------------------------- |
|  [01]   | Language         | Standard library, Swift Concurrency, `Synchronization`, `Observation`                      |
|  [02]   | Collections      | `OrderedCollections`, `DequeModule`, `HeapModule`, `HashTreeCollections`, `BitCollections` |
|  [03]   | Identifiers      | `Tagged`, `IdentifiedCollections`                                                          |
|  [04]   | Algorithms       | `Algorithms`, `AsyncAlgorithms`                                                            |
|  [05]   | Enum cases       | `CasePaths` declaring `@CasePathable`, `CasePathsCore` for path readers                    |
|  [06]   | Files, processes | `System`, `Subprocess`, `Network`                                                          |
|  [07]   | Settings         | `Configuration`, `ServiceLifecycle`, `UnixSignals`                                         |
|  [08]   | Observability    | `Logging`, `Metrics`, `Tracing`, `Instrumentation`, `OTel`, `OTelSemanticConventions`      |
|  [09]   | Macros, CLI      | `SwiftSyntaxMacros`, `Sparkle`, `ArgumentParser`                                           |

[REFERENCES]:
- [01]-[OWNERSHIP](references/ownership.md): `~Copyable`/`~Escapable` lifetimes, `Span`/`OutputSpan`, `borrow`/`mutate`, `Mach.Port`, `@safe`
- [02]-[CONCURRENCY](references/concurrency.md): Isolation selection, `actor`, `Mutex`, `withTaskGroup`, custom executors, shields, continuations
- [03]-[STREAMS](references/streams.md): `AsyncSequence` primitives, `Observations`, `AsyncChannel`, `AsyncAlgorithms`, replay multicast, fan-in
- [04]-[MACROS](references/macros.md): `SwiftSyntaxMacros` roles, compile-time error formatters, flat-tagged coding macros, `SwiftDiagnostics`
- [05]-[BOUNDARIES](references/boundaries.md): Extensible coding, `FileDescriptor` locks, `Subprocess` and `kqueue`, `Configuration`, `OTel`
- [06]-[INTEROPERABILITY](references/interoperability.md): Swift C++26 bridging, `@objc @implementation`, `@c`, `CFGetTypeID`, `audit_token_t`

Use `swift:testing` for suites and benchmarks. Use `swift:debugging` for LLDB and Instruments.

## [01]-[FUNCTIONS]

Functions take `Date`, `Locale`, `some Clock<Duration>`, and `inout some RandomNumberGenerator` as parameters a composition boundary fills, so equal arguments return equal results.

### [01.1]-[GENERICS_PACKS_AND_BUILDERS]

Primary associated types constrain a protocol in place (`some Store<Item>`), packs project one value into many, and a result builder generic over its element types each statement:

```swift
protocol Store<Item> {
    associatedtype Item: Sendable
    associatedtype Failure: Error
    func fetchAll() async throws(Failure) -> [Item]
}

func gather<Root, each Value>(_ roots: [Root], _ paths: repeat KeyPath<Root, [each Value]>) -> (repeat [each Value]) {
    (repeat roots.flatMap { $0[keyPath: each paths] })
}

@resultBuilder
enum ListBuilder<Element> {
    static func buildExpression(_ element: Element) -> [Element] { [element] }
    static func buildPartialBlock(first: [Element]) -> [Element] { first }
    static func buildPartialBlock(accumulated: [Element], next: [Element]) -> [Element] { accumulated + next }
    static func buildOptional(_ elements: [Element]?) -> [Element] { elements ?? [] }
    static func buildEither(first: [Element]) -> [Element] { first }
    static func buildEither(second: [Element]) -> [Element] { second }
    static func buildArray(_ groups: [[Element]]) -> [Element] { groups.flatMap(\.self) }
}

extension Array {
    init(@ListBuilder<Element> _ build: () -> Self) { self = build() }
}
```

- `buildExpression` over the builder's own `Element` types implicit members (`.hide(id)`), which a `buildPartialBlock` generic over `First` refuses
- `buildOptional` takes an `if`, `buildEither` an `if`-`else` or `switch`, and `buildArray` a `for`
- `for value in repeat each pack` allows `break`, `return`, and a typed `throw`, and packs sharing an expansion (`(each A, each B)`) take one length
- `async` closures taking a parameter pack crash the compiler under `NonisolatedNonsendingByDefault`; take the pack as one tuple parameter
- Closure literals over a generic pack tuple (`Job { values in body(values) }`) crash it too; pass the function value (`Job(run: body)`)

### [01.2]-[VISIBILITY_AND_IMPORTS]

Under `InternalImportsByDefault`, imports default to `internal` and `public import` serves modules a public signature names, and under `MemberImportVisibility` a file imports every module with members it calls.

## [02]-[EXPRESSIONS]

Expression chains cost type checking by the overloads each operator tries, and grouping members differ in the conflicts and order they keep:
- Operators passed by name (`reduce(0, +)`) open the most type-check scopes, `{ $0 + $1 }` fewer, and closures with typed parameters fewest
- Imports adding operator overloads (`Foundation`, `SwiftUI`) raise the scope count of every operator passed by name
- `keyed(by:resolvingConflictsWith:)` picks between elements sharing a key, and `OrderedDictionary(grouping:by:)` keeps keys in first-seen order
- `permutations(ofCount:)` yields every ordering of a selection, `combinations(ofCount:)` one, and `interspersed(with:)` separates elements lazily

## [03]-[TYPES]

### [03.1]-[ALGEBRAIC_VALUES]

Package and generic types trap, crash, or refuse where their signatures show no limit:
- `IdentifiedArray(uniqueElements:)` traps on a repeated ID, `init(_:uniquingIDsWith:)` merges it, and decoding one throws `DecodingError`
- `IdentifiedArray.append(_:)` ignores an element with a known ID, `updateOrAppend(_:)` replaces it, and changing an ID through `[id:]` traps
- `[case: \.success]` on a `Result` with a tuple `Success` crashes debug builds in code generation, which editors never run; use a struct or `switch`
- `InlineArray` has no `==` and no `Sequence` members (`map`), so `for`-`in` and `indices.map { array[$0] }` read it
- Value generic parameters take `Int` alone, and a type position refuses arithmetic (`[rows * columns of T]` fails to parse)

### [03.2]-[COLLECTIONS]

Select collections by access pattern, reserving `UniqueBox`, `UniqueArray`, `Span`, and `~Escapable` details for `references/ownership.md`:

| [INDEX] | [ACCESS_PATTERN]                        | [COLLECTION]                         |
| :-----: | :-------------------------------------- | :----------------------------------- |
|  [01]   | Ordered sequence, contiguous storage    | `Array`, `UniqueArray` (`~Copyable`) |
|  [02]   | Fixed compile-time size, zero heap      | `InlineArray<N, T>` (`[N of T]`)     |
|  [03]   | Keyed lookup preserving insertion order | `OrderedDictionary`, `OrderedSet`    |
|  [04]   | Fast hash lookup or membership          | `Dictionary`, `Set`                  |
|  [05]   | Double-ended queue                      | `Deque`                              |
|  [06]   | Min/max extraction, best-first walks    | `Heap`                               |
|  [07]   | Persistent structural sharing           | `TreeDictionary`, `TreeSet`          |
|  [08]   | Dense small non-negative integers       | `BitSet` (`BitCollections`)          |

### [03.3]-[QUERIES]

Use typed `RegexBuilder` expressions for structured parsing and `#Predicate` for type-checked filtering:

```swift
func parseVersionTag(_ input: String) -> (major: Int, minor: Int)? {
    let pattern = Regex { "v"; TryCapture { OneOrMore(.digit) } transform: { Int($0) }; "."; TryCapture { OneOrMore(.digit) } transform: { Int($0) } }
    return input.wholeMatch(of: pattern).map { ($0.output.1, $0.output.2) }
}
```

- `#Predicate<MetricSample> { $0.valid && $0.value > threshold }` keeps query filters compiler-checked across stores and collections
- `RegexBuilder` composes `Capture`, `TryCapture`, and `ChoiceOf` without brittle string escaping or runtime regex compilation traps

## [04]-[ERRORS]

Functions throw a host error as `E` (`throws(Errno)`, `throws(DecodingError)`) where it states the whole failure, and a struct joining a locus to a `@CasePathable` reason where callers branch on reasons or need the subject. Exhaustive `switch` expressions or a macro (`references/macros.md`) write its text in place of `Mirror(reflecting:)`, and `LocalizedError` and `CustomNSError` bridge it to `NSError`:

```swift
@CasePathable enum DocumentReason: Equatable, Sendable {
    case unreadable(Errno), truncated(expected: Int, actual: Int), invalidHeader
}

struct DocumentError: Error, LocalizedError, CustomNSError, Equatable, Sendable {
    let subject: String, reason: DocumentReason
    var errorDescription: String? {
        let detail = switch reason {
            case .unreadable(let code): "unreadable (\(code.localizedDescription))"
            case .truncated(let expected, let actual): "truncated (expected \(expected), got \(actual))"
            case .invalidHeader: "invalid header"
        }
        return "\(subject) \(detail)"
    }
    var errorUserInfo: [String: Any] {
        switch reason { case .unreadable(let code): [NSUnderlyingErrorKey: code as NSError]; case .truncated, .invalidHeader: [:] }
    }
}
```

- Members declared `rethrows` (`sorted(by:)`, `contains(where:)`, `allSatisfy(_:)`, `min(by:)`, `removeAll(where:)`) widen `E` to `any Error`
- `catch let code as Errno` over an untyped body compiles under `throws(E)` only beside a final `catch` for every other error
- Library functions throw without logging, as the caller handling a failure logs it once
