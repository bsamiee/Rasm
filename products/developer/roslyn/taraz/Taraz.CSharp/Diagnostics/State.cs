using Microsoft.CodeAnalysis;

namespace Taraz;

// --- [VALUES] --------------------------------------------------------------------------

internal static partial class Descriptors {
    private const string StateCategory = "State";

    public static readonly DiagnosticDescriptor MutableState = Create(
        "TNET0301", StateCategory,
        "State changes after construction, write `init`, `readonly`, or `static readonly`",
        "`{0}` holds {1} state that changes after construction, write {2}",
        "Prefer initialization and immutable values for state that should stay fixed after construction. Resolve collection contracts before classifying an exposed property.");

    public static readonly DiagnosticDescriptor StaleInitializer = Create(
        "TNET0302", StateCategory,
        "Derived record member stored at construction, compute it from the members",
        "`{0}` is computed from `{1}` once and copied by `with`, so a copy with another `{1}` keeps the old value, compute it on read",
        "A record copy changes the named properties without rerunning initializers, constructors, or base constructor arguments. A computed getter follows current state.",
        [WellKnownDiagnosticTags.CompilationEnd, Fixable]);

    public static readonly DiagnosticDescriptor DroppedStructEdit = Create(
        "TNET0303", StateCategory,
        "Struct mutation on a discarded copy",
        "`{0}` changes a copy of `{1}`, so the edit is lost",
        "A method called on a temporary, readonly receiver or foreach copy runs on a copy, and an edit it makes disappears with that copy. " +
            "Retain writable storage when the method edits the receiver.");

    public static readonly DiagnosticDescriptor CapturedWrite = Create(
        "TNET0304", StateCategory,
        "Callback value passed out through a captured write, return it in the result",
        "`{0}` passes a value out of a callback through a write outside its result, return that value from the callback",
        "Use the callback result to return a computed value. Keep shared state when another member, a failure handler or cleanup code needs it after the callback, or when it counts runs.");

    public static readonly DiagnosticDescriptor RetriedEffect = Create(
        "TNET0305", StateCategory,
        "Effect or resource built where a retry or race discards it, build it once",
        "`{0}` can discard the result of `{1}` or repeat its effects, keep the callback pure or initialize its resource once under a lock or `Lazy<T>`",
        "A transition can retry after a conflict, and several callers can race to create a value. " +
            "Keep effects and resource acquisition out of work that can run again or be abandoned.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    public static readonly DiagnosticDescriptor EventReplacement = Create(
        "TNET0306", StateCategory,
        "Event assigned a handler, which removes every other subscriber",
        "`{0}` loses every subscriber when a handler is assigned to it, subscribe with `+=`",
        "Inside its declaring type an event is a delegate field, and `=` replaces the whole invocation list. " +
            "Assigning null or an empty handler clears the list on purpose.");

    public static readonly DiagnosticDescriptor ParallelWrite = Create(
        "TNET0307", StateCategory,
        "Captured state changed by callbacks that run at the same time",
        "`{0}` is changed by callbacks `{1}` runs at the same time, return each result or keep state per worker",
        "Increments, sums, and edits of a framework collection or a `Random` lose updates or break its state when several threads run them. " +
            "A lock, `Interlocked`, a concurrent collection, and one array slot per index keep the result correct.");
}
