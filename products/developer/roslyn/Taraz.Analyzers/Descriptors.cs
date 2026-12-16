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

    // --- [LANGUAGE_EXT]

    internal static readonly DiagnosticDescriptor s_resultLift = Rule(
        "TRZ1001", Categories.LanguageExt,
        "Explicit result lift, write the value",
        "`{0}` restates implicit conversion of `{1}` to `{2}`, write `{1}`",
        "Implicit conversions replace `Fin`, `Either`, `Validation`, or `Try` factory calls, case constructions, and arm casts when overloads and arm types hold.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_errorTypeTest = Rule(
        "TRZ1003", Categories.LanguageExt,
        "Type test on `Error`, call `IsType` or `Filter`",
        "`{0}` misses errors inside `ManyErrors`, call `{1}.IsType<{2}>()` or bind fields through `{1}.Filter<{2}>().Head is {2} <name>`",
        "Classify `Error` values able to hold `ManyErrors` with `IsType` or `Filter` over casts, type tests, switch arms, or `GetType()`, one call per case type `E` where `GetType()` reads no type.");

    internal static readonly DiagnosticDescriptor s_validationRoundTrip = Rule(
        "TRZ1004", Categories.LanguageExt,
        "`Fin` round trip through `Validation`, delete both conversions",
        "`{0}` round-trips `Fin` through `Validation`, delete each `{1}()` and the closing `{2}()`",
        "Compose `Fin` operands as `Fin` over a parameterless `Validation` round trip, direct or through `Apply`, `Traverse`, or `TraverseM`.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_seqSpread = Rule(
        "TRZ1005", Categories.LanguageExt,
        "`Seq` accumulator copied per step, call `Add` or `Cons`",
        "`{0}` copies `{1}` on every step to add `{2}`, write `Add` or `Cons`",
        "`Seq` fold accumulators and loop locals append through `Add` in place of `[.. <seq>, <item>]` and prepend through `Cons` in place of `[<item>, .. <seq>]`.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_redundantNarrowing = Rule(
        "TRZ1007", Categories.LanguageExt,
        "Redundant `As` or downcast operator, delete the narrowing",
        "`{0}` narrows `{1}` to itself, write `{2}`",
        "Delete `As()`, unary `+`, and `>> lower` narrowings of a `K<F, A>` conversion returning the converted value's type.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_optionHandlerPassed = Rule(
        "TRZ1008", Categories.LanguageExt,
        "`Match` passing one case through, call the one-handler member",
        "`{0}` returns `{1}` value unchanged, write `{2}`",
        "Call a member taking the non-identity handler alone with `Match` result type over `Match` with an identity handler.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_optionHandlerNullable = Rule(
        "TRZ1009", Categories.LanguageExt,
        "`Option` turned to a nullable by hand, call `ToNullable`",
        "`{0}` turns an `Option` to a nullable by hand, write `{1}`",
        "An identity `Match`, a `Case` cast, and `IfNone` with a null default each restate `ToNullable`, which returns null for `None` and its value for `Some`.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_liftedContinuation = Rule(
        "TRZ1011", Categories.LanguageExt,
        "`IO.lift` thunk, `IO.pure` value, or `Pure` value lifting what is already evaluated, write the value",
        "`{1}` lifts what `{0}` already evaluates, write `{2}`",
        "An `IO` continuation that only projects a value uses `Map` or a query `let`. A continuation lifting an unchanged `Fin` or `Either` binding can lift the value directly. A standalone thunk keeps its failure deferred.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_mapFlatten = Rule(
        "TRZ1012", Categories.LanguageExt,
        "`Map` then `Flatten`, call `Bind`",
        "`{0}` writes `Bind` as `Map` then `Flatten`, call `Bind` with that function",
        "`Map` over a one-parameter function followed by `Flatten` restates `Bind`, which runs that function and joins its result in one step.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_catchPredicate = Rule(
        "TRZ1013", Categories.LanguageExt,
        "`Catch` predicate bypassed by an evaluated failure, apply it through `@catch`",
        "`Catch` ignores its predicate for an evaluated failure, write `| @catch(...)`",
        "`IO` failure cases bypass a predicate passed to `Catch`, and the catch operator applies it before recovery runs.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_atomUnderLock = Rule(
        "TRZ1015", Categories.LanguageExt,
        "Atom written under a lock on an unshared gate",
        "`{0}` takes a lock on an unshared gate, delete that lock and keep its atom update",
        "Atom updates under a lock or monitor on a fresh gate used only by that acquisition and release gain no synchronization.");

    internal static readonly DiagnosticDescriptor s_errorMessageMatch = Rule(
        "TRZ1017", Categories.LanguageExt,
        "Failure classified by message text, classify by type or code",
        "Message text of `{0}` decides a branch, classify it through `IsType<E>()`, `HasException<E>()`, or an `is` pattern, `HasCode(ErrorCodes.<code>)` for a LanguageExt failure",
        "Comparisons, pattern tests, and string searches over `Message` or `ToString()` text of an `Error` or `Exception` break when that text changes, and a type or code test reads what the failure is.");

    internal static readonly DiagnosticDescriptor s_errorMessageTemplate = Rule(
        "TRZ1018", Categories.LanguageExt,
        "Error message holds an unfilled placeholder, interpolate the value",
        "Error message `{0}` holds a `{{Name}}` placeholder nothing fills, write an interpolated string `$\"...\"`, inside `string.Create(CultureInfo.InvariantCulture, $\"...\")` where a number formats",
        "`Error.New`, `Expected`, `Exceptional`, and records deriving from them pass their message through unformatted, so a literal `{Name}` placeholder reaches its reader as written.");

    internal static readonly DiagnosticDescriptor s_finInEffect = Rule(
        "TRZ1019", Categories.LanguageExt,
        "Result value inside an effect, fail through the effect",
        "`{0}` holds failure in a result value beside the effect failure channel, return `IO<A>` or `Eff<RT, A>`, lift `Fin` or `Either` through `IO.lift` and `Validation` or `Try` through `ToFin`, and leave `FinT<IO>` `Apply` and `Traverse`, which run effects concurrently and join errors, through `.Run().As().Bind(IO.lift)`",
        "`IO<Fin<A>>`, `Eff<RT, Validation<E, A>>`, and their `K` forms hold 2 failure channels, so callers test an inner result beside the failure their effect already raises.");

    internal static readonly DiagnosticDescriptor s_optionalFailureField = Rule(
        "TRZ1020", Categories.LanguageExt,
        "Stored flag repeats the failure outcome",
        "`{0}` and `{1}` store one outcome twice, store a `Fin<T>` or a union with one case per result state",
        "Store one result when a Boolean member copies another member's result case or decides whether it holds an error, and both members are fixed at initialization.");

    internal static readonly DiagnosticDescriptor s_readThenSwap = Rule(
        "TRZ1022", Categories.LanguageExt,
        "Atom read before a separate write, read inside one transition",
        "`{2}` on `{0}` depends on separate read `{1}`, derive the update inside one `Swap`, `SwapKey`, or `atomicIO` transaction",
        "An update computed from a separate read of one atom overwrites changes other writers made between both calls.");

    internal static readonly DiagnosticDescriptor s_thrownFailureInLift = Rule(
        "TRZ1023", Categories.LanguageExt,
        "Fallible value unwrapped where its failure can be returned, bind it",
        "`{0}` throws a failure its function can return as `{1}`, return `{2}` or bind it through `from <x> in {2}` or `Bind`",
        "`ThrowIfFail`, `Run`, `RunUnsafe`, and `IfFail` with a throwing handler turn an expected failure into an exception caught as `Exceptional`. Functions returning a result or effect return that failure, and `IO.lift` and `Try.lift` take a function returning it.");

    internal static readonly DiagnosticDescriptor s_triedDispose = Rule(
        "TRZ1024", Categories.LanguageExt,
        "Release run through `Try`, acquire through `use`",
        "`{0}` releases `{1}` through `Try`, acquire through `use` and release where its scope ends, `use(IO.pure(unit), _ => IO.lift(<release>))` for a release holding no handle",
        "`Try.lift(<dispose>).Run()` discards a release failure and runs wherever its call sits, where `use` ties a release to the effect owning its resource.");

    internal static readonly DiagnosticDescriptor s_discardedValue = Rule(
        "TRZ1029", Categories.LanguageExt,
        "Value computed for `>>` to drop, delete the computation",
        "`{0}` computes a value with no effect that `>>` drops for its right operand, write `{1}`",
        "`ma >> mb` over `K<F, A>` and `K<F, B>` keeps the right value, so a pure lift or a `Map` through a pure function on its left computes a value nothing reads. Sequencing into a `Unit` right operand keeps the left value and stays, as does a left operand running an effect.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_indexedIter = Rule(
        "TRZ1026", Categories.LanguageExt,
        "Indexed `Iter` over a foldable passes index 0, iterate its `Iterable`",
        Replacement,
        "`Iter` over a foldable passes index 0 for every element, and `Iterable` counts them.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_quadraticTraversal = Rule(
        "TRZ1027", Categories.LanguageExt,
        "`Seq.TraverseM` over `IO` builds a quadratic chain of binds",
        "`{0}` wraps every earlier step again, use an ordered, linear traversal that shares one `IO` environment",
        "`TraverseM` over `Seq` copies its result at each step. A linear traversal awaits each step once, in order, in one environment, and stops at its first failure or cancellation.");

    internal static readonly DiagnosticDescriptor s_earlyRun = Rule(
        "TRZ1028", Categories.LanguageExt,
        "Effect run inside another effect, bind it",
        "`{0}` runs an effect inside `{1}` under a new environment, so cancellation and resources of its caller never reach it, bind it through `from <x> in <effect>` or `Bind`",
        "`Run`, `RunAsync`, and `RunSafe` without an `EnvIO` create their own environment. An effect run that way inside a function given to an `IO` or `Eff` member loses its caller's token and resource scope.");

    // --- [THINKTECTURE]

    internal static readonly DiagnosticDescriptor s_closedCatchAll = Rule(
        "TRZ1101", Categories.Thinktecture,
        "Catch-all arm or conditional dispatch over a closed type, union, or smart enum, name every case",
        "{0} over `{1}` hides the next case, {2}",
        "A catch-all arm beside a named case, or conditionals testing different cases of one value, compile in silence when a `closed` type, C# `union`, Thinktecture union, or smart enum gains a case.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_throwingFactory = Rule(
        "TRZ1104", Categories.Thinktecture,
        "Throwing factory on caller data, return `Fin` through `Validate`",
        "`{0}` throws on {1}, {2}",
        "Generated `Create` on validating value objects takes no caller data outside static initializers, and `ValidateFactoryArguments` holds no `throw`, exception throw helper, throwing `Create`, `Get`, or `Parse`, or explicit conversion from a key.");

    internal static readonly DiagnosticDescriptor s_oneSidedBound = Rule(
        "TRZ1107", Categories.Thinktecture,
        "Validation bounds allow an infinite value",
        "`{0}` can pass `ValidateFactoryArguments` with an infinite value, require `{1}.IsFinite({0})` or bounds that reject both infinities",
        "Each accepting path through a validation hook excludes both infinities when it bounds a floating value.");

    internal static readonly DiagnosticDescriptor s_enumScan = Rule(
        "TRZ1108", Categories.Thinktecture,
        "Smart enum items scanned for a key, call the generated lookup",
        "`{0}` searches `{1}.Items` by its key, call `{1}.TryGet(<key>, out var <item>)` or `{1}.Get(<key>)` for a required key",
        "A search of `Items` repeats generated lookup when it checks an unchanged key with the smart enum's equality comparer.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_spanKeyLookup = Rule(
        "TRZ1109", Categories.Thinktecture,
        "Smart enum key copied to a string, pass the span",
        "Pass the character span directly to `{0}`",
        "Generated smart enum lookups take a character span under the default or a built-in equality comparer, so a `string` copy of that span allocates for nothing.",
        [Fixed]);

    // --- [MAPPERLY]

    internal static readonly DiagnosticDescriptor s_memberPathMapping = Rule(
        "TRZ1301", Categories.Mapperly,
        "Mapping method returns a source member path, map the property",
        "Mapping method returns source member path `{0}`, state that full source path on the generated mapping through `MapProperty`",
        "An explicit member mapping that only reads a source member path can declare that path directly through `MapProperty`.");

    internal static readonly DiagnosticDescriptor s_wrappedMappingResult = Rule(
        "TRZ1302", Categories.Mapperly,
        "Mapping method builds or unwraps a result, map success types",
        "Mapping method builds or unwraps a result through `{0}`, map success types and call that mapping inside `Map`, `Bind`, or a traversal at the boundary",
        "Mappings in a `[Mapper]` class map success values, so a mapping returning or taking a LanguageExt result or effect, unwrapping one, or throwing moves failure into a layer that only reshapes data.");

    internal static readonly DiagnosticDescriptor s_redundantMemberMapping = Rule(
        "TRZ1303", Categories.Mapperly,
        "Explicit property mapping repeats its mapper's naming strategy",
        "Mapperly already maps `{0}` to `{1}` by name, delete the explicit mapping",
        "A direct `MapProperty` assignment without conversion options repeats what its mapper resolves under `PropertyNameMappingStrategy`.",
        [Fixed]);

    // --- [CSHARP]

    internal static readonly DiagnosticDescriptor s_singleReader = Rule(
        "TRZ3001", Categories.CSharp,
        "Private member with one reader, fold it into the reader",
        FoldMessage,
        "Private members read once fold into their reader when that fold stays within three nesting levels, needs no cast, parentheses, type argument, or import, and takes no address of a variable the reader captures, which C# refuses (CS1686).",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_coveredCatchAll = Rule(
        "TRZ3002", Categories.CSharp,
        "Catch-all arm over covered enum, delete the arm",
        "Catch-all arm over `{0}` matches no declared member, delete the arm",
        "Switch expressions over non-`[Flags]` enums with arms naming every member hold no catch-all arm, enums of referenced assemblies included, as CS8509 reports a member a later release adds.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_fallbackCatchAll = Rule(
        "TRZ3004", Categories.CSharp,
        "Catch-all arm or fallback branch over enum, name each member",
        "Catch-all arm or fallback branch over `{0}` maps {1} to one result, name {1} in switch arms joined by `or` per shared result",
        "Switch expressions over non-`[Flags]` enums name every member in arms joined by `or` with no catch-all arm, and `==` or `is` chains over one enum value end in no fallback branch once 2 tests or all members but one are named. A catch-all over an enum of a referenced assembly stays when it stands for several members.");

    internal static readonly DiagnosticDescriptor s_typeParameterTest = Rule(
        "TRZ3007", Categories.CSharp,
        "Type test on a type parameter, declare a static virtual member",
        "`{0}` tests `{1}` for concrete `{2}`, declare behavior as a static virtual member of the `{1}` constraint",
        "Static virtual constraint members replace type-parameter tests (pattern, `is`, `as`, `typeof` equality outside external overrides) for concrete project types.");

    internal static readonly DiagnosticDescriptor s_shadowedName = Rule(
        "TRZ3009", Categories.CSharp,
        "Project declaration hides a package name, rename the declaration",
        "`{0}` is written qualified because project declaration `{1}` hides it, rename `{1}`",
        "A project type, member, parameter, or local hiding a package or statically imported name forces each use of that name into a qualified or `global::` form.");

    internal static readonly DiagnosticDescriptor s_forwardingProperty = Rule(
        "TRZ3012", Categories.CSharp,
        "Forwarding property, read member at its uses",
        "`{0}` forwards `{1}`, read `{1}` at each use",
        "Properties and indexers add behavior or implement a contract instead of returning another owner's accessible member unchanged, counted across every reader in the assembly.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    internal static readonly DiagnosticDescriptor s_valueFactoryOverload = Rule(
        "TRZ3013", Categories.CSharp,
        "Overloads take a value and its factory, keep one overload",
        "`{0}` takes `{1}` as a value and `{2}` as a factory, which multiplies binds at calls passing a lambda in that position, keep one overload",
        "Overloads with the same other parameter types expose one generic input as both a value and a parameterless factory.");

    internal static readonly DiagnosticDescriptor s_aliasDeclaration = Rule(
        "TRZ3014", Categories.CSharp,
        "Alias declaration, use the declared name or type shape",
        "`{0}` renames a type, write its declared name or type shape at each use",
        "Aliases give one type a second name. An alias stays where one file names two types of referenced assemblies under one simple name.");

    internal static readonly DiagnosticDescriptor s_foldedMember = Rule(
        "TRZ3015", Categories.CSharp,
        "Member with one reader in its assembly, fold it into the reader",
        FoldMessage,
        "Non-private members no other assembly reads fold into their one reader, counted across every file of a compilation, under the limits of TRZ3001. Members passed as a method group stay.",
        [WellKnownDiagnosticTags.CompilationEnd, Fixed]);

    internal static readonly DiagnosticDescriptor s_defaultComparison = Rule(
        "TRZ3016", Categories.CSharp,
        "Type parameter `default` read as absence, return `Option`",
        "`{0}` reads `default` of a type parameter as absence, return absence from its producer as `Option<A>` and match `None`",
        "A comparison against a proven `default` value can confuse a valid struct value with absence. Numeric and reference-constrained comparisons retain their contracts.");

    internal static readonly DiagnosticDescriptor s_funcEquivalentDelegate = Rule(
        "TRZ3017", Categories.CSharp,
        "Delegate restates a `Func` or `Action`, use the generic delegate",
        "Delegate `{0}` restates a `Func` or `Action` signature, use the matching `Func` or `Action`, a delegate repeating a parameter type stays",
        "A custom delegate adds a name when the target framework's `Func` or `Action` expresses its full signature. Delegate attributes, constraints, repeated parameter types, and event handler contracts keep their declarations.");

    internal static readonly DiagnosticDescriptor s_mutableState = Rule(
        "TRZ3018", Categories.CSharp,
        "State changes after construction, write `init`, `readonly`, or `static readonly`",
        "`{0}` holds {1} state that changes after construction, write {2}",
        "Instance setters, non-readonly fields of records and visible fields of classes and structs, required fields, and positional record structs without `readonly` let state change after construction, and static fields without `readonly` or `const`, static events, and static properties with a setter hold state every caller in the process writes. Overrides, explicit interface implementations, writable collection properties, private setters of classes, internal setters of derived classes, and visible static fields CA2211 owns stay.");

    internal static readonly DiagnosticDescriptor s_sameNameEnumMapping = Rule(
        "TRZ3020", Categories.CSharp,
        "Enum converted to another enum by member name, map by strategy",
        "`{0}` converts to `{1}` by member name, delete the same-named copy, or map through `[MapEnum(EnumMappingStrategy.ByName)]` where both enums stay",
        "Switch expressions mapping each member of one enum to the same-named member of another, and `Enum.Parse`, `Enum.TryParse`, or `Enum.GetValues` searches over another enum's member name, restate one enum as another.");

    internal static readonly DiagnosticDescriptor s_selfNestingState = Rule(
        "TRZ3021", Categories.CSharp,
        "Fixed-point state wraps itself each pass, join into a finite set",
        "`{0}` wraps its previous value each pass and never equals it in the fixed-point test, join each pass into a value from a finite set (set union, bounded shape, operand roots)",
        "Loops testing their state for equality with its last value reach no fixed point when each pass builds a state holding the one before it.");

    internal static readonly DiagnosticDescriptor s_forwardingMethod = Rule(
        "TRZ3023", Categories.CSharp,
        "Forwarding method, call the target directly",
        "`{0}` forwards its arguments unchanged to `{1}`, call `{1}` directly",
        "A nonpublic static method adds indirection when it only forwards its parameters to another type and each call binds directly to the same target.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    internal static readonly DiagnosticDescriptor s_borrowedMemoryEscape = Rule(
        "TRZ3024", Categories.CSharp,
        "Borrowed memory escapes its owner",
        "`{0}` borrows memory from an owner disposed before its member returns, use it inside that lifetime or return an owned copy",
        "Memory and span views share the buffer of their owner. Returning a view from an owning `using` scope releases that buffer before its caller can read it.");

    internal static readonly DiagnosticDescriptor s_advancedBufferView = Rule(
        "TRZ3025", Categories.CSharp,
        "Writable buffer view used after advance",
        "`{0}` still points to a view acquired before `Advance`, finish writing before advancing or obtain a fresh view",
        "An `IBufferWriter<T>` commits the current write when it advances. Later writes use a new view from the writer.");

    internal static readonly DiagnosticDescriptor s_svdVectors = Rule(
        "TRZ3026", Categories.CSharp,
        "Singular vectors computed without a reader",
        "Pass `computeVectors: false` to `Svd` when only singular values are used",
        "Math.NET can compute singular values without updating singular vectors. Rank, condition number, and spectral norm only need the singular values.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_integralParity = Rule(
        "TRZ3027", Categories.CSharp,
        "Parity test wrong for negative odd numbers, compare with zero",
        "`{0}` is wrong for a negative odd `{1}`, which has remainder -1, write `{2}`",
        "A negative odd number has remainder -1, so a comparison with 1 answers as if that number were even. A comparison with 0 holds for either sign.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_graphPartition = Rule(
        "TRZ3028", Categories.CSharp,
        "Graph built solely for its connected components",
        "`{0}` retains every edge only to find connected components, union the pairs with `ForestDisjointSet<T>`",
        "A local undirected graph used solely for a partition allocates adjacency that a disjoint set does not need. Register isolated vertices, union each pair, and derive component labels in input order.");

    internal static readonly DiagnosticDescriptor s_coalescedStream = Rule(
        "TRZ3029", Categories.CSharp,
        "Pooled stream joined into one buffer for a whole-content read",
        "Use `GetReadOnlySequence()` to {0} without coalescing the pooled blocks",
        "`GetBuffer()` joins every pooled block into one array first. `GetReadOnlySequence()` reads each block in place, for one copy into a final array or a digest appended per segment.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_windowProjection = Rule(
        "TRZ3030", Categories.CSharp,
        "Sliding windows allocated for immediate projections",
        "Pass the projection to `Window` and reuse one buffer across its traversal",
        "SuperLinq's span-selector overload computes each result without allocating a separate list for every full window.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_clockProjection = Rule(
        "TRZ3031", Categories.CSharp,
        "NodaTime clock built over `TimeProvider` for one read, read the provider",
        Replacement,
        "`TimeProvider` projects one instant or zone directly, and an adapter built for a single read is dropped after it.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_tensorPredicate = Rule(
        "TRZ3032", Categories.CSharp,
        "Numeric predicate restated over a contiguous buffer",
        "Call `TensorPrimitives.{0}` over the numeric span{1}",
        "A tensor predicate applies the same built-in numeric test across a span without copying it or creating an enumerable and a predicate delegate.");

    internal static readonly DiagnosticDescriptor s_quantityProjection = Rule(
        "TRZ3033", Categories.CSharp,
        "Quantity built for its scalar value alone",
        "Read the converted value directly with `{0}`",
        "UnitsNet's typed scalar conversion runs one converter and builds no second quantity for `Value` to discard.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_derivativeElement = Rule(
        "TRZ3035", Categories.CSharp,
        "Derivative array copied for one coefficient",
        "Read the coefficient with HyperJet's `{0}` member",
        "HyperJet exposes individual gradient and Hessian coefficients on fixed-size dual numbers. Reading one coefficient directly avoids copying the entire derivative into an array.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_kdTreeCosine = Rule(
        "TRZ3036", Categories.CSharp,
        "Cosine distance invalidates k-d tree pruning",
        "Cosine distance lets a k-d tree prune its nearest point, use a coordinate-monotone metric",
        "Supercluster's k-d tree measures distance to the coordinate-clamped point of each subtree. Cosine distance at that point is no lower bound for distances inside its subtree.");

    internal static readonly DiagnosticDescriptor s_duplicateBody = Rule(
        "TRZ3037", Categories.CSharp,
        "Repeated method implementation",
        "`{0}` repeats the implementation of `{1}`, share one implementation",
        "Nonpublic methods in the same type need one implementation when their signatures and bound operations agree after renaming parameters and locals.");

    internal static readonly DiagnosticDescriptor s_staleInitializer = Rule(
        "TRZ3038", Categories.CSharp,
        "Derived record member stored at construction, compute it from the members",
        "`{0}` is computed from `{1}` once and copied by `with`, so a copy with another `{1}` keeps the old value, compute it on read",
        "A `with` expression copies every field and then sets its named properties. An initializer does not run again, so a member initialized from a positional parameter keeps a value computed for the record it was copied from.",
        [WellKnownDiagnosticTags.CompilationEnd, Fixed]);

    internal static readonly DiagnosticDescriptor s_widenedProduct = Rule(
        "TRZ3039", Categories.CSharp,
        "Integer result widened after it overflowed, widen an operand",
        "`{0}` is computed in `{1}` and widened to `{2}` afterwards, so it overflows or wraps first, widen an operand",
        "C# computes a product or shift in the type of its operands. A conversion to a wider integer applies to the finished value and cannot restore lost bits.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_droppedOutcome = Rule(
        "TRZ3040", Categories.CSharp,
        "Dropped outcome beside an `out` value read afterward, branch on the outcome",
        "`{0}` returns its outcome beside an `out` value, and code reads that value with no test of the outcome, branch on what `{0}` returns",
        "A call returning `bool` or a validation error computes its `out` value on success alone, so code that drops the result reads a default, null, or stale value after a failure. Methods listed in a `DefinedOutputs*.txt` additional file compute theirs on every path.");

    internal static readonly DiagnosticDescriptor s_missingAccessorTarget = Rule(
        "TRZ3041", Categories.CSharp,
        "`UnsafeAccessor` names a member its target does not have",
        "`{0}` names {1} `{2}`, and `{3}` in `{4}` has none with that shape, so its first call throws",
        "An `UnsafeAccessor` binds at its first call, and only on the declaring type itself. The compiler checks neither name, kind, nor parameters, so a member a newer release renamed is found at run time alone.");

    internal static readonly DiagnosticDescriptor s_bypassedFactory = Rule(
        "TRZ3042", Categories.CSharp,
        "Constructor open beside a factory that refuses its arguments, make it private",
        "`{0}` can refuse arguments that the constructor of `{1}` accepts from equal callers, make that constructor private",
        "A factory returning `Fin`, `Validation`, `Either`, or `Option` states which arguments are valid. A constructor as accessible as its factory takes equal arguments with no check, so an invalid value can be built.");

    internal static readonly DiagnosticDescriptor s_teardownConstruction = Rule(
        "TRZ3043", Categories.CSharp,
        "Release creates the value it releases, test whether it was created",
        "`{0}` creates its value when nothing read it before, inside `{1}`, {2}",
        "`Lazy<T>.Value`, `ThreadLocal<T>.Value`, and a getter assigning through `??=` create the value on first read. Read inside a release they build a resource to release it.");

    internal static readonly DiagnosticDescriptor s_disposableProperty = Rule(
        "TRZ3044", Categories.CSharp,
        "Property creates a disposable on each read, make it a method",
        "`{0}` creates a `{1}` on every read and nothing tells the reader to dispose it, make it a method or keep one instance",
        "A property reads as stored state, so its readers neither dispose what it returns nor expect a new object per read. A `Create` method states both.");

    internal static readonly DiagnosticDescriptor s_namedValue = Rule(
        "TRZ3045", Categories.CSharp,
        "Switch with one arm that always matches, inline or declare the value",
        "`{0} switch` has one arm and it always matches, so it decides nothing, {1}",
        "A `switch` expression chooses between cases. One arm over `var`, a discard, or an open deconstruction only names a value, which a read in place or a local does without a pattern.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_unownedTemporary = Rule(
        "TRZ3046", Categories.CSharp,
        "Disposable created for one read inside a lambda, hold it under `using` or `use`",
        "`{0}` is created to read `{1}` and nothing can dispose it afterwards, hold it under `using` or `use`",
        "A disposable created as the receiver of a call or property has no name left to dispose it by. `CA2000` reports that form in a method body and not inside a lambda.");

    internal static readonly DiagnosticDescriptor s_nestingDepth = Rule(
        "TRZ3047", Categories.CSharp,
        "Fourth nesting level, rebuild the nested steps as one chain",
        "`{0}` opens a fourth nesting level, rebuild nested decisions, loops, or callbacks as one switch expression, query expression, or pipeline over their inputs",
        "Loops, `if` statements, `switch` statements and expressions with two arms, conditional expressions, and callbacks that branch each open a level inside their member. An `else if`, a conditional in another's false arm, a construct in a condition, and a lambda with one expression open none.");

    internal static readonly DiagnosticDescriptor s_droppedStructEdit = Rule(
        "TRZ3048", Categories.CSharp,
        "Struct method writes a copy, hold the value in a local first",
        "`{0}` writes a copy of `{1}` that nothing reads, hold `{1}` in a local, call `{0}` on it, and use that local",
        "A property read, a call result, a `readonly` field, and a `foreach` variable each give a copy of a struct. A method without `readonly` writes that copy, and nothing reads it once its result is dropped.");

    internal static readonly DiagnosticDescriptor s_arrowPlacement = Rule(
        "TRZ3050", Categories.CSharp,
        "Expression body arrow on the wrong line, move it",
        "`=>` of `{0}` sits on the wrong line, join a body that fits its signature line and start the next line with `=>` for any other",
        "Signature and body share one line when both end within `max_line_length` with their closing `;`. A body that spans lines, or passes that width, starts on the next line with `=>` one `indent_size` deeper than its declaration.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_typeNameText = Rule(
        "TRZ3101", Categories.CSharp,
        "Type name stored as text, store the type",
        "`{0}` stores a CLR type name in `{1}`, store the `Type` or value and render its name where a person reads it",
        "Records and errors hold a `Type` or value in place of a CLR type name, rendered where a person reads it, and a type converting implicitly from `string` holds text by design.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    internal static readonly DiagnosticDescriptor s_sentinel = Rule(
        "TRZ3102", Categories.CSharp,
        SentinelTitle,
        SentinelMessage,
        SentinelDescription);

    internal static readonly DiagnosticDescriptor s_sentinelRecord = Rule(
        "TRZ3103", Categories.CSharp,
        SentinelTitle,
        SentinelMessage,
        SentinelDescription,
        [WellKnownDiagnosticTags.CompilationEnd]);

    internal static readonly DiagnosticDescriptor s_capturedWrite = Rule(
        "TRZ3104", Categories.CSharp,
        "Callback value passed out through a captured write, return it in the result",
        "`{0}` passes a value out of a callback through a write outside its result, return that value from the callback",
        "Return callback values in the call's result instead of assigning captured locals or mutating captured collections and reading them afterward outside that callback. A field another member reads, or one another assembly can read, holds state that outlives the call and stays. An `Atom` or `Ref` that a failure or cleanup path reads (`Catch`, `@catch`, `MapFail`, `IfFail`, `Finally`, a `use` release, or a member `taraz.release_members` names) carries what a failed effect wrote, which no result holds. A local `Atom` or `Ref` that another member of the same returned value reads is that value's state and stays.");

    internal static readonly DiagnosticDescriptor s_nullForgiving = Rule(
        "TRZ3105", Categories.CSharp,
        "Null-forgiving operator on a nullable result, state the absence",
        "`{0}` silences a nullable result, {1}",
        "Members annotated to return null state that their result can be absent, and `!` on that result hides the absence until a later null dereference. Results an override or interface implementation passes to a host signature that bars null stay.");

    internal static readonly DiagnosticDescriptor s_trySibling = Rule(
        "TRZ3110", Categories.CSharp,
        "Throwing member with a `Try` sibling, call the `Try` form",
        "`{0}` throws where `{1}` returns the failure as data, call `{1}`",
        "A throwing parse, lookup, or read has a `Try` member of its type when both take equal inputs in order and its `out` type matches the result. A read under that pair's own `Contains` test stays.");

    internal static readonly DiagnosticDescriptor s_queryKeywordName = Rule(
        "TRZ3049", Categories.CSharp,
        "Query keyword named as a value read inside a query, rename it",
        "`{0}` names a query keyword, so a query reads it only as `@{0}`, rename it",
        "Inside a query expression `from`, `let`, `select`, `where`, `join`, `into`, `orderby`, `group`, `by`, `on`, `equals`, `ascending`, and `descending` are keywords, so a parameter, local, or lambda parameter of that name read inside one needs an `@` escape at every read.");

    internal static readonly DiagnosticDescriptor s_trySiblingAcross = Rule(
        "TRZ3111", Categories.CSharp,
        "Throwing wrapper declared in another file with a `Try` sibling, call the `Try` form",
        "`{0}` calls a wrapper that throws where `{1}` returns the failure as data, call `{1}`",
        "A call passing incoming values to a member of this assembly, declared in another file, whose body throws on the failure of its `Try` sibling calls that sibling. Builds report it once every file is read.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    internal static readonly DiagnosticDescriptor s_encodedHandoff = Rule(
        "TRZ3115", Categories.CSharp,
        "Raster handed over through an encoded image, copy the pixels",
        "`{0}` decodes pixels `{1}` encoded in the same code, copy pixels between both rasters",
        "Pixels pass between SkiaSharp, Eto, and System.Drawing rasters by pixel copy (`SKImage.FromPixelCopy`, `ReadPixels`, `Bitmap.Lock`), never through an image the same code encodes and decodes.");

    internal static readonly DiagnosticDescriptor s_trailingComma = Rule(
        "TRZ3117", Categories.CSharp,
        "Trailing comma out of place, end a list closing below its last element with one and a single-line list without",
        "`{0}` closes a {1} list, {2} the trailing comma of its last element",
        "Each list's own opening and closing tokens decide its trailing comma. A closing token on a line below its last element takes a comma, tokens sharing one line take none, and a closing token following its last element on that element's line takes either. Object, collection, array, and `with` initializers, collection expressions, anonymous objects, switch expressions, property patterns, and enums are lists.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_storedCollectionView = Rule(
        "TRZ3118", Categories.CSharp,
        "Copy or view of a held collection stored, derive it at each use",
        "`{0}` stores a copy or view of held collection `{1}`, derive the view from `{1}` at each use",
        "Instance fields and properties initialized, or assigned in a constructor, with `ToArray`, `AsSpan`, `ToImmutableArray`, `ToSeq`, a lone spread, or a `Memory` over another member of their type hold a second copy that drifts from its source. A record property redeclared over its own parameter, and a copy of a class parameter no member reads, hold the only one.");

    internal static readonly DiagnosticDescriptor s_statement = Rule(
        "TRZ3119", Categories.CSharp,
        "Imperative statement, write the expression form",
        "`{0}` is a {1}, write {2}",
        "Use queries and folds for traversal, expressions for decisions, and one binding per value. Direct buffer kernels keep their loop, and members fulfilling a host contract keep a loop or `if` around one call returning nothing.");

    internal static readonly DiagnosticDescriptor s_suppression = Rule(
        "TRZ3120", Categories.CSharp,
        "Diagnostic suppressed in source, fix the cause",
        "`{0}` suppresses {1} in place of fixing it, fix the cause its diagnostic names, or rebuild or delete a rule that flags correct code",
        "`#pragma warning disable` and `[SuppressMessage]` in source hide a finding at its site, where the cause gets fixed or a rule flagging correct code gets rebuilt where it is configured.");

    internal static readonly DiagnosticDescriptor s_queryBind = Rule(
        "TRZ3121", Categories.CSharp,
        "Query binds a value only to return it, call `Bind` or `SelectMany`",
        "`{0}` binds `{1}` only to return it, write `{2}.{3}({4} => {5})`",
        "Queries of 2 `from` clauses selecting their second range variable unchanged compile to `SelectMany` with an extra projection, where `Bind`, or `SelectMany` when no `Bind` applies, states the one continuation.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_foldedSum = Rule(
        "TRZ3122", Categories.CSharp,
        "Fold restates a sum, call `Sum`",
        "`{0}` restates a sum, write `{1}.Sum({2} => {3})`",
        "Seeded `Fold` and `Aggregate` restate `Sum` when its overload preserves the result type, zero seed, and accumulation. Checked integers, doubles, and decimals qualify when the selector keeps its original arithmetic.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_retriedEffect = Rule(
        "TRZ3123", Categories.CSharp,
        "Effect or resource built where a retry or race discards it, build it once",
        "`{0}` can discard a result of `{1}` and repeat its effects, keep the callback pure or initialize its resource once under a lock or `Lazy<T>`",
        "Atom and `Ref` transitions rerun after a conflicting write, and get-or-add factories (`ConcurrentDictionary`, `AtomHashMap`, `ImmutableInterlocked`, `LazyInitializer`, `Lazy` under `PublicationOnly`) run once per racing caller, so a transition or factory performing an effect or creating a disposable, or an eager value a get-or-add call can drop creating one, repeats the effect or leaks each losing resource.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    internal static readonly DiagnosticDescriptor s_degreesToRadians = Rule(
        "TRZ3124", Categories.CSharp,
        "Degrees converted to radians by a written factor, call `DegreesToRadians`",
        Replacement,
        "`DegreesToRadians` states the conversion and its direction, where a factor written by hand states neither.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_radiansToDegrees = Rule(
        "TRZ3125", Categories.CSharp,
        "Radians converted to degrees by a written factor, call `RadiansToDegrees`",
        Replacement,
        "`RadiansToDegrees` states the conversion and its direction, where a factor written by hand states neither.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_fill = Rule(
        "TRZ3126", Categories.CSharp,
        "Loop storing one value in each element, call `Fill`",
        Replacement,
        "`Fill` writes one value to every element in vector lanes, where a loop stores one element at a time behind a bounds check.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_saturatingConversion = Rule(
        "TRZ3127", Categories.CSharp,
        "Clamp to a type's bounds before a cast, call `CreateSaturating`",
        Replacement,
        "`CreateSaturating` clamps to the target range and converts in one call, where a clamp ahead of a cast restates bounds its type already has.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_staticAppKitState = Rule(
        "TRZ3128", Categories.CSharp,
        "AppKit state built in a static initializer, build it on the main thread",
        "`{0}` builds AppKit state through `{1}` in a static initializer, which runs on whichever thread first touches its type, build it on the main thread where it is read",
        "AppKit objects belong to the main thread, and a static initializer runs on whichever thread first touches its type, possibly before `NSApplication` exists. A static field or property whose initializer calls, creates, or reads an AppKit member builds that state there, and a lambda in the initializer defers it to its reader.");

    // --- [SUPPRESSIONS]

    internal static readonly SuppressionDescriptor s_nestedUnionCase = new(
        "TRZS1034",
        "CA1034",
        "A case nested in its union or assembly-owned abstract hierarchy is part of that type's public contract.");

    internal static readonly SuppressionDescriptor s_staticContract = new(
        "TRZS1033",
        "CA1033",
        "A static abstract interface member implemented explicitly is reached through the type parameter it constrains, never through a derived instance, so no derived type needs a visible member calling it.");

    internal static readonly SuppressionDescriptor s_generatedStatic = new(
        "TRZS1000",
        "CA1000",
        "Thinktecture generates static factories on generic types and calls the public static implementation of its validation error contract.");

    // --- [TEXTS]

    private const string FoldMessage = "Fold `{0}` into its one reader `{1}` and rebuild `{1}` around it";

    private const string SentinelTitle = "Sentinel stands for absence, state absence in the type";

    private const string SentinelMessage = "`{1}` stands for absence in `{0}`, state absence through `Option`, a nullable, or a case holding only the facts its path supplies";

    private const string SentinelDescription = "Absence is `Option`, a nullable, or a case holding only the facts its path supplies. A sentinel replaces absence when an empty fallback reaches a value by itself, an optional parameter's default is decoded as null or None, or a record receives a known missing value.";
}
