using System.Collections.Immutable;
using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.CodeFixes;
using Microsoft.CodeAnalysis.CSharp;
using Microsoft.CodeAnalysis.CSharp.Syntax;
using Microsoft.CodeAnalysis.Diagnostics;
using Microsoft.CodeAnalysis.Operations;
using Taraz.CSharp;
using Taraz.CSharp.LanguageExt;

namespace Taraz;

// --- [MODELS] --------------------------------------------------------------------------

internal static partial class Descriptors {

    // --- [LANGUAGE_EXT]

    public static readonly DiagnosticDescriptor ResultLift = Create(
        "TRZ1001", nameof(CSharp.LanguageExt),
        "Explicit result lift, write the value",
        "`{0}` restates implicit conversion of `{1}` to `{2}`, write `{1}`",
        "The result type already defines the required implicit conversion. Removing the explicit lift must preserve inference, the converted value and all surrounding overloads.",
        [Fixable]);

    public static readonly DiagnosticDescriptor ErrorTypeTest = Create(
        "TRZ1003", nameof(CSharp.LanguageExt),
        "Type or code test on `Error`, search every accumulated error",
        "`{0}` misses errors inside `ManyErrors`, call `{1}.{2}` or read each one through `{1}.FoldM(...)`",
        "ManyErrors holds accumulated failures under its own type and code, and Head returns the first of them. IsType and Is search every level, and FoldM visits each error. " +
            "A compile-time name, a known leaf, and a value with a Count below two need no search.");

    public static readonly DiagnosticDescriptor ValidationRoundTrip = Create(
        "TRZ1004", nameof(CSharp.LanguageExt),
        "`Fin` round trip through `Validation`, delete both conversions",
        "`{0}` round-trips `Fin` through `Validation`, delete each `{1}()` and the closing `{2}()`",
        "Fin values can compose directly through Apply, Traverse or TraverseM. Remove the matching conversions together when the caller does not capture the expression.",
        [Fixable]);

    public static readonly DiagnosticDescriptor SeqSpread = Create(
        "TRZ1005", nameof(CSharp.LanguageExt),
        "Accumulator copied on every step",
        "`{0}` copies `{1}` on every step to add `{2}`, {3}",
        "Building a new collection from the accumulator copies every prior item on each step. Add and Cons grow a Seq in place of a copy, and other collections are assembled once from their parts.",
        [Fixable]);

    public static readonly DiagnosticDescriptor RedundantNarrowing = Create(
        "TRZ1007", nameof(CSharp.LanguageExt),
        "Redundant `As` or downcast operator, delete the narrowing",
        "`{0}` narrows `{1}` to itself, write `{2}`",
        "A conversion to K followed by a narrowing to the original carrier adds no information. Keep the original syntax when an expression tree or caller observes it.",
        [Fixable]);

    public static readonly DiagnosticDescriptor OptionHandlerPassed = Create(
        "TRZ1008", nameof(CSharp.LanguageExt),
        "`Match` passing one case through, call the one-handler member",
        "`{0}` returns `{1}` value unchanged, write `{2}`",
        "A Match that returns one case unchanged can use the one-handler overload when its argument and result match, including nested nullable annotations.",
        [Fixable]);

    public static readonly DiagnosticDescriptor OptionHandlerNullable = Create(
        "TRZ1009", nameof(CSharp.LanguageExt),
        "Read the nullable value of an `Option` directly",
        "`{0}` is unwrapped by hand, write `{1}`",
        "An Option with a null fallback can use ToNullable for a value type or ValueUnsafe for a reference type. " +
            "Case returns object, so a pattern over it compiles for a type the Option never holds, and Match keeps the element type. " +
            "Lifting the default of a nonnullable value type preserves the value.",
        [Fixable]);

    public static readonly DiagnosticDescriptor LiftedContinuation = Create(
        "TRZ1011", nameof(CSharp.LanguageExt),
        "`IO.lift` thunk, `IO.pure` value, or `Pure` value lifting what is already evaluated, write the value",
        "`{1}` lifts what `{0}` already evaluates, write `{2}`",
        "Use Map or a query let for a calculation that can move without changing observable work. A continuation lifting an unchanged Fin or Either can lift that value directly.",
        [Fixable]);

    public static readonly DiagnosticDescriptor MapFlatten = Create(
        "TRZ1012", nameof(CSharp.LanguageExt),
        "`Map` then `Flatten`, call `Bind`",
        "`{0}` writes `Bind` as `Map` then `Flatten`, call `Bind` with that function",
        "Bind combines mapping and flattening when the one-argument selector binds to a LanguageExt overload with the original return type.",
        [Fixable]);

    public static readonly DiagnosticDescriptor CatchPredicate = Create(
        "TRZ1013", nameof(CSharp.LanguageExt),
        "`Catch` predicate bypassed by an evaluated failure, apply it through `@catch`",
        "`Catch` ignores its predicate for an evaluated failure, write `| @catch(...)`",
        "An evaluated IO failure can skip the predicate on Catch. Compose the matching recovery with the choice operator, preserving argument order.",
        [Fixable]);

    public static readonly DiagnosticDescriptor UnsharedGate = Create(
        "TRZ1015", nameof(CSharp.LanguageExt),
        "Lock on a gate no other call can take",
        "`{0}` is a new gate on every call, so its lock excludes nobody, lock a gate held in a field or delete the lock",
        "A gate created and locked inside one call is unreachable from any other thread. A gate captured by a callback or passed to another member can be shared.");

    public static readonly DiagnosticDescriptor ErrorMessageMatch = Create(
        "TRZ1017", nameof(CSharp.LanguageExt),
        "Failure classified by message text, classify by type or code",
        "Message text of `{0}` decides a branch, classify it through {1}",
        "Message text changes with localization and formatting. " +
            "Select a failure by type or code even when its message reaches a comparison through a transformation, interpolation or local.");

    public static readonly DiagnosticDescriptor ErrorMessageTemplate = Create(
        "TRZ1018", nameof(CSharp.LanguageExt),
        "Error message holds an unfilled placeholder, interpolate the value",
        "Error message `{0}` holds a `{{Name}}` placeholder nothing fills, " +
            "write an interpolated string `$\"...\"`, inside `string.Create(CultureInfo.InvariantCulture, $\"...\")` where a number formats",
        "LanguageExt stores an error message verbatim. Interpolate named values in the message argument. Other constructor arguments and escaped braces can be literal.");

    public static readonly DiagnosticDescriptor FinInEffect = Create(
        "TRZ1019", nameof(CSharp.LanguageExt),
        "Result value inside an effect, fail through the effect",
        "`{0}` holds failure in a result value beside the effect failure channel, return `IO<A>` or `Eff<RT, A>`, " +
            "lift `Fin` or `Either` through `IO.lift` and `Validation` or `Try` through `ToFin`, and leave `FinT<IO>` `Apply` and `Traverse`, " +
            "which run effects concurrently and join errors, through `.Run().As().Bind(IO.lift)`",
        "IO and Eff already carry failure. A result inside either effect creates another failure channel. An Option can still represent a successful search with no match.");

    public static readonly DiagnosticDescriptor OptionalFailureField = Create(
        "TRZ1020", nameof(CSharp.LanguageExt),
        "Stored flag repeats the failure outcome",
        "`{0}` and `{1}` store one outcome twice, store {2}",
        "A stored flag restates failure when every constructor derives both from the same value. An earlier snapshot of mutable state can hold independent information.");

    public static readonly DiagnosticDescriptor ReadThenSwap = Create(
        "TRZ1022", nameof(CSharp.LanguageExt),
        "Atom read before a separate write, read inside one transition",
        "`{1}` is read apart from `{2}` on `{0}`, so a write between them is lost, read inside one `Swap`, `SwapKey`, or `atomicIO` transaction",
        "A transition using a prior read of the same cell can overwrite concurrent changes, and a release after an unconditional write misses every value written in between. " +
            "Derive the next value from the input supplied to the transition.");

    public static readonly DiagnosticDescriptor ThrownFailureInLift = Create(
        "TRZ1023", nameof(CSharp.LanguageExt),
        "Fallible value unwrapped where its failure can be returned, bind it",
        "`{0}` throws a failure its function can return as `{1}`, return `{2}` or bind it through `from <x> in {2}` or `Bind`",
        "Unwrapping a fallible carrier or throwing inside its failure handler bypasses the available result channel. " +
            "Preserve the failure unless the branch already establishes success.");

    public static readonly DiagnosticDescriptor TriedDispose = Create(
        "TRZ1024", nameof(CSharp.LanguageExt),
        "Release run through `Try`, acquire through `use`",
        "`{0}` releases `{1}` through `Try`, acquire it through `use` and close its scope with `Bracket()`",
        "A Try that performs only disposal wraps resource cleanup in a separate computation. Give the owning scope responsibility for releasing a resource its member creates.");

    public static readonly DiagnosticDescriptor DiscardedValue = Create(
        "TRZ1029", nameof(CSharp.LanguageExt),
        "Value computed for `>>` to drop, delete the computation",
        "`{0}` computes a value with no effect that `>>` drops for its right operand, write `{1}`",
        "A LanguageExt right shift that keeps the right value can drop a pure left lift or projection. " +
            "Preserve work that could throw, invoke user code or produce the retained value.",
        [Fixable]);

    public static readonly DiagnosticDescriptor IndexedIter = Create(
        "TRZ1026", nameof(CSharp.LanguageExt),
        "Indexed `Iter` over a foldable passes index 0, iterate its `Iterable`",
        Replacement,
        "The indexed Foldable operation can supply zero on every call. Iterate through ToIterable to pass each element with its advancing index.",
        [Fixable]);

    public static readonly DiagnosticDescriptor QuadraticTraversal = Create(
        "TRZ1027", nameof(CSharp.LanguageExt),
        "Chain of binds wraps every earlier step again",
        "`{0}` wraps every earlier step again, {1}",
        "A sequential TraverseM of Seq under IO repeatedly wraps prior steps, and a Trampoline step that returns a pure value after recursion unwinds on the call stack. " +
            "Use one ordered traversal sharing the same execution environment, or return More from Bind.");

    public static readonly DiagnosticDescriptor EarlyRun = Create(
        "TRZ1028", nameof(CSharp.LanguageExt),
        "Effect run inside another effect, bind it",
        "`{0}` runs an effect inside `{1}` under a new environment, so cancellation and resources of its caller never reach it, bind it through `from <x> in <effect>` or `Bind`",
        "An inner Run without an environment starts another execution scope. Bind the computation or pass the environment of the enclosing effect.");

    public static readonly DiagnosticDescriptor DroppedRelease = Create(
        "TRZ1031", nameof(CSharp.LanguageExt),
        "Resource leaked by `BracketFail`, close its scope with `Bracket`",
        "`{0}` registers a release `BracketFail` drops on success, and nothing outside its scope holds the `{1}`, close the scope with `Bracket()`",
        "BracketFail releases resources on failure alone. Use it to hand a resource to its next owner, and Bracket where every read of the resource stays inside its scope.");

    public static readonly DiagnosticDescriptor SynchronousRelease = Create(
        "TRZ1032", nameof(CSharp.LanguageExt),
        "Asynchronous release blocks a thread at the end of its `Bracket`",
        "`{0}` registers `{1}.DisposeAsync`, and `Bracket` blocks its thread until it completes, open the `{1}` with `await using` inside one `IO.liftVAsync`",
        "Resources run every release synchronously, so a DisposeAsync that awaits holds the thread until it completes. Await the release in the asynchronous operation that uses the resource.");

    public static readonly DiagnosticDescriptor LeaseIdentity = Create(
        "TRZ1033", nameof(CSharp.LanguageExt),
        "Release registered under a value equal to every other of its type",
        "`{0}` registers its release under a `{1}`, and equal values share one registration, so a second release never runs, acquire `new object()` as its key",
        "Resources keys each release by the acquired value and ignores a key it already holds. Unit and other structs without fields are always equal, so one release per scope survives.");

    public static readonly DiagnosticDescriptor UnjoinedRace = Create(
        "TRZ1034", nameof(CSharp.LanguageExt),
        "Race returns while a losing branch still uses a released resource",
        "`{0}` returns at its first result while other branches still use `{1}`, cancel and await each branch before releasing it",
        "WhenAny and awaitAny complete with the first branch and never wait for the rest. A resource released after the race must outlive every branch that reads it.");

    public static readonly DiagnosticDescriptor StagedRelease = Create(
        "TRZ1035", nameof(CSharp.LanguageExt),
        "Release registered by an effect its creating effect returns",
        "`{0}` registers the release of `{1}` inside a returned effect, so a failure before that effect runs leaks it, register it with `use` where it is created",
        "An effect that yields another effect gives no guarantee that anyone runs the inner one. A resource created by the outer effect needs its release registered there.");

    public static readonly DiagnosticDescriptor WrappedAction = Create(
        "TRZ1036", nameof(CSharp.LanguageExt),
        "Action wrapped by `fun` for an overload taking actions",
        Replacement,
        "IO.lift accepts an Action and yields Unit. Converting the action through fun first builds a second delegate with the same result.",
        [Fixable]);

    public static readonly DiagnosticDescriptor RecoveredCancellation = Create(
        "TRZ1030", nameof(CSharp.LanguageExt),
        "Recovery from expected errors replaces a cancellation, exclude `Errors.Cancelled`",
        "`{0}` accepts `Errors.Cancelled`, so a canceled effect continues with the recovered value, add `!{1}.Is(Errors.Cancelled)`",
        "Errors.Cancelled is an Expected error, so a test for expected errors accepts it and its handler turns cancellation into success. " +
            "Exclude it, or return the error from the handler.");

    // --- [THINKTECTURE]

    public static readonly DiagnosticDescriptor ThrowingFactory = Create(
        "TRZ1104", nameof(CSharp.Thinktecture),
        "Throwing factory on runtime data, return `Fin` through `Validate`",
        "`{0}` throws on {1}, {2}",
        "A validating factory and its key conversion throw for a rejected value, computed arguments included. " +
            "A reference assembly omits the validation body, so its generated factories count as validating.");

    public static readonly DiagnosticDescriptor OneSidedBound = Create(
        "TRZ1107", nameof(CSharp.Thinktecture),
        "Validation bounds allow an infinite value",
        "`{0}` can pass `ValidateFactoryArguments` with an infinite value, require `{1}.IsFinite({0})` or bounds that reject both infinities",
        "A floating-point validation path can accept infinity even after a lower or upper bound. Evaluate both infinities through comparisons, Boolean patterns and guarded arms.");

    public static readonly DiagnosticDescriptor EnumScan = Create(
        "TRZ1108", nameof(CSharp.Thinktecture),
        "Smart enum items scanned for a key, call the generated lookup",
        "`{0}` searches `{1}.Items` by its key, call `{1}.TryGet(<key>, out var <item>)` or `{1}.Get(<key>)` for a required key",
        "An Items search can use the generated lookup when the probe is stable and the comparison agrees with the configured key comparer.",
        [Fixable]);

    public static readonly DiagnosticDescriptor SpanKeyLookup = Create(
        "TRZ1109", nameof(CSharp.Thinktecture),
        "Smart enum key copied to a string, pass the span",
        "Pass the character span directly to `{0}`",
        "A generated character-span overload avoids the string allocation when the comparer, result and remaining parameters agree. Keep the original argument order.",
        [Fixable]);

    // --- [MAPPERLY]

    public static readonly DiagnosticDescriptor MemberPathMapping = Create(
        "TRZ1301", nameof(CSharp.Mapperly),
        "Mapping method returns a source member path, map the property",
        "Mapping method returns source member path `{0}`, state that full source path on the generated mapping through `MapProperty`",
        "Mapperly can map a source path directly when every segment participates in mapping and the projection preserves nullability and conversion policy.",
        [Fixable]);

    public static readonly DiagnosticDescriptor WrappedMappingResult = Create(
        "TRZ1302", nameof(CSharp.Mapperly),
        "Mapping method holds a failure, map success types",
        "Mapping method {0}, {1}",
        "Taking or returning a result, running an effect, unwrapping a result or throwing inside a mapping combines data conversion with failure handling.");

    public static readonly DiagnosticDescriptor RedundantMemberMapping = Create(
        "TRZ1303", nameof(CSharp.Mapperly),
        "Explicit property mapping repeats its mapper's naming strategy",
        "Mapperly already maps `{0}` to `{1}` by name, delete the explicit mapping",
        "MapProperty repeats the configured mapping when a readable source and writable target already match under the active naming strategy and no conversion option intervenes.",
        [Fixable]);

    // --- [CSHARP]

    public static readonly DiagnosticDescriptor SingleReader = Create(
        "TRZ3001", nameof(CSharp),
        "Private member with one reader, fold it into the reader",
        FoldMessage,
        "Fold a private implementation into its only reader when binding, evaluation order and nesting permit it. A constant can carry meaning through its name.",
        [Fixable]);

    public static readonly DiagnosticDescriptor CoveredCatchAll = Create(
        "TRZ3002", nameof(CSharp),
        "Catch-all arm over covered enum, delete the arm",
        "Catch-all arm over `{0}` matches no declared member, delete the arm",
        "A switch naming every member of an enum needs no fallback, as the compiler then reports a member added later. A value from a cast or a deserializer keeps its fallback.",
        [Fixable]);

    public static readonly DiagnosticDescriptor FallbackCatchAll = Create(
        "TRZ3004", nameof(CSharp),
        "Catch-all arm or conditional dispatch over an enum, closed type, union or smart enum, name every case",
        "{0} over `{1}` hides the next case, {2}",
        "A catch-all gives a case added later the result of an older one. Name uncovered cases where the set is complete and each case is accessible. " +
            "An external enum, a guarded arm and a value from a cast or a deserializer keep their fallback.",
        [Fixable]);

    public static readonly DiagnosticDescriptor TypeParameterTest = Create(
        "TRZ3007", nameof(CSharp),
        "Type test on a type parameter, declare a static virtual member",
        "`{0}` tests `{1}` for concrete `{2}`, declare behavior as a static virtual member of the `{1}` constraint",
        "A concrete type test on a generic input can move to the type contract. An external override or interface can require the dispatch to remain at the boundary.");

    public static readonly DiagnosticDescriptor ShadowedName = Create(
        "TRZ3009", nameof(CSharp),
        "Project declaration hides a package name, rename the declaration",
        "`{0}` is written qualified because project declaration `{1}` hides it, rename `{1}`",
        "A declaration in the current lookup scope can hide a package member and force qualification. Identify the declaration from the bound reference and active imports. " +
            "A name an external base or interface fixes cannot change.");

    public static readonly DiagnosticDescriptor ForwardingProperty = Create(
        "TRZ3012", nameof(CSharp),
        "Forwarding property, read member at its uses",
        "`{0}` forwards `{1}`, read `{1}` at each use",
        "A getter that exposes another accessible member can give way to direct reads when no contract or external use requires the property.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    public static readonly DiagnosticDescriptor ValueFactoryOverload = Create(
        "TRZ3013", nameof(CSharp),
        "Overloads take a value and its factory, keep one overload",
        "`{0}` takes `{1}` as a value and `{2}` as a factory, which multiplies binds at calls passing a lambda in that position, keep one overload",
        "A value and its parameterless factory compete for the same generic slot only when the remaining parameters, defaults, passing modes and return contracts agree.");

    public static readonly DiagnosticDescriptor AliasDeclaration = Create(
        "TRZ3014", nameof(CSharp),
        "Alias declaration, use the declared name or type shape",
        "`{0}` renames a type, write its declared name or type shape at each use",
        "Use an alias to distinguish two referenced types with the same name when both occur in its scope, each through an alias of its own included. " +
            "Global aliases can cover uses across files.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    public static readonly DiagnosticDescriptor FoldedMember = Create(
        "TRZ3015", nameof(CSharp),
        "Member with one reader in its assembly, fold it into the reader",
        FoldMessage,
        "A nonprivate member with one reader and no external contract can fold into that reader under the private folding rules. A method group folds as a lambda.",
        [WellKnownDiagnosticTags.CompilationEnd, Fixable]);

    public static readonly DiagnosticDescriptor DefaultComparison = Create(
        "TRZ3016", nameof(CSharp),
        "Type parameter `default` read as absence, state absence in the producer's result",
        "`{0}` reads `default` of a type parameter as absence, {1}",
        "A comparer or equality test against default(T) can confuse a valid value with absence, as default(int) is 0. A type parameter known to be a reference type has null alone.");

    public static readonly DiagnosticDescriptor FuncEquivalentDelegate = Create(
        "TRZ3017", nameof(CSharp),
        "Delegate restates a `Func` or `Action`, use the generic delegate",
        "Delegate `{0}` restates a `Func` or `Action` signature, use the matching `Func` or `Action`",
        "Use the runtime delegate when it can express the entire signature. " +
            "Attributes, event contracts, constraints, optional parameters and unsupported type arguments require a declaration. " +
            "So do native signatures and function pointers, which marshal no generic delegate.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    public static readonly DiagnosticDescriptor MutableState = Create(
        "TRZ3018", nameof(CSharp),
        "State changes after construction, write `init`, `readonly`, or `static readonly`",
        "`{0}` holds {1} state that changes after construction, write {2}",
        "Prefer initialization and immutable values for state that should stay fixed after construction. Resolve collection contracts before classifying an exposed property.");

    public static readonly DiagnosticDescriptor SameNameEnumMapping = Create(
        "TRZ3020", nameof(CSharp),
        "Enum converted to another enum by member name, keep one enum",
        "`{0}` converts to `{1}` by member name, {2}",
        "A switch, parse or selection that maps names unchanged between known enum types duplicates their vocabulary. " +
            "A numeric format, an unknown destination, or a fallback value has different semantics.");

    public static readonly DiagnosticDescriptor ForwardingMethod = Create(
        "TRZ3023", nameof(CSharp),
        "Forwarding method, call the target directly",
        "`{0}` forwards its arguments unchanged to `{1}`, call `{1}` directly",
        "When every call can bind directly to the same implementation, a nonpublic static relay adds an unnecessary call. " +
            "Recursive chains and pinned declarations keep their entry points.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    public static readonly DiagnosticDescriptor BorrowedMemoryEscape = Create(
        "TRZ3024", nameof(CSharp),
        "Borrowed memory or disposed resource used outside its scope",
        "`{0}` reads a resource its scope has disposed, use it inside that scope or return an owned copy",
        "A view of a buffer remains tied to its owner across slicing, conversion and indexing, and a deferred callback reads its resource when it runs. " +
            "Values leaving a `using` block or a `try` with a disposing `finally` read released storage.");

    public static readonly DiagnosticDescriptor AdvancedBufferView = Create(
        "TRZ3025", nameof(CSharp),
        "Writable buffer view used after advance",
        "`{0}` still points to a view acquired before `Advance`, finish writing before advancing or obtain a fresh view",
        "Advance commits the current buffer. Acquire another view before writing through an index, slice or reference, or returning writable storage to a caller.");

    public static readonly DiagnosticDescriptor IntegralParity = Create(
        "TRZ3027", nameof(CSharp),
        "Parity test wrong for negative odd numbers, compare with zero",
        "`{0}` is wrong for a negative odd `{1}`, which has remainder -1, write `{2}`",
        "Negative odd values have a negative remainder. A test against zero handles either sign. Lengths, counts and other values that flow analysis finds nonnegative are left alone.",
        [Fixable]);

    public static readonly DiagnosticDescriptor ClockProjection = Create(
        "TRZ3031", nameof(CSharp),
        "NodaTime clock built over `TimeProvider` for one read, read the provider",
        Replacement,
        "GetCurrentInstant reads a TimeProvider directly, including paths through a UTC DateTime. The provider also exposes the local zone for a direct zone conversion.",
        [Fixable]);

    public static readonly DiagnosticDescriptor TensorPredicate = Create(
        "TRZ3032", nameof(CSharp),
        "Numeric predicate restated over a contiguous buffer",
        "Call `TensorPrimitives.{0}` over the numeric span{1}",
        "Use the TensorPrimitives counterpart of a generic math predicate on contiguous storage. " +
            "Preserve the original result for empty input.");

    public static readonly DiagnosticDescriptor DuplicateBody = Create(
        "TRZ3037", nameof(CSharp),
        "Repeated method implementation",
        "`{0}` repeats the implementation of `{1}`, share one implementation",
        "Methods in one type can share an implementation when their signatures and bound operations agree after matching parameters and locals by position.");

    public static readonly DiagnosticDescriptor StaleInitializer = Create(
        "TRZ3038", nameof(CSharp),
        "Derived record member stored at construction, compute it from the members",
        "`{0}` is computed from `{1}` once and copied by `with`, so a copy with another `{1}` keeps the old value, compute it on read",
        "A record copy changes the named properties without rerunning initializers, constructors, or base constructor arguments. A computed getter follows current state.",
        [WellKnownDiagnosticTags.CompilationEnd, Fixable]);

    public static readonly DiagnosticDescriptor WidenedProduct = Create(
        "TRZ3039", nameof(CSharp),
        "Integer result widened after it overflowed, widen an operand",
        "`{0}` is computed in `{1}` and widened to `{2}` afterwards, so it overflows or wraps first, widen an operand",
        "A conversion after multiplication or a shift cannot recover lost bits. Constant factors and shift counts decide whether a result fits, perform the operation at the required width.",
        [Fixable]);

    public static readonly DiagnosticDescriptor DroppedOutcome = Create(
        "TRZ3040", nameof(CSharp),
        "Dropped outcome beside an `out` value read afterward, branch on the outcome",
        "`{0}` returns its outcome beside an `out` value, and code reads that value with no test of the outcome, branch on what `{0}` returns",
        "Branch on the result before reading an output that can be invalid on failure. A method listed in DefinedOutputs*.txt promises to populate it on every path.");

    public static readonly DiagnosticDescriptor MissingAccessorTarget = Create(
        "TRZ3041", nameof(CSharp),
        "`UnsafeAccessor` names a member its target does not have",
        "`{0}` names {1} `{2}`, and `{3}` in `{4}` has none with that shape, so its first call throws",
        "The accessor must match a member in the implementation assembly by kind, name, generic arity, parameters and return passing mode. " +
            "Reference assemblies can omit private members.");

    public static readonly DiagnosticDescriptor BypassedFactory = Create(
        "TRZ3042", nameof(CSharp),
        "Constructor open beside a factory that refuses its arguments, make it private",
        "`{0}` can refuse arguments that the constructor of `{1}` accepts from equal callers, make that constructor private",
        "A caller can bypass factory validation when an equally accessible constructor takes the same inputs and performs no validation of its own, guard calls and helpers included.");

    public static readonly DiagnosticDescriptor TeardownConstruction = Create(
        "TRZ3043", nameof(CSharp),
        "Release creates the value it releases, test whether it was created",
        "`{0}` creates its value when nothing read it before, inside `{1}`, {2}",
        "Reading a lazy value or initializing getter during teardown can construct the resource solely to dispose it. Release the existing value when one exists.");

    public static readonly DiagnosticDescriptor DisposableProperty = Create(
        "TRZ3044", nameof(CSharp),
        "Property creates a disposable on each read, make it a method",
        "`{0}` creates a `{1}` on every read and nothing tells the reader to dispose it, make it a method or keep one instance",
        "A getter that creates a disposable on each read transfers ownership implicitly. Use a creation method to expose that obligation to the caller.");

    public static readonly DiagnosticDescriptor NamedValue = Create(
        "TRZ3045", nameof(CSharp),
        "Switch with one arm that always matches, inline or declare the value",
        "`{0} switch` has one arm and it always matches, so it decides nothing, {1}",
        "An exhaustive single-arm switch can bind a value without making a decision. Keep the original evaluation order when replacing the binding with an expression or local.",
        [Fixable]);

    public static readonly DiagnosticDescriptor UnownedTemporary = Create(
        "TRZ3046", nameof(CSharp),
        "New disposable read and dropped, hold it under `using` or `use`",
        "`{0}` creates a `{1}` that code here can drop without disposing, hold it under `using` or `use`",
        "Some members return a new native copy on each call, some fill an output even when they fail, and some refuse an argument its caller still owns. " +
            "Uses are followed through locals, patterns, options and helpers, and a value returned, stored or passed to code out of reach is kept.");

    public static readonly DiagnosticDescriptor NestingDepth = Create(
        "TRZ3047", nameof(CSharp),
        "Nesting level past the limit, rebuild the nested steps as one chain",
        "`{0}` opens nesting level {1}, rebuild nested decisions, loops, or callbacks as one switch expression, query expression, or pipeline over their inputs",
        "Branching callbacks, loops and decisions add nesting levels. A continuation of the same decision does not add a level. " +
            "The finding identifies the first line of the nested construct. Option `taraz_nesting_depth` in .editorconfig sets the limit, three levels where a file states none.");

    public static readonly DiagnosticDescriptor DroppedStructEdit = Create(
        "TRZ3048", nameof(CSharp),
        "Struct method writes a copy, hold the value in a local first",
        "`{0}` writes a copy of `{1}` that nothing reads, hold `{1}` in a local, call `{0}` on it, and use that local",
        "A mutation on a temporary, readonly receiver or foreach copy can disappear with that copy. Retain writable storage when the method edits the receiver.");

    public static readonly DiagnosticDescriptor UntestedResult = Create(
        "TRZ3052", nameof(CSharp),
        "Failure result used without a test, test it first",
        "`{0}` can return {2}, and `{1}` uses its result with no test, test that result first",
        "Index searches return a negative index when nothing matches. Some bindings of native members declare a result that is never null where the native member returns null. " +
            "Test the result before the dereference, subscript or argument that refuses it.");

    public static readonly DiagnosticDescriptor AllocatedTypeCast = Create(
        "TRZ3057", nameof(CSharp),
        "Cast to a type the call never creates",
        "`{0}` always creates a `{1}`, so the result is never a `{2}`, create the `{2}` with its constructor or from its native handle",
        "The requested native class does not select the managed type. A cast to a derived type throws, and a type test is always false.");

    public static readonly DiagnosticDescriptor ArrowPlacement = Create(
        "TRZ3050", nameof(CSharp),
        "Expression body arrow on the wrong line, move it",
        "`=>` of `{0}` {1}",
        "Keep the expression body with the signature when both fit the configured width. Otherwise start the arrow on the following line one indentation level deeper.",
        [Fixable]);

    public static readonly DiagnosticDescriptor RefusedArgument = Create(
        "TRZ3051", nameof(CSharp),
        "Member refuses the supplied argument",
        "`{0}` takes `{1}` for `{2}`, where it {3}",
        "Each Arguments file names a member, its parameter, the refused values and the reason. A report needs every value reaching the parameter to match.");

    public static readonly DiagnosticDescriptor UnremovedHandler = Create(
        "TRZ3053", nameof(CSharp),
        "Static event keeps the instance alive, unsubscribe its handler",
        "`{1}` leaves its handler on `{0}`, unsubscribe that delegate before the instance ends",
        "A static event retains its subscriber. Detaching a different delegate, or subscribing again after the removal, leaves the instance alive.");

    public static readonly DiagnosticDescriptor IntermediateValue = Create(
        "TRZ3055", nameof(CSharp),
        "Value built whole for a part, read the part directly",
        "`{0}` builds more than its readers use, {1}",
        "A decomposition, buffer, graph, window, quantity, or encoded image whose every reader takes one part costs work the library's direct member avoids. " +
            "Readers are followed through locals and query clauses, and a value read whole is kept.",
        [Fixable]);

    public static readonly DiagnosticDescriptor FinalizerDispose = Create(
        "TRZ3056", nameof(CSharp),
        "Finalizer disposes a managed member, test the `disposing` parameter first",
        "`{0}` releases `{1}` on the finalizer thread when `{2}` is false, test `{2}` first",
        "A finalizer calls Dispose(bool) with false from its own thread, after any member with a finalizer can already have finished. Members derived from CriticalFinalizerObject finish later.");

    public static readonly DiagnosticDescriptor TypeNameText = Create(
        "TRZ3101", nameof(CSharp),
        "Type name stored as text, store the type",
        "`{0}` stores a CLR type name in `{1}`, store the `Type` or value and render its name where a person reads it",
        "A record can hold the Type or the value itself across parameter forwarding, into methods returning it in an effect, option or sequence too. " +
            "Errors, exceptions and types a serializer writes keep a name, as their text leaves the process.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    public static readonly DiagnosticDescriptor Sentinel = Create(
        "TRZ3102", nameof(CSharp),
        SentinelTitle,
        SentinelMessage,
        "An empty fallback or an optional default decoded as absence conflates a missing value with data. Use an option type, a nullable or a separate case.");

    public static readonly DiagnosticDescriptor SentinelRecord = Create(
        "TRZ3103", nameof(CSharp),
        SentinelTitle,
        SentinelMessage,
        "A value stored for a missing one and tested for later makes every reader repeat the test. Members no code tests against that value are left alone.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    public static readonly DiagnosticDescriptor CapturedWrite = Create(
        "TRZ3104", nameof(CSharp),
        "Callback value passed out through a captured write, return it in the result",
        "`{0}` passes a value out of a callback through a write outside its result, return that value from the callback",
        "Use the callback result to return a computed value. Keep shared state when another member, a failure handler or cleanup code needs it after the callback, or when it counts runs.");

    public static readonly DiagnosticDescriptor TrySibling = Create(
        "TRZ3110", nameof(CSharp),
        "Throwing member with a `Try` sibling, call the `Try` form",
        "`{0}` throws where `{1}` does not, call `{1}`",
        "Use the matching Try member for incoming data, names read from a folder, and keys another thread can add before an atom transition runs. " +
        "A test of the same stable key and receiver already establishes membership.");

    public static readonly DiagnosticDescriptor QueryKeywordName = Create(
        "TRZ3049", nameof(CSharp),
        "Query keyword named as a value read inside a query, rename it",
        "`{0}` names a query keyword, so a query reads it only as `@{0}`, rename it",
        "A name recognized by Roslyn as a query keyword requires escaping when read in a query. An overriding or implementing method keeps its parameter names.");

    public static readonly DiagnosticDescriptor TrySiblingAcross = Create(
        "TRZ3111", nameof(CSharp),
        "Throwing wrapper declared in another file with a `Try` sibling, call the `Try` form",
        "`{0}` calls a wrapper that throws where `{1}` returns the failure as data, call `{1}`",
        "A forwarding member in another file can expose a matching Try operation. Use it when the wrapper returns the output on success and throws on failure.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    public static readonly DiagnosticDescriptor TrailingComma = Create(
        "TRZ3117", nameof(CSharp),
        "Trailing comma out of place, end a list closing below its last element with one and a single-line list without",
        "`{0}` closes a {1} list, {2} the trailing comma of its last element",
        "A multiline list takes a comma when its closing token follows the last element on a later line. A single-line list takes none. Leave incomplete syntax unchanged.",
        [Fixable]);

    public static readonly DiagnosticDescriptor StoredCollectionView = Create(
        "TRZ3118", nameof(CSharp),
        "Value derived from changing state stored, derive it at each use",
        "`{0}` stores a value derived from `{1}`, which changes later, derive it from `{1}` at each use",
        "A stored snapshot, view, or count can differ from the state it came from after that state changes. Immutable sources never change.");

    public static readonly DiagnosticDescriptor Statement = Create(
        "TRZ3119", nameof(CSharp),
        "Imperative statement, write the expression form",
        "`{0}` is a {1}, write {2}",
        "Use expressions for decisions and folds for accumulation. Preserve loops that write buffers or perform host operations, including calls through other source files.");

    public static readonly DiagnosticDescriptor Suppression = Create(
        "TRZ3120", nameof(CSharp),
        "Diagnostic suppressed in source, fix the cause",
        "`{0}` suppresses {1} in place of fixing it, fix the cause its diagnostic names, or rebuild or delete a rule that flags correct code",
        "Local warning directives and suppression attributes hide findings at their use. Fix the cause or correct a rule that reports valid code. Trimming can need `UnconditionalSuppressMessage`.");

    public static readonly DiagnosticDescriptor QueryBind = Create(
        "TRZ3121", nameof(CSharp),
        "Query binds a value only to return it, call `Bind` or `SelectMany`",
        "`{0}` binds `{1}` only to return it, write `{2}.{3}({4} => {5})`",
        "A two-source query that selects its second variable unchanged can use a single Bind or SelectMany " +
            "when the replacement preserves the bound result and the caller does not capture the query.",
        [Fixable]);

    public static readonly DiagnosticDescriptor FoldedSum = Create(
        "TRZ3122", nameof(CSharp),
        "Fold restates a sum, call `Sum`",
        "`{0}` restates a sum, write `{1}.Sum({2} => {3})`",
        "Seeded `Fold` and `Aggregate` restate `Sum` when its overload preserves the result type, zero seed, and accumulation. " +
            "Checked integers, doubles, and decimals qualify when the selector keeps its original arithmetic.",
        [Fixable]);

    public static readonly DiagnosticDescriptor RetriedEffect = Create(
        "TRZ3123", nameof(CSharp),
        "Effect or resource built where a retry or race discards it, build it once",
        "`{0}` can discard a result of `{1}` and repeat its effects, keep the callback pure or initialize its resource once under a lock or `Lazy<T>`",
        "A transition can retry after a conflict, and several callers can race to create a value. " +
            "Keep effects and resource acquisition out of work that can run again or be abandoned.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    public static readonly DiagnosticDescriptor DegreesToRadians = Create(
        "TRZ3124", nameof(CSharp),
        "Degrees converted to radians by a written factor, call `DegreesToRadians`",
        Replacement,
        "Use the angle conversion on the numeric type that owns the calculation, including Half, float and double.",
        [Fixable]);

    public static readonly DiagnosticDescriptor RadiansToDegrees = Create(
        "TRZ3125", nameof(CSharp),
        "Radians converted to degrees by a written factor, call `RadiansToDegrees`",
        Replacement,
        "Use the numeric type's degree conversion to avoid restating the conversion factor for Half, float or double.",
        [Fixable]);

    public static readonly DiagnosticDescriptor Fill = Create(
        "TRZ3126", nameof(CSharp),
        "Loop storing one value in each element, call `Fill`",
        Replacement,
        "A loop that writes the same value to every element can use Fill whether it visits the elements in ascending or descending order.",
        [Fixable]);

    public static readonly DiagnosticDescriptor SaturatingConversion = Create(
        "TRZ3127", nameof(CSharp),
        "Clamp to a type's bounds before a cast, call `CreateSaturating`",
        Replacement,
        "CreateSaturating expresses the destination range directly when the source can represent both limits and the cast follows a clamp to those limits.",
        [Fixable]);

    public static readonly DiagnosticDescriptor StaticAppKitState = Create(
        "TRZ3128", nameof(CSharp),
        "AppKit state built in a static initializer, build it on the main thread",
        "`{0}` builds AppKit state through `{1}` in a static initializer, which runs on whichever thread first touches its type, build it on the main thread where it is read",
        "A static initializer or constructor can run before NSApplication exists or off the main thread. Members marked `ThreadSafe` are left alone.");

    public static readonly DiagnosticDescriptor ValueEquality = Create(
        "TRZ3129", nameof(CSharp),
        "Compared value holds a collection that compares by reference, hold one that compares its elements",
        "`{0}` holds `{1}`, which compares by reference, so equal contents compare unequal, hold a collection comparing its elements or declare `Equals`",
        "A record or tuple compares each member through its default comparer, and arrays and framework collections compare by identity. " +
            "Types the compilation never compares are left alone.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    public static readonly DiagnosticDescriptor DeclaredSignature = Create(
        "TRZ3130", nameof(CSharp),
        "Delegate call prepared from its target method's parameters, read them from the delegate type",
        "`{0}` reads the parameters of the method `{1}` targets, and a call takes those of its delegate type, read them from `Invoke` of that type",
        "A delegate closed over its first argument takes one parameter fewer than its target method, and a contravariant target declares wider parameter types.");

    public static readonly DiagnosticDescriptor UnorderedComparison = Create(
        "TRZ3131", nameof(CSharp),
        "NaN passes a relational refusal, test the accepted range",
        "`{0}` lets a NaN `{2}` from `{1}` through, test the range `{2}` must lie in",
        "Every relational test of NaN is false, so a test naming refused values accepts NaN. Parsed and decoded floating-point values can be NaN. " +
            "State the accepted range or check `IsFinite` first.");

    public static readonly DiagnosticDescriptor DroppedComparer = Create(
        "TRZ3132", nameof(CSharp),
        "Collection rebuilt from its entries without its comparer, pass the comparer again",
        "`{0}` rebuilds `{1}` with the default comparer, so keys equal under `{2}` no longer match, pass `{2}` again",
        "A dictionary or set constructor, conversion or collection expression reads entries alone and compares keys by default unless the call names a comparer. " +
            "Sources that name no comparer in view are left alone.");

    public static readonly DiagnosticDescriptor CheckedRangeFold = Create(
        "TRZ3133", nameof(CSharp),
        "Folded range test throws in a checked context, test both bounds",
        "`{0}` throws `OverflowException` when `{1}` is below the range, test both bounds or fold them inside `unchecked`",
        "An unsigned conversion or subtraction wraps a value below the range into a large one in an unchecked context alone. " +
            "A checked context throws before the comparison runs.");

    public static readonly DiagnosticDescriptor LateRangeTest = Create(
        "TRZ3134", nameof(CSharp),
        "Integer conversion throws before the range test that follows it, test the source value first",
        "`{0}` throws for a `{2}` outside the integer range before `{1}` tests it, test `{2}` before converting it",
        "A checked conversion from floating point and every conversion from `decimal` throw for a value the integer type cannot hold, NaN included. " +
            "A range test on the result never sees that value.");

    public static readonly DiagnosticDescriptor EnumRange = Create(
        "TRZ3135", nameof(CSharp),
        "Enum converted to an integer type narrower than its values, read its underlying type",
        "`{0}` throws for a `{1}` holding `{2}`, choose the conversion from the enum's underlying type",
        "`Convert` reads an enum through its underlying type, which can be `ulong`, and throws for a value its target cannot hold. " +
            "An enum declared in view is judged by its members.");

    public static readonly DiagnosticDescriptor EpsilonDivisor = Create(
        "TRZ3136", nameof(CSharp),
        "Divisor kept above zero by a value so small that the quotient is infinite, handle zero as its own case",
        "Dividing `{1}` by `{0}` gives infinity when the divisor is at its limit, handle a divisor near zero as its own case",
        "`Epsilon` is the smallest positive value of its type, and dividing an ordinary constant by it overflows to infinity.");

    public static readonly DiagnosticDescriptor EmptySequence = Create(
        "TRZ3137", nameof(CSharp),
        "Null test on a member that throws for an empty sequence, read an element that can be null",
        "`{0}` throws when the filter keeps no element, before the null test reads its result, {1}",
        "First, Last and Single throw on an empty sequence, and Min, Max, MinBy and MaxBy throw when their result is a value type. A null test after them never sees an empty filter.");

    public static readonly DiagnosticDescriptor CachedCompilation = Create(
        "TRZ3138", nameof(CSharp),
        "Generator pipeline value holds compilation objects, extract the strings and numbers it reads",
        "`{0}` holds `{1}` between pipeline steps, so each edit reruns every later step and keeps the old compilation in memory, return plain values from this step",
        "Symbols, syntax, semantic models, and locations belong to one compilation and never equal those of the next one. " +
            "A step returning names, texts, and equatable records lets the driver reuse its cached output.");

    public static readonly DiagnosticDescriptor UnassignedMemberRead = Create(
        "TRZ3139", nameof(CSharp),
        "Constructor uses its own member before assigning what that member reads",
        "`{0}` reads `{1}`, which this constructor has not assigned yet, assign `{1}` first",
        "A property or method of the object under construction sees null in each reference member the constructor has not reached. " +
            "Nullable analysis checks the constructor alone and skips the body of the member it uses.");

    public static readonly DiagnosticDescriptor RecursiveToString = Create(
        "TRZ3140", nameof(CSharp),
        "Property printed by a generated `ToString` returns a record that prints it again, declare a method",
        "`{0}` returns `{1}`, and the generated `ToString` of each one prints the next without end, declare `{0}` as a method",
        "A generated `ToString` prints every public property, computed ones included. " +
            "A computed property returning a record that prints the same property overflows the stack when the record is printed.");

    public static readonly DiagnosticDescriptor EventReplacement = Create(
        "TRZ3141", nameof(CSharp),
        "Event assigned a handler, which removes every other subscriber",
        "`{0}` loses every subscriber when a handler is assigned to it, subscribe with `+=`",
        "Inside its declaring type an event is a delegate field, and `=` replaces the whole invocation list. " +
            "Assigning null or an empty handler clears the list on purpose.");

    public static readonly DiagnosticDescriptor ParallelWrite = Create(
        "TRZ3142", nameof(CSharp),
        "Captured state changed by callbacks that run at the same time",
        "`{0}` is changed by callbacks `{1}` runs at the same time, return each result or keep state per worker",
        "Increments, sums, and edits of a framework collection or a `Random` lose updates or break its state when several threads run them. " +
            "A lock, `Interlocked`, a concurrent collection, and one array slot per index keep the result correct.");

    // --- [SUPPRESSIONS]

    public static readonly SuppressionDescriptor NestedUnionCase = new(
        "TRZS1034",
        "CA1034",
        "A nested case that derives from a closed base or implements a closed interface is part of the enclosing hierarchy.");

    public static readonly SuppressionDescriptor UnionArm = new(
        "TRZS1508",
        "CA1508",
        "A switch arm testing a union reads the value the union holds, and dataflow analysis reads that arm as one that always matches.");

    public static readonly SuppressionDescriptor ForeignNull = new(
        "TRZS0191",
        "MA0191",
        "A delegate, base or interface member another assembly declares annotates its result or `out` parameter as never null, and `!` is the one form that returns null there.");

    public static readonly SuppressionDescriptor StaticContract = new(
        "TRZS1033",
        "CA1033",
        "A static abstract method, property or event implemented explicitly is reached through the constrained type parameter.");

    public static readonly SuppressionDescriptor GeneratedStatic = new(
        "TRZS1000",
        "CA1000",
        "Thinktecture emits static members on generic types and calls the static validation error factory. Unrelated handwritten members retain the design diagnostic.");

    // --- [TEXTS]

    private const string FoldMessage = "Fold `{0}` into its one reader `{1}` and rebuild `{1}` around it";

    private const string SentinelTitle = "Sentinel stands for absence, state absence in the type";

    private const string SentinelMessage = "`{1}` stands for absence in `{0}`, state absence through {2}";
}

// --- [COMPOSITION] ---------------------------------------------------------------------

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class FoldedSumRule() : CompilationStartAnalyzer(Descriptors.FoldedSum) {
    internal override IEnumerable<AnalyzerAction> Actions(CompilationStart host, CancellationToken token) {
        INamedTypeSymbol? enumerable = host.Type(typeof(Enumerable));
        ImmutableArray<ISymbol> folds = [
            .. host.Members($"O:{typeof(Enumerable).FullName}.{nameof(Enumerable.Aggregate)}").OfType<IMethodSymbol>()
                .Concat(host.Table(static held => new LanguageExtSymbols(held)).Methods("Fold"))
                .Where(static method => method.Parameters.Length == (method.IsExtensionMethod ? 3 : 2)),
        ];
        return [new AnalyzerAction.MemberReference(folds, (found, analysis) => {
            if (found is IInvocationOperation { Syntax: InvocationExpressionSyntax { Expression: MemberAccessExpressionSyntax access }, SemanticModel: { } model } call
                && !IsCapturedAsSyntax(call, host)
                && Receiver(call) is { } receiver && receiver.Syntax == access.Expression
                && call.Arguments.FirstOrDefault(static argument => Lambda(argument.Value) is not null) is {
                    Parameter.OriginalDefinition.Type: INamedTypeSymbol { DelegateInvokeMethod: { Parameters: [var left, var right], ReturnType: var state } },
                } stepped
                && Lambda(stepped.Value) is {
                    Symbol: {
                        Parameters: [var head, var tail],
                        ReturnType: { SpecialType: SpecialType.System_Int32 or SpecialType.System_Int64 or SpecialType.System_Double or SpecialType.System_Decimal } total,
                    },
                    Syntax: LambdaExpressionSyntax lambda,
                } step
                && (IsSame(left.Type, state), IsSame(right.Type, state)) switch {
                    (true, false) => (Total: head, Item: tail),
                    (false, true) => (Total: tail, Item: head),
                    _ => default,
                } is ({ } accumulator, { } item)
                && call.Arguments.Any(argument => argument != stepped && argument.Parameter is { } seedParameter && IsSame(seedParameter.OriginalDefinition.Type, state)
                    && argument.Value.ConstantValue is { HasValue: true, Value: var seed } && seed switch {
                        0 or 0L => true,
                        double floating => BitConverter.DoubleToInt64Bits(floating) is 0L,
                        decimal exact => exact is 0m && decimal.GetBits(exact)[3] is 0,
                        _ => false,
                    })
                && SingleOperation(step.Body) is IBinaryOperation {
                    OperatorKind: BinaryOperatorKind.Add, OperatorMethod: null or { ContainingType.SpecialType: SpecialType.System_Decimal },
                    LeftOperand: var leftTerm, RightOperand: var rightTerm, IsChecked: var checkedAddition, Type: var sum,
                }
                && IsSame(sum, total)
                && (checkedAddition || total.SpecialType is SpecialType.System_Double or SpecialType.System_Decimal)
                && (IsSame(Variable(leftTerm), accumulator) ? rightTerm
                    : total.SpecialType is SpecialType.System_Int32 or SpecialType.System_Int64 && IsSame(Variable(rightTerm), accumulator) ? leftTerm
                    : null) is { } term
                && !term.DescendantsAndSelf().Any(held => IsSame(Variable(held), accumulator))
                && term.Syntax is ExpressionSyntax expression
                && (!expression.Ancestors().TakeWhile(ancestor => ancestor != lambda).Any(static ancestor => ancestor is CheckedExpressionSyntax or CheckedStatementSyntax)
                    || !term.DescendantsAndSelf().Any(static part => part is IBinaryOperation or IUnaryOperation or IConversionOperation
                        or ICompoundAssignmentOperation or IIncrementOrDecrementOperation))
                && item.DeclaringSyntaxReferences is [var declared] && declared.GetSyntax(analysis.CancellationToken) is ParameterSyntax parameter
                && IsSame(model.GetTypeInfo(expression, analysis.CancellationToken).Type, total)
                && SyntaxFactory.InvocationExpression(
                    access.WithName(SyntaxFactory.IdentifierName(nameof(Enumerable.Sum))),
                    SyntaxFactory.ArgumentList(SyntaxFactory.SingletonSeparatedList(SyntaxFactory.Argument(
                        SyntaxFactory.SimpleLambdaExpression(default, lambda.Modifiers, SyntaxFactory.Parameter(parameter.Identifier.WithoutTrivia()),
                            SyntaxFactory.Token(SyntaxKind.EqualsGreaterThanToken), block: null, expression.WithoutTrivia()))))) is var invocation
                && model.GetSpeculativeSymbolInfo(call.Syntax.SpanStart, invocation, SpeculativeBindingOption.BindAsExpression).Symbol is
                    IMethodSymbol { Parameters: [{ Type: INamedTypeSymbol { DelegateInvokeMethod.Parameters: [{ Type: var element }] } }], ReturnType: var result } target
                && IsSame(target.ContainingType, enumerable) && IsSame(result, total) && SymbolEqualityComparer.Default.Equals(element, item.Type))
                analysis.ReportDiagnostic(Descriptors.FoldedSum.With(
                    NameLocation(call), model,
                    [
                        Closures.Static(model, expression, item)
                            ? Edits.Replace(call.Syntax, $"{access.Expression}.{target}(static {parameter.Identifier} => {expression})")
                            : Edits.Replace(call.Syntax, $"{access.Expression}.{target}({parameter.Identifier} => {expression})"),
                    ],
                    analysis.CancellationToken, access, access.Expression, item.Name, expression));
        })];
    }
}

[DiagnosticAnalyzer(LanguageNames.CSharp)]
public sealed class TemplateRule() : TemplateAnalyzer(
    Descriptors.IndexedIter, Descriptors.WrappedAction, Descriptors.ClockProjection, Descriptors.DegreesToRadians, Descriptors.RadiansToDegrees, Descriptors.Fill,
    Descriptors.SaturatingConversion);

[ExportCodeFixProvider(LanguageNames.CSharp, Name = nameof(CSharpCodeFix))]
public sealed class CSharpCodeFix() : TextChangeCodeFixProvider(typeof(Descriptors));
