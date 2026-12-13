using Microsoft.CodeAnalysis;
using static Taraz.Analyzers.RulePages;

namespace Taraz.Analyzers;

// --- [CONSTANTS] -----------------------------------------------------------------------

internal static class Categories {
    internal const string LanguageExt = "Code.LanguageExt";

    internal const string Thinktecture = "Code.Thinktecture";

    internal const string Mapperly = "Code.Mapperly";

    internal const string CSharp = "Code.CSharp";
}

// --- [MODELS] --------------------------------------------------------------------------

internal static class Descriptors {
    // --- [CODE]

    internal static readonly DiagnosticDescriptor s_resultLift = new(
        "TRZ1001",
        "Explicit result lift, write the value",
        "`{0}` restates implicit conversion of `{1}` to `{2}`, write `{1}`",
        Categories.LanguageExt,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Implicit conversions replace `Fin`, `Either`, `Validation`, or `Try` factory calls, case constructions, and arm casts when overloads and arm types hold.",
        Link());

    internal static readonly DiagnosticDescriptor s_errorTypeTest = new(
        "TRZ1003",
        "Type test on `Error`, call `IsType` or `Filter`",
        "`{0}` misses errors inside `ManyErrors`, call `{1}.IsType<{2}>()` or bind fields through `{1}.Filter<{2}>().Head is {2} <name>`",
        Categories.LanguageExt,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Classify `Error` values able to hold `ManyErrors` with `IsType` or `Filter` over casts, type tests, switch arms, or `GetType()`, one call per case type `E` where `GetType()` reads no type.",
        Link());

    internal static readonly DiagnosticDescriptor s_validationRoundTrip = new(
        "TRZ1004",
        "`Fin` round trip through `Validation`, delete both conversions",
        "`{0}` round-trips `Fin` through `Validation`, delete each `{1}()` and the closing `{2}()`",
        Categories.LanguageExt,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Compose `Fin` operands as `Fin` over a parameterless `Validation` round trip, direct or through `Apply`, `Traverse`, or `TraverseM`.",
        Link());

    internal static readonly DiagnosticDescriptor s_seqSpread = new(
        "TRZ1005",
        "`Seq` accumulator copied per step, call `Add`",
        "`{0}` copies `{1}` on every step, write `{1}.Add({2})`",
        Categories.LanguageExt,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "`Seq` fold accumulators and loop locals append through `Add` in place of `[.. <seq>, <item>]`.",
        Link());

    internal static readonly DiagnosticDescriptor s_redundantNarrowing = new(
        "TRZ1007",
        "Redundant `As` or downcast operator, delete the narrowing",
        "`{0}` narrows `{1}` to itself, write `{2}`",
        Categories.LanguageExt,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Delete `As()`, unary `+`, and `>> lower` narrowings of a `K<F, A>` conversion returning the converted value's type.",
        Link());

    internal static readonly DiagnosticDescriptor s_optionHandlerPassed = new(
        "TRZ1008",
        "`Match` passing one case through, call the one-handler member",
        "`{0}` returns `{1}` value unchanged, write `{2}`",
        Categories.LanguageExt,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Call a member taking the non-identity handler alone with `Match` result type over `Match` with an identity handler.",
        Link());

    internal static readonly DiagnosticDescriptor s_optionHandlerNullable = new(
        "TRZ1009",
        "`Option` to nullable outside its conversion member, call `ValueUnsafe` or `ToNullable` by element kind",
        "`Option` value `{0}` reaches a nullable outside its conversion member, write `{1}`",
        Categories.LanguageExt,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "An identity `Match`, `Case` cast, or presence test can restate `ValueUnsafe` for a reference element or `ToNullable` for a value element.",
        Link());

    internal static readonly DiagnosticDescriptor s_liftedContinuation = new(
        "TRZ1011",
        "`IO.lift` thunk, `IO.pure` value, or `Pure` value lifting what is already evaluated, write the value",
        "`{1}` lifts what `{0}` already evaluates, write `{2}`",
        Categories.LanguageExt,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "An `IO` continuation that only projects a value uses `Map` or a query `let`. A continuation lifting an unchanged `Fin` or `Either` binding can lift the value directly. A standalone thunk keeps its failure deferred.",
        Link());

    internal static readonly DiagnosticDescriptor s_mapFlatten = new(
        "TRZ1012",
        "`Map` then `Flatten`, call `Bind`",
        "`{0}` spells `Bind` as `Map` then `Flatten`, call `Bind` with a lambda return type over untyped parameters (`Fin<T> (x) => …`)",
        Categories.LanguageExt,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "LanguageExt `Map` over a one-parameter function followed by `Flatten` restates `Bind`, a lambda return type over untyped parameters binds the continuation once against the `Bind` overloads.",
        Link());

    internal static readonly DiagnosticDescriptor s_catchPredicate = new(
        "TRZ1013",
        "`Catch` predicate bypassed by an evaluated failure, apply it through `@catch`",
        "`Catch` ignores its predicate for an evaluated failure, use `| @catch(...)`",
        Categories.LanguageExt,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "`IO` failure cases bypass the predicate passed to `Catch`, the catch operator applies the predicate before invoking recovery.",
        Link());

    internal static readonly DiagnosticDescriptor s_atomUnderLock = new(
        "TRZ1015",
        "Atom written under a lock on an unshared gate",
        "`{0}` uses a lock on an unshared gate, remove the lock and keep the atom update",
        Categories.LanguageExt,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Atom updates under a lock or monitor on a fresh gate used only by that acquisition and release gain no synchronization.",
        Link());

    internal static readonly DiagnosticDescriptor s_errorMessageMatch = new(
        "TRZ1017",
        "Failure classified by message text, classify by type or code",
        "`{0}` is classified by its message text, classify it through `IsType<E>()`, `HasException<E>()`, or an `is` pattern, `HasCode(ErrorCodes.<code>)` for a LanguageExt failure",
        Categories.LanguageExt,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Comparisons, pattern tests, and string searches over the `Message` or `ToString()` text of an `Error` or `Exception` break when the text changes, a type or code test reads what the failure is.",
        Link());

    internal static readonly DiagnosticDescriptor s_errorMessageTemplate = new(
        "TRZ1018",
        "Error message holds an unfilled placeholder, interpolate the value",
        "Error message `{0}` holds a `{{Name}}` placeholder nothing fills, write an interpolated string `$\"...\"`, inside `string.Create(CultureInfo.InvariantCulture, $\"...\")` where a number formats",
        Categories.LanguageExt,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "`Error.New`, `Expected`, `Exceptional`, and records deriving from them pass their message through unformatted, so a literal `{Name}` placeholder reaches the reader as written.",
        Link());

    internal static readonly DiagnosticDescriptor s_finInEffect = new(
        "TRZ1019",
        "Result value inside an effect, fail through the effect",
        "`{0}` holds failure in a result value beside the effect failure channel, return `IO<A>` or `Eff<RT, A>`, lift `Fin` or `Either` through `IO.lift` and `Validation` or `Try` through `ToFin`, and leave `FinT<IO>` `Apply` and `Traverse`, which run effects concurrently and join errors, through `.Run().As().Bind(IO.lift)`",
        Categories.LanguageExt,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "`IO<Fin<A>>`, `Eff<RT, Validation<E, A>>`, and their `K` forms carry 2 failure channels, so callers test the inner result beside the failure the effect already raises.",
        Link());

    internal static readonly DiagnosticDescriptor s_optionalFailureField = new(
        "TRZ1020",
        "Stored flag repeats the failure outcome",
        "`{0}` and `{1}` store one outcome twice, store a `Fin<T>` or a union with one case per result state",
        Categories.LanguageExt,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Store one result when a Boolean member copies another member's result case or decides whether it holds an error, and both members are fixed at initialization.",
        Link());

    internal static readonly DiagnosticDescriptor s_preludeShadow = new(
        "TRZ1021",
        "Declaration hides a `Prelude` member, rename it",
        "`{0}` hides `Prelude.{0}`, rename the declaration after what its value holds",
        Categories.LanguageExt,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Rename locals, parameters, range variables, and properties that hide an imported `LanguageExt.Prelude` member. Properties implementing an interface or overriding a base member keep their contract names.",
        Link());

    internal static readonly DiagnosticDescriptor s_readThenSwap = new(
        "TRZ1022",
        "Atom read before a separate write, read inside one transition",
        "`{2}` on `{0}` depends on the separate read `{1}`, derive the update inside one `Swap`, `SwapKey`, or `atomicIO` transaction",
        Categories.LanguageExt,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "An update based on a separate read of the same atom can overwrite changes between the read and the update.",
        Link());

    internal static readonly DiagnosticDescriptor s_thrownFailureInLift = new(
        "TRZ1023",
        "Fallible value unwrapped where its failure can be returned, bind it",
        "`{0}` throws a failure its function can return as `{1}`, return `{2}` or bind it through `from <x> in {2}` or `Bind`",
        Categories.LanguageExt,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Unwraps that throw on failure (`ThrowIfFail`, `Run`, `RunUnsafe`, `IfFail` with a throwing handler) of a `Fallible` carrier, inside a function returning a result or effect, or inside a thunk whose consumer has an overload taking a function returning the carrier (`IO.lift`, `Try.lift`), turn an expected failure into an exception caught as `Exceptional`.",
        Link());

    internal static readonly DiagnosticDescriptor s_triedDispose = new(
        "TRZ1024",
        "Release run through `Try`, acquire through `use`",
        "`{0}` releases `{1}` through `Try`, acquire through `use` and release at the owning `Bracket`, `Finally(IO.lift(<release>))` for a release holding no handle",
        Categories.LanguageExt,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "`Try.lift(<dispose>).Run()` discards the release failure and runs the release wherever the call sits, where `use` ties the release to the effect owning the resource.",
        Link());

    internal static readonly DiagnosticDescriptor s_skippedFinalizer = new(
        "TRZ1025",
        "Evaluated IO failure skips its finalizer",
        "`Finally` skips this evaluated failure. Register the cleanup with `use` in the owning `Bracket`, or defer the failing operation before attaching the finalizer.",
        Categories.LanguageExt,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "`IO.fail` and a direct lift of a failed `Fin` or `Either` create evaluated failures. `Map`, `Bind`, and other operations can forward that failure without registering a finalizer.",
        Link());

    internal static readonly DiagnosticDescriptor s_closedCatchAll = new(
        "TRZ1101",
        "Catch-all arm or conditional dispatch over a smart enum or union, call generated `Switch`",
        "{0} over `{1}` hides unhandled cases, call generated `{2}`",
        Categories.Thinktecture,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "A switch naming a Thinktecture case or a conditional dispatch selecting different cases of the same bound value can use generated `Switch` to make coverage explicit.",
        Link());

    internal static readonly DiagnosticDescriptor s_throwingFactory = new(
        "TRZ1104",
        "Throwing factory on caller data, return `Fin` through `Validate`",
        "`{0}` throws on {1}, {2}",
        Categories.Thinktecture,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Generated `Create` on validating value objects takes no caller data outside static initializers, and `ValidateFactoryArguments` holds no `throw`, exception throw helper, throwing `Create`, `Get`, or `Parse`, or explicit conversion from a key.",
        Link());

    internal static readonly DiagnosticDescriptor s_oneSidedBound = new(
        "TRZ1107",
        "Validation bounds a floating value from one side, add the other side or a finiteness test",
        "`{0}` is bounded from one side alone in `ValidateFactoryArguments`, so an infinity passes, add `{1}.IsFinite({0})` or a bound on the other side",
        Categories.Thinktecture,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Relational tests on a floating value hold for the infinity past their open side, a validated value takes a bound on each side or a finiteness test.",
        Link());

    internal static readonly DiagnosticDescriptor s_enumScan = new(
        "TRZ1108",
        "Smart enum items scanned for a key, call the generated lookup",
        "`{0}` searches `{1}.Items` by its key, call `{1}.TryGet(<key>, out var <item>)` or `{1}.Get(<key>)` for a required key",
        Categories.Thinktecture,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "A search of `Items` repeats generated lookup when it checks an unchanged key with the smart enum's equality comparer.",
        Link());

    internal static readonly DiagnosticDescriptor s_spanKeyLookup = new(
        "TRZ1109",
        "Smart enum key copied to a string",
        "Pass the character span directly to `{0}`",
        Categories.Thinktecture,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "A generated smart enum can search its frozen lookup directly using a character span with the default or a built-in equality comparer.",
        Link());

    internal static readonly DiagnosticDescriptor s_memberPathMapping = new(
        "TRZ1301",
        "Mapping method returns a source member path, map the property",
        "Mapping method returns source member path `{0}`, use `MapProperty` to state the full source path on the generated mapping",
        Categories.Mapperly,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "An explicit member mapping that only reads a source member path can declare that path directly through `MapProperty`.",
        Link());

    internal static readonly DiagnosticDescriptor s_wrappedMappingResult = new(
        "TRZ1302",
        "Mapping method builds or unwraps a result, map success types",
        "Mapping method builds or unwraps a result through `{0}`, map success types and call the mapping inside `Map`, `Bind`, or a traversal at the boundary",
        Categories.Mapperly,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Mappings in a `[Mapper]` class map success values, so a mapping returning or taking a LanguageExt result or effect, unwrapping one, or throwing moves failure into a layer that only reshapes data.",
        Link());

    internal static readonly DiagnosticDescriptor s_redundantMemberMapping = new(
        "TRZ1303",
        "Explicit property mapping repeats Mapperly’s naming convention",
        "Mapperly already maps `{0}` to `{1}` by name, remove the explicit mapping",
        Categories.Mapperly,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "A direct `MapProperty` assignment without conversion options is redundant when the mapper already resolves the same members under its naming strategy.",
        Link());

    internal static readonly DiagnosticDescriptor s_singleReader = new(
        "TRZ3001",
        "Private member with one reader, fold it into the reader",
        FoldMessage,
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Inline private constants and `Contains` sets their type reads once when inlining keeps each name word, and fold private members with one read into the reader, block-bodied, generic, and async methods included, substituting inferred type arguments and inlining awaits.",
        Link(),
        WellKnownDiagnosticTags.CompilationEnd);

    internal static readonly DiagnosticDescriptor s_coveredCatchAll = new(
        "TRZ3002",
        "Catch-all arm over covered enum, delete the arm",
        "Catch-all arm over `{0}` matches no declared member, delete the arm",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Switch expressions over non-`[Flags]` enums with arms naming every member hold no catch-all arm.",
        Link());

    internal static readonly DiagnosticDescriptor s_fallbackCatchAll = new(
        "TRZ3004",
        "Catch-all arm or fallback branch over enum, name each member",
        "Catch-all arm or fallback branch over `{0}` maps {1} to one result, name {1} in switch arms joined by `or` per shared result",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Switch expressions over non-`[Flags]` enums name every member in arms joined by `or` with no catch-all arm, and `==` or `is` chains over one enum value end in no fallback branch once 2 tests or all members but one are named.",
        Link());

    internal static readonly DiagnosticDescriptor s_typeParameterTest = new(
        "TRZ3007",
        "Type test on a type parameter, declare a static virtual member",
        "`{0}` tests `{1}` for concrete `{2}`, declare behavior as a static virtual member of the `{1}` constraint",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Static virtual constraint members replace type-parameter tests (pattern, `is`, `as`, `typeof` equality outside external overrides) for concrete project types.",
        Link());

    internal static readonly DiagnosticDescriptor s_shadowedName = new(
        "TRZ3009",
        "Qualified name around a project declaration, rename the declaration",
        "`{0}` is qualified around project declaration `{1}`, rename `{1}` and import `{2}`",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Rename each project type, member, parameter, or local shadowing a package or statically imported name, then import its owner.",
        Link());

    internal static readonly DiagnosticDescriptor s_qualifiedName = new(
        "TRZ3010",
        "Qualified name with no clash, import and write the simple name",
        "`{0}` clashes with nothing in scope, import `{1}` and write `{2}`",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Import package namespaces and write simple names when no namespace type clashes with project declarations or file simple names.",
        Link());

    internal static readonly DiagnosticDescriptor s_forwardingProperty = new(
        "TRZ3012",
        "Forwarding property, read member at its uses",
        "`{0}` forwards `{1}`, read `{1}` at each use",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Properties and indexers add behavior or implement a contract instead of returning another owner's accessible member unchanged, counted across every reader in the assembly.",
        Link(),
        WellKnownDiagnosticTags.CompilationEnd);

    internal static readonly DiagnosticDescriptor s_valueFactoryOverload = new(
        "TRZ3013",
        "Overloads take a value and its factory, keep one overload",
        "`{0}` takes `{1}` as a value and `{2}` as a factory, which multiplies binds at calls passing a lambda in that position, keep one overload",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Overloads with the same other parameter types expose one generic input as both a value and a parameterless factory.",
        Link());

    internal static readonly DiagnosticDescriptor s_aliasDeclaration = new(
        "TRZ3014",
        "Alias declaration, use the original name or type shape",
        "`{0}` declares an alias, use the original name or type shape and resolve conflicts at the declaration or reference",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Use the declared name or the original type shape. Resolve collisions in source declarations, namespace imports, or assembly references.",
        Link());

    internal static readonly DiagnosticDescriptor s_foldedMember = new(
        "TRZ3015",
        "Member with one reader in the assembly, fold it into the reader",
        FoldMessage,
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Fold each non-private method, computed property, constant, and static read-only field no other assembly can read into its one reader, counted across every file of the compilation, generated code included, when every member and constructor parameter its body reads is accessible from the reader, each receiver and argument the read passes is a constant, an unwritten local or parameter, or a pure expression a pure body reads once outside a branch, loop, or lambda, no `[CallerArgumentExpression]` text the body captures changes, and a static read-only field holds a constant or its reader runs once in a static initializer.",
        Link(),
        WellKnownDiagnosticTags.CompilationEnd);

    internal static readonly DiagnosticDescriptor s_defaultComparison = new(
        "TRZ3016",
        "Type parameter `default` read as absence, return `Option`",
        "`{0}` reads the `default` of a type parameter as absence, return absence from the producer as `Option<A>` and match `None`",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "A comparison against a proven `default` value can confuse a valid struct value with absence. Numeric and reference-constrained comparisons retain their contracts.",
        Link());

    internal static readonly DiagnosticDescriptor s_funcEquivalentDelegate = new(
        "TRZ3017",
        "Delegate restates a `Func` or `Action`, use the generic delegate",
        "Delegate `{0}` restates a `Func` or `Action` signature, use the matching `Func` or `Action`, a delegate repeating a parameter type stays",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "A custom delegate adds a name when the target framework's `Func` or `Action` expresses its full signature. Delegate attributes, constraints, repeated parameter types, and event handler contracts keep their declarations.",
        Link());

    internal static readonly DiagnosticDescriptor s_mutableState = new(
        "TRZ3018",
        "State changes after construction, write `init`, `readonly`, or `static readonly`",
        "`{0}` holds {1} state that changes after construction, write {2}",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Instance setters, non-readonly fields of records and visible fields of classes and structs, required fields, and positional record structs without `readonly` let state change after construction, and static fields without `readonly` or `const`, static events, and static properties with a setter hold state every caller in the process writes. Overrides, explicit interface implementations, writable collection properties, private setters of classes, internal setters of derived classes, and visible static fields CA2211 owns stay.",
        Link());

    internal static readonly DiagnosticDescriptor s_sameNameEnumMapping = new(
        "TRZ3020",
        "Enum converted to another enum by member name, map by strategy",
        "`{0}` converts to `{1}` by member name, delete the same-named copy, or map through `[MapEnum(EnumMappingStrategy.ByName)]` where both enums stay",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Switch expressions mapping each member of one enum to the same-named member of another, and `Enum.Parse`, `Enum.TryParse`, or `Enum.GetValues` searches over another enum's member name, restate one enum as another.",
        Link());

    internal static readonly DiagnosticDescriptor s_selfNestingState = new(
        "TRZ3021",
        "Fixed-point state wraps itself each pass, join into a finite set",
        "`{0}` wraps its previous value each pass and never equals it in the fixed-point test, join each pass into a value from a finite set (set union, bounded shape, operand roots)",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Loops testing their state for equality with the last pass never reach a fixed point when each pass constructs the next state around the previous one.",
        Link());

    internal static readonly DiagnosticDescriptor s_aliasQualifier = new(
        "TRZ3022",
        "Global namespace qualifier, import the name",
        "`{0}` uses the global namespace qualifier, resolve namespace and type conflicts at their owning declarations and import the required type or namespace with `using`",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Import the intended namespace where it resolves directly. Resolve any conflicting source declarations or dependencies at their origin.",
        Link());

    internal static readonly DiagnosticDescriptor s_clockProjection = new(
        "TRZ3031",
        "Clock projection restates a NodaTime API",
        "Read the clock directly with `{0}`",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "A TimeProvider supplies an instant through GetCurrentInstant and a local zone through BclDateTimeZone.FromTimeZoneInfo. Use ToClock or ToZonedClock when the adapter itself is needed.",
        Link());

    internal static readonly DiagnosticDescriptor s_quantityProjection = new(
        "TRZ3033",
        "Quantity materialized for its scalar value alone",
        "Read the converted value directly with `{0}`",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "The typed UnitsNet scalar conversion uses the same converter without constructing another quantity whose unit is discarded.",
        Link());

    internal static readonly DiagnosticDescriptor s_uuidNamespace = new(
        "TRZ3034",
        "Standard UUID namespace restated as a Guid literal",
        "Use `{0}.{1}.{2}` for this UUID namespace",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "UUIDNext exposes the standard IANA namespaces as Guid fields. Passing the matching field preserves the name-based UUID.",
        Link());

    internal static readonly DiagnosticDescriptor s_windowProjection = new(
        "TRZ3030",
        "Sliding windows allocated for immediate projections",
        "Pass the projection to `Window` and reuse one buffer across the traversal",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "SuperLinq's span-selector overload computes each result without allocating a separate list for every full window.",
        Link());

    internal static readonly DiagnosticDescriptor s_coalescedStream = new(
        "TRZ3029",
        "Pooled stream coalesced for a whole-payload operation",
        "Use `GetReadOnlySequence()` to {0} without coalescing the pooled blocks",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "RecyclableMemoryStream can read its blocks as a sequence. A payload snapshot needs only the copy into its final array. An incremental digest can append each segment within the stream lifetime.",
        Link());

    internal static readonly DiagnosticDescriptor s_kdTreeCosine = new(
        "TRZ3036",
        "Cosine distance invalidates k-d tree pruning",
        "Use a coordinate-monotone metric so the k-d tree cannot prune the nearest point",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Supercluster's k-d tree measures distance to the coordinate-clamped point of each subtree. Cosine distance at that point is not a lower bound for distances inside the subtree.",
        Link());

    internal static readonly DiagnosticDescriptor s_graphPartition = new(
        "TRZ3028",
        "Graph materialized solely for its connected components",
        "`{0}` retains every edge only to find connected components, union the pairs with `ForestDisjointSet<T>`",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "A local undirected graph used solely for a partition allocates adjacency that a disjoint set does not need. Register isolated vertices, union each pair, and derive component labels in input order.",
        Link());

    internal static readonly DiagnosticDescriptor s_integralParity = new(
        "TRZ3027",
        "Integral parity restated, use the numeric predicate",
        "`{0}` tests integral parity, write `{1}.{2}({3})`",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Use the numeric type's parity predicate when the comparison or pattern returns the same result for every possible remainder.",
        Link());

    internal static readonly DiagnosticDescriptor s_svdVectors = new(
        "TRZ3026",
        "Singular vectors computed without a reader",
        "Pass `computeVectors: false` to `Svd` when only singular values are used",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Math.NET can compute singular values without updating singular vectors. Rank, condition number, and spectral norm only need the singular values.",
        Link());

    internal static readonly DiagnosticDescriptor s_tensorPredicate = new(
        "TRZ3032",
        "Numeric predicate restated over a contiguous buffer",
        "Call `TensorPrimitives.{0}` over the numeric span{1}",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "A tensor predicate applies the same built-in numeric test across a span without copying it or creating an enumerable and a predicate delegate.",
        Link());

    internal static readonly DiagnosticDescriptor s_derivativeElement = new(
        "TRZ3035",
        "Derivative array copied for one coefficient",
        "Read the coefficient with HyperJet's `{0}` member",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "HyperJet exposes individual gradient and Hessian coefficients on fixed-size dual numbers. Reading one coefficient directly avoids copying the entire derivative into an array.",
        Link());

    internal static readonly DiagnosticDescriptor s_advancedBufferView = new(
        "TRZ3025",
        "Writable buffer view used after advance",
        "`{0}` still points to a view acquired before `Advance`, finish writing before advancing or obtain a fresh view",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "An IBufferWriter<T> commits the current write when it advances. Later writes use a new view from the writer.",
        Link());

    internal static readonly DiagnosticDescriptor s_borrowedMemoryEscape = new(
        "TRZ3024",
        "Borrowed memory escapes its owner",
        "`{0}` borrows memory from an owner disposed before the return completes, use it inside the lifetime or return an owned copy",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Memory and span views share the buffer of their owner. Returning a view from an owning using scope releases the buffer before the caller can read it.",
        Link());

    internal static readonly DiagnosticDescriptor s_forwardingMethod = new(
        "TRZ3023",
        "Forwarding method, call the target directly",
        "`{0}` forwards its arguments unchanged to `{1}`, call `{1}` directly",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "A nonpublic static method adds indirection when it only forwards its parameters to another type and each call binds directly to the same target.",
        Link(),
        WellKnownDiagnosticTags.CompilationEnd);

    internal static readonly DiagnosticDescriptor s_duplicateBody = new(
        "TRZ3037",
        "Repeated method implementation",
        "`{0}` repeats the implementation of `{1}`, share the implementation",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Nonpublic methods in the same type need one implementation when their signatures and bound operations agree after renaming parameters and locals.",
        Link(),
        WellKnownDiagnosticTags.CompilationEnd);

    internal static readonly DiagnosticDescriptor s_typeNameText = new(
        "TRZ3101",
        "Type name stored as text, store the type",
        "`{0}` stores a CLR type name in `{1}`, store the `Type` or value and render its name where a person reads it",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Records and errors hold a `Type` or value in place of a CLR type name, rendered where a person reads it, and a type converting implicitly from `string` holds text by design.",
        Link(),
        WellKnownDiagnosticTags.CompilationEnd);

    internal static readonly DiagnosticDescriptor s_sentinel = new(
        "TRZ3102",
        SentinelTitle,
        SentinelMessage,
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        SentinelDescription,
        Link());

    internal static readonly DiagnosticDescriptor s_sentinelRecord = new(
        "TRZ3103",
        SentinelTitle,
        SentinelMessage,
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        SentinelDescription,
        Link(),
        WellKnownDiagnosticTags.CompilationEnd);

    internal static readonly DiagnosticDescriptor s_capturedWrite = new(
        "TRZ3104",
        "Callback value passed out through a captured write, return it in the result",
        "`{0}` passes a value out of a callback through a write outside its result",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Return callback values in the call's result instead of assigning captured locals or mutating captured collections and reading them afterward outside the callback that wrote them.",
        Link());

    internal static readonly DiagnosticDescriptor s_nullForgiving = new(
        "TRZ3105",
        "Null-forgiving operator on a nullable result, lift the absence",
        "`{0}` silences a nullable result, lift it through `Optional` into `Option` or `Fin` with the failure it stands for",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Members annotated to return null state that their result can be absent. `!` on that result hides the absence and fails later with a null dereference; `Optional(...)` names the outcome. Results an override or interface implementation passes to a host signature that cannot carry null are exempt.",
        Link());

    internal static readonly DiagnosticDescriptor s_trySibling = new(
        "TRZ3110",
        "Throwing member with a `Try` sibling, call the `Try` form",
        "`{0}` throws where `{1}` returns the failure as data, call `{1}`",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "A callable `Try` counterpart exposes a rejected input as data at an unchecked lookup, parse, or binary read. A source member shows the same contract when it delegates to the counterpart and throws on failure.",
        Link());

    internal static readonly DiagnosticDescriptor s_encodedHandoff = new(
        "TRZ3115",
        "Raster handed over through an encoded image, copy the pixels",
        "`{0}` decodes pixels `{1}` encoded in the same code, copy the pixels between the rasters",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Pixels pass between SkiaSharp, Eto, and System.Drawing rasters by pixel copy (`SKImage.FromPixelCopy`, `ReadPixels`, `Bitmap.Lock`), never through an image the same code encodes and decodes.",
        Link());

    internal static readonly DiagnosticDescriptor s_escapeCharacter = new(
        "TRZ3116",
        "Escape character spelled by its code point, write `\\e`",
        "`{0}` spells the escape character by its code point, write `\\e`",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "C# 13 and later write U+001B as `\\e` in character and string literals, in place of a `\\u001B`, `\\U0000001B`, or `\\x1B` escape, a cast of its code point to `char`, `Convert.ToChar`, or `char.ConvertFromUtf32`.",
        Link());

    internal static readonly DiagnosticDescriptor s_trailingComma = new(
        "TRZ3117",
        "Trailing comma out of place, end a list closing below its last element with one and a single-line list without",
        "`{0}` closes a {1} list, {2} the trailing comma of its last element",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Each list's own opening and closing tokens decide its trailing comma: one whose closing token sits on a line below its last element ends that element with a comma, one whose tokens share a line ends without one, and one whose closing token follows its last element on that element's line takes either. Object, collection, array, and `with` initializers, collection expressions, anonymous objects, switch expressions, property patterns, and enums are lists.",
        Link());

    internal static readonly DiagnosticDescriptor s_storedCollectionView = new(
        "TRZ3118",
        "Copy or view of a held collection stored, derive it at each use",
        "`{0}` stores a copy or view of held collection `{1}`, derive the view from `{1}` at each use",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Instance fields and properties initialized, or assigned in a constructor, with `ToArray`, `AsSpan`, `ToImmutableArray`, `ToSeq`, a lone spread, or a `Memory` over another member of the same type hold a second copy that drifts from the first.",
        Link());

    internal static readonly DiagnosticDescriptor s_statement = new(
        "TRZ3119",
        "Imperative statement, write the expression form",
        "`{0}` is a {1}, write {2}",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Use queries and folds for traversal, expressions for decisions, and one binding per value. Direct buffer kernels keep their loop and the state its writes need.",
        Link());

    internal static readonly DiagnosticDescriptor s_suppression = new(
        "TRZ3120",
        "Diagnostic suppressed in source, fix the cause",
        "`{0}` suppresses {1} in place of fixing it, fix the cause the diagnostic names, or rebuild or delete the rule when it flags correct code",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "`#pragma warning disable` and `[SuppressMessage]` in source hide a finding at its site, where the cause gets fixed or a rule flagging correct code gets rebuilt where it is configured.",
        Link());

    internal static readonly DiagnosticDescriptor s_queryBind = new(
        "TRZ3121",
        "Query binds a value only to return it, call `Bind` or `SelectMany`",
        "`{0}` binds `{1}` only to return it, write `{2}.{3}({4} => {5})`",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Queries of 2 `from` clauses selecting their second range variable unchanged compile to `SelectMany` with an extra projection, where `Bind`, or `SelectMany` when no `Bind` applies, states the one continuation.",
        Link());

    internal static readonly DiagnosticDescriptor s_foldedSum = new(
        "TRZ3122",
        "Fold restates a sum, call `Sum`",
        "`{0}` restates a sum, write `{1}.Sum({2} => {3})`",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Seeded `Fold` and `Aggregate` restate `Sum` when its overload preserves the result type, zero seed, and accumulation. Checked integers, doubles, and decimals qualify when the selector keeps its original arithmetic.",
        Link());

    internal static readonly DiagnosticDescriptor s_retriedEffect = new(
        "TRZ3123",
        "Effect or resource built where a retry or race discards it, build it once",
        "`{0}` can run `{1}` more than once and drops every losing result undisposed, create it under one lock and add the winner alone, or hold `Lazy<T>` with `ExecutionAndPublication`",
        Categories.CSharp,
        DiagnosticSeverity.Error,
        isEnabledByDefault: true,
        "Atom and `Ref` transitions rerun after a conflicting write, and get-or-add factories (`ConcurrentDictionary`, `AtomHashMap`, `ImmutableInterlocked`, `LazyInitializer`, `Lazy` under `PublicationOnly`) run once per racing caller, so a transition or factory performing an effect or creating a disposable, or an eager value a get-or-add call can drop creating one, repeats the effect or leaks each losing resource.",
        Link());

    // --- [SUPPRESSIONS]

    internal static readonly SuppressionDescriptor s_nestedUnionCase = new(
        "TRZS1034",
        "CA1034",
        "A case nested in its union or assembly-owned abstract hierarchy is part of that type's public contract.");

    internal static readonly SuppressionDescriptor s_generatedStatic = new(
        "TRZS1000",
        "CA1000",
        "Thinktecture generates static factories on generic types and calls the public static implementation of its validation error contract.");

    internal static readonly SuppressionDescriptor s_coveredEnumSwitch = new(
        "TRZS8524",
        "CS8524",
        "Switch expressions naming every declared member of a non-`[Flags]` enum hold no discard arm, which TRZ3002 deletes, and CS8509 still reports a switch missing a named member.");

    internal static readonly SuppressionDescriptor s_namedEnumSwitch = new(
        "TRZS0072",
        "IDE0072",
        "TRZ3004 owns switch expressions over enums and names each member in arms joined by `or` in place of a fallback arm.");

    internal static readonly SuppressionDescriptor s_measuredTrailingComma = new(
        "TRZS0007",
        "MA0007",
        "TRZ3117 decides each list's trailing comma from its own opening and closing tokens, `with` initializers included, where MA0007 asks for one on every multi-line list.");

    // --- [TEXTS]

    private const string FoldMessage = "Fold `{0}` into its one reader `{1}` and rebuild `{1}` around it";

    private const string SentinelTitle = "Sentinel stands for absence, state absence in the type";

    private const string SentinelMessage = "`{1}` stands for absence in `{0}`, state absence through `Option`, a nullable, or a case holding only the facts its path supplies";

    private const string SentinelDescription = "Absence is `Option`, a nullable, or a case holding only the facts its path supplies. A sentinel replaces absence when an empty fallback reaches a value by itself, an optional parameter's default is decoded as null or None, or a record receives a known missing value.";
}
