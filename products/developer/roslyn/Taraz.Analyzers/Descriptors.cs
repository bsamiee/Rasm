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
        "Classify `Error` values able to hold `ManyErrors` with `IsType` or `Filter` over casts, type tests, switch arms, or `GetType()`, one call per case type `E` where `GetType()` reads no type.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_validationRoundTrip = Rule(
        "TRZ1004", Categories.LanguageExt,
        "`Fin` round trip through `Validation`, delete both conversions",
        "`{0}` round-trips `Fin` through `Validation`, delete each `{1}()` and the closing `{2}()`",
        "Compose `Fin` operands as `Fin` over a parameterless `Validation` round trip, direct or through `Apply`, `Traverse`, or `TraverseM`.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_seqSpread = Rule(
        "TRZ1005", Categories.LanguageExt,
        "`Seq` accumulator copied per step, call `Add`",
        "`{0}` copies `{1}` on every step, write `{1}.Add({2})`",
        "`Seq` fold accumulators and loop locals append through `Add` in place of `[.. <seq>, <item>]`.",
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
        "`Option` to nullable outside its conversion member, call `ValueUnsafe` or `ToNullable` by element kind",
        "`Option` value `{0}` reaches a nullable outside its conversion member, write `{1}`",
        "An identity `Match`, `Case` cast, or presence test can restate `ValueUnsafe` for a reference element or `ToNullable` for a value element.",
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
        "`{0}` spells `Bind` as `Map` then `Flatten`, call `Bind` with a lambda return type over untyped parameters (`Fin<T> (x) => …`)",
        "LanguageExt `Map` over a one-parameter function followed by `Flatten` restates `Bind`, a lambda return type over untyped parameters binds the continuation once against the `Bind` overloads.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_catchPredicate = Rule(
        "TRZ1013", Categories.LanguageExt,
        "`Catch` predicate bypassed by an evaluated failure, apply it through `@catch`",
        "`Catch` ignores its predicate for an evaluated failure, use `| @catch(...)`",
        "`IO` failure cases bypass the predicate passed to `Catch`, the catch operator applies the predicate before invoking recovery.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_atomUnderLock = Rule(
        "TRZ1015", Categories.LanguageExt,
        "Atom written under a lock on an unshared gate",
        "`{0}` uses a lock on an unshared gate, remove the lock and keep the atom update",
        "Atom updates under a lock or monitor on a fresh gate used only by that acquisition and release gain no synchronization.");

    internal static readonly DiagnosticDescriptor s_errorMessageMatch = Rule(
        "TRZ1017", Categories.LanguageExt,
        "Failure classified by message text, classify by type or code",
        "`{0}` is classified by its message text, classify it through `IsType<E>()`, `HasException<E>()`, or an `is` pattern, `HasCode(ErrorCodes.<code>)` for a LanguageExt failure",
        "Comparisons, pattern tests, and string searches over the `Message` or `ToString()` text of an `Error` or `Exception` break when the text changes, a type or code test reads what the failure is.");

    internal static readonly DiagnosticDescriptor s_errorMessageTemplate = Rule(
        "TRZ1018", Categories.LanguageExt,
        "Error message holds an unfilled placeholder, interpolate the value",
        "Error message `{0}` holds a `{{Name}}` placeholder nothing fills, write an interpolated string `$\"...\"`, inside `string.Create(CultureInfo.InvariantCulture, $\"...\")` where a number formats",
        "`Error.New`, `Expected`, `Exceptional`, and records deriving from them pass their message through unformatted, so a literal `{Name}` placeholder reaches the reader as written.");

    internal static readonly DiagnosticDescriptor s_finInEffect = Rule(
        "TRZ1019", Categories.LanguageExt,
        "Result value inside an effect, fail through the effect",
        "`{0}` holds failure in a result value beside the effect failure channel, return `IO<A>` or `Eff<RT, A>`, lift `Fin` or `Either` through `IO.lift` and `Validation` or `Try` through `ToFin`, and leave `FinT<IO>` `Apply` and `Traverse`, which run effects concurrently and join errors, through `.Run().As().Bind(IO.lift)`",
        "`IO<Fin<A>>`, `Eff<RT, Validation<E, A>>`, and their `K` forms carry 2 failure channels, so callers test the inner result beside the failure the effect already raises.");

    internal static readonly DiagnosticDescriptor s_optionalFailureField = Rule(
        "TRZ1020", Categories.LanguageExt,
        "Stored flag repeats the failure outcome",
        "`{0}` and `{1}` store one outcome twice, store a `Fin<T>` or a union with one case per result state",
        "Store one result when a Boolean member copies another member's result case or decides whether it holds an error, and both members are fixed at initialization.");

    internal static readonly DiagnosticDescriptor s_readThenSwap = Rule(
        "TRZ1022", Categories.LanguageExt,
        "Atom read before a separate write, read inside one transition",
        "`{2}` on `{0}` depends on the separate read `{1}`, derive the update inside one `Swap`, `SwapKey`, or `atomicIO` transaction",
        "An update based on a separate read of the same atom can overwrite changes between the read and the update.");

    internal static readonly DiagnosticDescriptor s_thrownFailureInLift = Rule(
        "TRZ1023", Categories.LanguageExt,
        "Fallible value unwrapped where its failure can be returned, bind it",
        "`{0}` throws a failure its function can return as `{1}`, return `{2}` or bind it through `from <x> in {2}` or `Bind`",
        "Unwraps that throw on failure (`ThrowIfFail`, `Run`, `RunUnsafe`, `IfFail` with a throwing handler) of a `Fallible` carrier, inside a function returning a result or effect, or inside a thunk whose consumer has an overload taking a function returning the carrier (`IO.lift`, `Try.lift`), turn an expected failure into an exception caught as `Exceptional`.");

    internal static readonly DiagnosticDescriptor s_quadraticTraversal = Rule(
        "TRZ1027", Categories.LanguageExt,
        "`Seq.TraverseM` over `IO` builds a quadratic chain of binds",
        "`{0}` wraps every earlier step again. Use an ordered, linear traversal that shares the `IO` environment",
        "Await each step once, in order, in the same environment. Stop at the first failure or cancellation and preserve the scope of acquired resources.");

    internal static readonly DiagnosticDescriptor s_triedDispose = Rule(
        "TRZ1024", Categories.LanguageExt,
        "Release run through `Try`, acquire through `use`",
        "`{0}` releases `{1}` through `Try`, acquire through `use` and release at the owning `Bracket`, `Finally(IO.lift(<release>))` for a release holding no handle",
        "`Try.lift(<dispose>).Run()` discards the release failure and runs the release wherever the call sits, where `use` ties the release to the effect owning the resource.");

    internal static readonly DiagnosticDescriptor s_skippedFinalizer = Rule(
        "TRZ1025", Categories.LanguageExt,
        "Evaluated IO failure skips its finalizer",
        "`Finally` skips this evaluated failure. Register the cleanup with `use` in the owning `Bracket`, or defer the failing operation before attaching the finalizer.",
        "`IO.fail` and a direct lift of a failed `Fin` or `Either` create evaluated failures. `Map`, `Bind`, and other operations can forward that failure without registering a finalizer.");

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
        "Each accepting path through the validation hook must exclude both infinities when it bounds a floating value.");

    internal static readonly DiagnosticDescriptor s_enumScan = Rule(
        "TRZ1108", Categories.Thinktecture,
        "Smart enum items scanned for a key, call the generated lookup",
        "`{0}` searches `{1}.Items` by its key, call `{1}.TryGet(<key>, out var <item>)` or `{1}.Get(<key>)` for a required key",
        "A search of `Items` repeats generated lookup when it checks an unchanged key with the smart enum's equality comparer.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_spanKeyLookup = Rule(
        "TRZ1109", Categories.Thinktecture,
        "Smart enum key copied to a string",
        "Pass the character span directly to `{0}`",
        "A generated smart enum can search its frozen lookup directly using a character span with the default or a built-in equality comparer.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_memberPathMapping = Rule(
        "TRZ1301", Categories.Mapperly,
        "Mapping method returns a source member path, map the property",
        "Mapping method returns source member path `{0}`, use `MapProperty` to state the full source path on the generated mapping",
        "An explicit member mapping that only reads a source member path can declare that path directly through `MapProperty`.");

    internal static readonly DiagnosticDescriptor s_wrappedMappingResult = Rule(
        "TRZ1302", Categories.Mapperly,
        "Mapping method builds or unwraps a result, map success types",
        "Mapping method builds or unwraps a result through `{0}`, map success types and call the mapping inside `Map`, `Bind`, or a traversal at the boundary",
        "Mappings in a `[Mapper]` class map success values, so a mapping returning or taking a LanguageExt result or effect, unwrapping one, or throwing moves failure into a layer that only reshapes data.");

    internal static readonly DiagnosticDescriptor s_redundantMemberMapping = Rule(
        "TRZ1303", Categories.Mapperly,
        "Explicit property mapping repeats Mapperly’s naming convention",
        "Mapperly already maps `{0}` to `{1}` by name, remove the explicit mapping",
        "A direct `MapProperty` assignment without conversion options is redundant when the mapper already resolves the same members under its naming strategy.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_singleReader = Rule(
        "TRZ3001", Categories.CSharp,
        "Private member with one reader, fold it into the reader",
        FoldMessage,
        "Inline private constants and `Contains` sets their type reads once when inlining keeps each name word, and fold private members with one read into the reader, block-bodied, generic, and async methods included, substituting inferred type arguments and inlining awaits.",
        [WellKnownDiagnosticTags.CompilationEnd, Fixed]);

    internal static readonly DiagnosticDescriptor s_coveredCatchAll = Rule(
        "TRZ3002", Categories.CSharp,
        "Catch-all arm over covered enum, delete the arm",
        "Catch-all arm over `{0}` matches no declared member, delete the arm",
        "Switch expressions over non-`[Flags]` enums with arms naming every member hold no catch-all arm.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_fallbackCatchAll = Rule(
        "TRZ3004", Categories.CSharp,
        "Catch-all arm or fallback branch over enum, name each member",
        "Catch-all arm or fallback branch over `{0}` maps {1} to one result, name {1} in switch arms joined by `or` per shared result",
        "Switch expressions over non-`[Flags]` enums name every member in arms joined by `or` with no catch-all arm, and `==` or `is` chains over one enum value end in no fallback branch once 2 tests or all members but one are named.");

    internal static readonly DiagnosticDescriptor s_typeParameterTest = Rule(
        "TRZ3007", Categories.CSharp,
        "Type test on a type parameter, declare a static virtual member",
        "`{0}` tests `{1}` for concrete `{2}`, declare behavior as a static virtual member of the `{1}` constraint",
        "Static virtual constraint members replace type-parameter tests (pattern, `is`, `as`, `typeof` equality outside external overrides) for concrete project types.");

    internal static readonly DiagnosticDescriptor s_shadowedName = Rule(
        "TRZ3009", Categories.CSharp,
        "Qualified name around a project declaration, rename the declaration",
        "`{0}` is qualified around project declaration `{1}`, rename `{1}` and import `{2}`",
        "Rename each project type, member, parameter, or local shadowing a package or statically imported name, then import its owner.");

    internal static readonly DiagnosticDescriptor s_qualifiedName = Rule(
        "TRZ3010", Categories.CSharp,
        "Qualified name with no clash, import and write the simple name",
        "`{0}` clashes with nothing in scope, import `{1}` and write `{2}`",
        "Import package namespaces and write simple names when no namespace type clashes with project declarations or file simple names.",
        [Fixed]);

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
        "Alias declaration, use the original name or type shape",
        "`{0}` declares an alias, use the original name or type shape and resolve conflicts at the declaration or reference",
        "Use the declared name or the original type shape. Resolve collisions in source declarations, namespace imports, or assembly references.");

    internal static readonly DiagnosticDescriptor s_foldedMember = Rule(
        "TRZ3015", Categories.CSharp,
        "Member with one reader in the assembly, fold it into the reader",
        FoldMessage,
        "Fold each non-private method, computed property, constant, and static read-only field no other assembly can read into its one reader, counted across every file of the compilation, generated code included, when every member and constructor parameter its body reads is accessible from the reader, each receiver and argument the read passes is a constant, an unwritten local or parameter, or a pure expression a pure body reads once outside a branch, loop, or lambda, no `[CallerArgumentExpression]` text the body captures changes, and a static read-only field holds a constant or its reader runs once in a static initializer.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    internal static readonly DiagnosticDescriptor s_defaultComparison = Rule(
        "TRZ3016", Categories.CSharp,
        "Type parameter `default` read as absence, return `Option`",
        "`{0}` reads the `default` of a type parameter as absence, return absence from the producer as `Option<A>` and match `None`",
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
        "Loops testing their state for equality with the last pass never reach a fixed point when each pass constructs the next state around the previous one.");

    internal static readonly DiagnosticDescriptor s_aliasQualifier = Rule(
        "TRZ3022", Categories.CSharp,
        "Global namespace qualifier, import the name",
        "`{0}` uses the global namespace qualifier, resolve namespace and type conflicts at their owning declarations and import the required type or namespace with `using`",
        "Import the intended namespace where it resolves directly, and rename a source declaration that hides it. A name a reference hides keeps its qualifier.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_quantityProjection = Rule(
        "TRZ3033", Categories.CSharp,
        "Quantity materialized for its scalar value alone",
        "Read the converted value directly with `{0}`",
        "The typed UnitsNet scalar conversion uses the same converter without constructing another quantity whose unit is discarded.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_windowProjection = Rule(
        "TRZ3030", Categories.CSharp,
        "Sliding windows allocated for immediate projections",
        "Pass the projection to `Window` and reuse one buffer across the traversal",
        "SuperLinq's span-selector overload computes each result without allocating a separate list for every full window.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_coalescedStream = Rule(
        "TRZ3029", Categories.CSharp,
        "Pooled stream coalesced for a whole-payload operation",
        "Use `GetReadOnlySequence()` to {0} without coalescing the pooled blocks",
        "RecyclableMemoryStream can read its blocks as a sequence. A payload snapshot needs only the copy into its final array. An incremental digest can append each segment within the stream lifetime.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_kdTreeCosine = Rule(
        "TRZ3036", Categories.CSharp,
        "Cosine distance invalidates k-d tree pruning",
        "Use a coordinate-monotone metric so the k-d tree cannot prune the nearest point",
        "Supercluster's k-d tree measures distance to the coordinate-clamped point of each subtree. Cosine distance at that point is not a lower bound for distances inside the subtree.");

    internal static readonly DiagnosticDescriptor s_graphPartition = Rule(
        "TRZ3028", Categories.CSharp,
        "Graph materialized solely for its connected components",
        "`{0}` retains every edge only to find connected components, union the pairs with `ForestDisjointSet<T>`",
        "A local undirected graph used solely for a partition allocates adjacency that a disjoint set does not need. Register isolated vertices, union each pair, and derive component labels in input order.");

    internal static readonly DiagnosticDescriptor s_integralParity = Rule(
        "TRZ3027", Categories.CSharp,
        "Parity test false for negative odd numbers, use the numeric predicate",
        "`{0}` is wrong for a negative odd `{3}`, whose remainder is -1, write `{1}.{2}({3})`",
        "The remainder of a negative odd number is -1, so a comparison with 1 answers as if the number were even. `IsOddInteger` and `IsEvenInteger` read the low bit.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_svdVectors = Rule(
        "TRZ3026", Categories.CSharp,
        "Singular vectors computed without a reader",
        "Pass `computeVectors: false` to `Svd` when only singular values are used",
        "Math.NET can compute singular values without updating singular vectors. Rank, condition number, and spectral norm only need the singular values.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_tensorPredicate = Rule(
        "TRZ3032", Categories.CSharp,
        "Numeric predicate restated over a contiguous buffer",
        "Call `TensorPrimitives.{0}` over the numeric span{1}",
        "A tensor predicate applies the same built-in numeric test across a span without copying it or creating an enumerable and a predicate delegate.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_derivativeElement = Rule(
        "TRZ3035", Categories.CSharp,
        "Derivative array copied for one coefficient",
        "Read the coefficient with HyperJet's `{0}` member",
        "HyperJet exposes individual gradient and Hessian coefficients on fixed-size dual numbers. Reading one coefficient directly avoids copying the entire derivative into an array.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_advancedBufferView = Rule(
        "TRZ3025", Categories.CSharp,
        "Writable buffer view used after advance",
        "`{0}` still points to a view acquired before `Advance`, finish writing before advancing or obtain a fresh view",
        "An IBufferWriter<T> commits the current write when it advances. Later writes use a new view from the writer.");

    internal static readonly DiagnosticDescriptor s_borrowedMemoryEscape = Rule(
        "TRZ3024", Categories.CSharp,
        "Borrowed memory escapes its owner",
        "`{0}` borrows memory from an owner disposed before the return completes, use it inside the lifetime or return an owned copy",
        "Memory and span views share the buffer of their owner. Returning a view from an owning using scope releases the buffer before the caller can read it.");

    internal static readonly DiagnosticDescriptor s_forwardingMethod = Rule(
        "TRZ3023", Categories.CSharp,
        "Forwarding method, call the target directly",
        "`{0}` forwards its arguments unchanged to `{1}`, call `{1}` directly",
        "A nonpublic static method adds indirection when it only forwards its parameters to another type and each call binds directly to the same target.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    internal static readonly DiagnosticDescriptor s_duplicateBody = Rule(
        "TRZ3037", Categories.CSharp,
        "Repeated method implementation",
        "`{0}` repeats the implementation of `{1}`, share the implementation",
        "Nonpublic methods in the same type need one implementation when their signatures and bound operations agree after renaming parameters and locals.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    internal static readonly DiagnosticDescriptor s_staleInitializer = Rule(
        "TRZ3038", Categories.CSharp,
        "Derived record member stored at construction, compute it from the members",
        "`{0}` is computed from `{1}` once and copied by `with`, so a copy with another `{1}` keeps the old value, compute it on read",
        "A `with` expression copies every field and then sets the named properties. An initializer does not run again, so a member initialized from a positional parameter keeps the value of the record it was copied from.",
        [Fixed, WellKnownDiagnosticTags.CompilationEnd]);

    internal static readonly DiagnosticDescriptor s_widenedProduct = Rule(
        "TRZ3039", Categories.CSharp,
        "Integer result widened after it overflowed, widen an operand",
        "`{0}` is computed in `{1}` and widened to `{2}` afterwards, so it overflows or wraps first, widen an operand",
        "C# computes a product or shift in the type of its operands. A conversion to a wider integer applies to the finished value and cannot restore the bits it lost.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_droppedOutcome = Rule(
        "TRZ3040", Categories.CSharp,
        "Outcome of a call dropped while its `out` object is dereferenced, test the outcome",
        "`{0}` answers whether it worked and the answer is dropped, so `{1}` is null and dereferenced after a failure, test the answer first",
        "A call returning `bool` beside an `out` object of an assembly without nullable annotations leaves that object null when it fails, and no compiler warning names the member read that then throws.");

    internal static readonly DiagnosticDescriptor s_missingAccessorTarget = Rule(
        "TRZ3041", Categories.CSharp,
        "`UnsafeAccessor` names a member its target does not have",
        "`{0}` names {1} `{2}`, and `{3}` in `{4}` has none with that shape, so its first call throws",
        "The runtime binds an `UnsafeAccessor` at its first call, and only on the declaring type itself. The compiler checks neither name, kind, nor parameters, so a member a newer release renamed is found at run time alone.");

    internal static readonly DiagnosticDescriptor s_bypassedFactory = Rule(
        "TRZ3042", Categories.CSharp,
        "Constructor open beside a factory that refuses its arguments, make the constructor private",
        "`{0}` can refuse these arguments, and the constructor of `{1}` accepts them from the same callers, make the constructor private",
        "A factory returning `Fin`, `Validation`, `Either`, or `Option` states which arguments are valid. A constructor as accessible as the factory takes the same arguments with no check, so an invalid value can be built.");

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
        "Switch whose only arm always matches, inline or declare the value",
        "`{0} switch` has one arm and it always matches, so it decides nothing, {1}",
        "A `switch` expression chooses between cases. One arm over `var`, a discard, or an open deconstruction only names a value, which a read in place or a local does without a pattern.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_unownedTemporary = Rule(
        "TRZ3046", Categories.CSharp,
        "Disposable created for one read inside a lambda, hold it under `using` or `use`",
        "`{0}` is created to read `{1}` and nothing can dispose it afterwards, hold it under `using` or `use`",
        "A disposable whose creation is the receiver of a call or property has no name left to dispose it by. `CA2000` reports the form in a method body and not inside a lambda.");

    internal static readonly DiagnosticDescriptor s_nestingDepth = Rule(
        "TRZ3047", Categories.CSharp,
        "Fourth nesting level, rebuild the nested steps as one chain",
        "`{0}` opens a fourth nesting level, rebuild nested decisions, loops, or callbacks as one switch expression, query expression, or pipeline over their inputs",
        "Loops, `switch` statements and expressions, `if` statements, conditional expressions, and callbacks holding more than one statement or a branch each open a level inside the member declaring them. An `else if`, a conditional in another's false arm, a one-arm `var` switch, a construct in a condition or governing expression, and a conditional with an arm holding no value (`null`, `default`, `[]`, a zero enum member, `None`, or a collection type's own `Empty`) open none.");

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
        "`{0}` passes a value out of a callback through a write outside its result",
        "Return callback values in the call's result instead of assigning captured locals or mutating captured collections and reading them afterward outside the callback that wrote them.");

    internal static readonly DiagnosticDescriptor s_nullForgiving = Rule(
        "TRZ3105", Categories.CSharp,
        "Null-forgiving operator on a nullable result, lift the absence",
        "`{0}` silences a nullable result, lift it through `Optional` into `Option` or `Fin` with the failure it stands for",
        "Members annotated to return null state that their result can be absent. `!` on that result hides the absence and fails later with a null dereference; `Optional(...)` names the outcome. Results an override or interface implementation passes to a host signature that cannot carry null are exempt.");

    internal static readonly DiagnosticDescriptor s_trySibling = Rule(
        "TRZ3110", Categories.CSharp,
        "Throwing member with a `Try` sibling, call the `Try` form",
        "`{0}` throws where `{1}` returns the failure as data, call `{1}`",
        "A callable `Try` counterpart exposes a rejected input as data at an unchecked lookup, parse, or binary read. A source member shows the same contract when it delegates to the counterpart and throws on failure.");

    internal static readonly DiagnosticDescriptor s_encodedHandoff = Rule(
        "TRZ3115", Categories.CSharp,
        "Raster handed over through an encoded image, copy the pixels",
        "`{0}` decodes pixels `{1}` encoded in the same code, copy the pixels between the rasters",
        "Pixels pass between SkiaSharp, Eto, and System.Drawing rasters by pixel copy (`SKImage.FromPixelCopy`, `ReadPixels`, `Bitmap.Lock`), never through an image the same code encodes and decodes.");

    internal static readonly DiagnosticDescriptor s_trailingComma = Rule(
        "TRZ3117", Categories.CSharp,
        "Trailing comma out of place, end a list closing below its last element with one and a single-line list without",
        "`{0}` closes a {1} list, {2} the trailing comma of its last element",
        "Each list's own opening and closing tokens decide its trailing comma: one whose closing token sits on a line below its last element ends that element with a comma, one whose tokens share a line ends without one, and one whose closing token follows its last element on that element's line takes either. Object, collection, array, and `with` initializers, collection expressions, anonymous objects, switch expressions, property patterns, and enums are lists.",
        [Fixed]);

    internal static readonly DiagnosticDescriptor s_storedCollectionView = Rule(
        "TRZ3118", Categories.CSharp,
        "Copy or view of a held collection stored, derive it at each use",
        "`{0}` stores a copy or view of held collection `{1}`, derive the view from `{1}` at each use",
        "Instance fields and properties initialized, or assigned in a constructor, with `ToArray`, `AsSpan`, `ToImmutableArray`, `ToSeq`, a lone spread, or a `Memory` over another member of the same type hold a second copy that drifts from the first. A record property redeclared over its own parameter, and a copy of a class parameter no member reads, hold the only one.");

    internal static readonly DiagnosticDescriptor s_statement = Rule(
        "TRZ3119", Categories.CSharp,
        "Imperative statement, write the expression form",
        "`{0}` is a {1}, write {2}",
        "Use queries and folds for traversal, expressions for decisions, and one binding per value. Direct buffer kernels keep their loop and the state its writes need.");

    internal static readonly DiagnosticDescriptor s_suppression = Rule(
        "TRZ3120", Categories.CSharp,
        "Diagnostic suppressed in source, fix the cause",
        "`{0}` suppresses {1} in place of fixing it, fix the cause the diagnostic names, or rebuild or delete the rule when it flags correct code",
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
        "`{0}` can discard the result of `{1}` and repeat its effects. Keep the callback pure or initialize the resource once under a lock or `Lazy<T>`",
        "Atom and `Ref` transitions rerun after a conflicting write, and get-or-add factories (`ConcurrentDictionary`, `AtomHashMap`, `ImmutableInterlocked`, `LazyInitializer`, `Lazy` under `PublicationOnly`) run once per racing caller, so a transition or factory performing an effect or creating a disposable, or an eager value a get-or-add call can drop creating one, repeats the effect or leaks each losing resource.");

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
