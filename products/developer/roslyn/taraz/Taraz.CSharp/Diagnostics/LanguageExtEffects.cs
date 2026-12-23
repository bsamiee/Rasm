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

    public static readonly DiagnosticDescriptor SynchronousRelease = Create(
        "TNET0907", LanguageExtEffectsCategory,
        "Synchronous registration blocks on asynchronous disposal",
        "`{0}` registers `{1}.DisposeAsync` in a scope that waits synchronously for release",
        "A release that can suspend holds a thread when the scope waits synchronously. Keep the owning scope alive until the asynchronous consumer has completed its release.");

    public static readonly DiagnosticDescriptor LeaseIdentity = Create(
        "TNET0908", LanguageExtEffectsCategory,
        "Release registered under a value that equals other values",
        "`{0}` registers its release under a `{1}`, and equal values share one registration, so a second release never runs, acquire `new object()` as its key",
        "Resources keys each release by the acquired value's Equals and GetHashCode and ignores a key it already holds. Unit and other structs without fields equal every value " +
            "of their type. Types with a `ContentEquality` row in MemberRoles.txt or MemberRoles.<name>.txt, and types deriving from them, compare by content, so equal values share one release, " +
            "and a type whose hash disagrees with its equality corrupts the table.");
}
