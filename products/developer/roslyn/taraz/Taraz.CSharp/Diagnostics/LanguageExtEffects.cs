using Microsoft.CodeAnalysis;

namespace Taraz;

// --- [VALUES] --------------------------------------------------------------------------

internal static partial class Descriptors {
    private const string LanguageExtEffectsCategory = "LanguageExt.Effects";

    public static readonly DiagnosticDescriptor UnsharedGate = Create(
        "TNET0901", LanguageExtEffectsCategory,
        "Lock on a gate no other call can take",
        "`{0}` is a new gate on every call, so its lock excludes nobody, lock a gate held in a field or delete the lock",
        "A gate created and locked inside one call is unreachable from any other thread. A gate captured by a callback or passed to another member can be shared.");

    public static readonly DiagnosticDescriptor ReadThenSwap = Create(
        "TNET0902", LanguageExtEffectsCategory,
        "Atom read before a separate write, read inside one transition",
        "`{1}` is read apart from `{2}` on `{0}`, so a write between them is lost, read inside one `Swap`, `SwapKey`, or `atomicIO` transaction",
        "A transition using a prior read of the same cell can overwrite concurrent changes, and a release after an unconditional write misses every value written in between. " +
            "Derive the next value from the input supplied to the transition.");

    public static readonly DiagnosticDescriptor TriedDispose = Create(
        "TNET0903", LanguageExtEffectsCategory,
        "Release run through `Try`, acquire through `use`",
        "`{0}` releases `{1}` through `Try`, acquire it through `use` and close its scope with `Bracket()`",
        "A Try that performs only disposal wraps resource cleanup in a separate computation. Give the owning scope responsibility for releasing a resource its member creates.");

    public static readonly DiagnosticDescriptor EarlyRun = Create(
        "TNET0904", LanguageExtEffectsCategory,
        "Effect run inside another effect, bind it",
        "`{0}` runs an effect inside `{1}` under a new environment, so cancellation and resources of its caller never reach it, bind it through `from <x> in <effect>` or `Bind`",
        "An inner Run without an environment starts another execution scope. Bind the computation or pass the environment of the enclosing effect.");

    public static readonly DiagnosticDescriptor RecoveredCancellation = Create(
        "TNET0905", LanguageExtEffectsCategory,
        "Recovery from expected errors replaces a cancellation, exclude `Errors.Cancelled`",
        "`{0}` accepts `Errors.Cancelled`, so a canceled effect continues with the recovered value, add `!{1}.Is(Errors.Cancelled)`",
        "Errors.Cancelled is an Expected error, so a test for expected errors accepts it and its handler turns cancellation into success. " +
            "Exclude it, or return the error from the handler.");

    public static readonly DiagnosticDescriptor DroppedRelease = Create(
        "TNET0906", LanguageExtEffectsCategory,
        "Resource leaked by `BracketFail`, close its scope with `Bracket`",
        "`{0}` registers a release `BracketFail` drops on success, and nothing outside its scope holds the `{1}`, close the scope with `Bracket()`",
        "BracketFail releases resources on failure alone. Use it to hand a resource to its next owner, and Bracket where every read of the resource stays inside its scope.");

    public static readonly DiagnosticDescriptor SynchronousRelease = Create(
        "TNET0907", LanguageExtEffectsCategory,
        "Synchronous registration blocks on asynchronous disposal",
        "`{0}` registers a suspending release of `{1}` in a scope that waits synchronously",
        "A release that can suspend holds a thread when the scope waits synchronously. Keep the owning scope alive until the asynchronous consumer has completed its release.");

    public static readonly DiagnosticDescriptor LeaseIdentity = Create(
        "TNET0908", LanguageExtEffectsCategory,
        "Release registered under a value that equals other values",
        "`{0}` registers its release under a `{1}`, and equal values share one registration, so a second release never runs, acquire `new object()` as its key",
        "Resources keys each release by the acquired value's Equals and GetHashCode and ignores a key it already holds. Unit and other structs without fields equal every value " +
            "of their type. Types with a `ContentEquality` row in MemberRoles.txt or MemberRoles.<name>.txt, and types deriving from them, compare by content, so equal values share one release, " +
            "and a type whose hash disagrees with its equality corrupts the table.");

    public static readonly DiagnosticDescriptor UnjoinedRace = Create(
        "TNET0909", LanguageExtEffectsCategory,
        "Race returns while a losing branch still uses a released resource",
        "`{0}` returns at its first result while other branches still use `{1}`, cancel and await each branch before releasing it",
        "WhenAny and awaitAny complete with the first branch and never wait for the rest. A resource released after the race must outlive every branch that reads it.");

    public static readonly DiagnosticDescriptor StagedRelease = Create(
        "TNET0910", LanguageExtEffectsCategory,
        "Release registered by an effect its creating effect returns",
        "`{0}` registers the release of `{1}` inside a returned effect, so a failure before that effect runs leaks it, register it with `use` where it is created",
        "An effect that yields another effect gives no guarantee that anyone runs the inner one. A resource created by the outer effect needs its release registered there.");

    public static readonly DiagnosticDescriptor CancelledRun = Create(
        "TNET0911", LanguageExtEffectsCategory,
        "Cancellation can interrupt the run before it returns a failure",
        "`{0}` uses the token being cancelled, so it can throw before returning `Errors.Cancelled`, observe cancellation outside that scope",
        "RunSafe and RunSafeAsync execute the error handler in the supplied environment. Cancelling its token can interrupt the handler itself.");

    public static readonly DiagnosticDescriptor BlockingInitializer = Create(
        "TNET0912", LanguageExtEffectsCategory,
        "Avoid waiting synchronously for an asynchronous effect during initialization",
        "`{0}` can block initialization waiting for scheduled work, open synchronously or await the effect during startup",
        "A synchronous IO runner waits when the effect suspends. Static initialization and lazy value factories can hold a lock while waiting.",
        [WellKnownDiagnosticTags.CompilationEnd]);
}
