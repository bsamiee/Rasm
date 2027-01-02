using Microsoft.CodeAnalysis;

namespace Taraz;

// --- [VALUES] --------------------------------------------------------------------------

internal static partial class Descriptors {
    private const string ResourcesCategory = "Resources";

    public static readonly DiagnosticDescriptor BorrowedMemoryEscape = Create(
        "TNET0401", ResourcesCategory,
        "Borrowed memory or disposed resource used outside its scope",
        "`{0}` reads a resource its scope has disposed, use it inside that scope or return an owned copy",
        "A view of a buffer remains tied to its owner across slicing, conversion and indexing, and a deferred callback reads its resource when it runs. " +
            "Values leaving a `using` block or a `try` with a disposing `finally` read released storage.");

    public static readonly DiagnosticDescriptor AdvancedBufferView = Create(
        "TNET0402", ResourcesCategory,
        "Writable buffer view used after advance",
        "`{0}` still points to a view acquired before `Advance`, finish writing before advancing or obtain a fresh view",
        "Advance commits the current buffer. Acquire another view before writing through an index, slice or reference, or returning writable storage to a caller.");

    public static readonly DiagnosticDescriptor TeardownConstruction = Create(
        "TNET0403", ResourcesCategory,
        "Release creates the value it releases, test whether it was created",
        "`{0}` creates its value when nothing read it before, inside `{1}`, {2}",
        "Reading a lazy value or initializing getter during teardown can construct the resource solely to dispose it. Release the existing value when one exists.");

    public static readonly DiagnosticDescriptor DisposableProperty = Create(
        "TNET0404", ResourcesCategory,
        "Property creates a disposable on each read, make it a method",
        "`{0}` creates a `{1}` on every read and nothing tells the reader to dispose it, make it a method or keep one instance",
        "A getter that creates a disposable on each read transfers ownership implicitly. Use a creation method to expose that obligation to the caller.");

    public static readonly DiagnosticDescriptor UnownedTemporary = Create(
        "TNET0405", ResourcesCategory,
        "Release a disposable when ownership stays with the caller",
        "`{0}` creates a `{1}` that code here can drop, release it on paths where ownership stays with the caller",
        "Some members return a new native copy on each call, some fill an output even when they fail, and some refuse an argument its caller still owns. " +
            "Uses are followed through locals, patterns, options and helpers, and a value returned, stored or passed to code out of reach is kept.");

    public static readonly DiagnosticDescriptor UnremovedHandler = Create(
        "TNET0406", ResourcesCategory,
        "Static event keeps the instance alive, unsubscribe its handler",
        "`{1}` leaves its handler on `{0}`, unsubscribe that delegate before the instance ends",
        "A static event retains its subscriber. Detaching a different delegate, or subscribing again after the removal, leaves the instance alive.");

    public static readonly DiagnosticDescriptor FinalizerDispose = Create(
        "TNET0407", ResourcesCategory,
        "Finalizer disposes a managed member, test the `disposing` parameter first",
        "`{0}` releases `{1}` on the finalizer thread when `{2}` is false, test `{2}` first",
        "A finalizer calls Dispose(bool) with false from its own thread, after any member with a finalizer can already have finished. Members derived from CriticalFinalizerObject finish later.");

    public static readonly DiagnosticDescriptor StoredCollectionView = Create(
        "TNET0408", ResourcesCategory,
        "Value derived from changing state stored, derive it at each use",
        "`{0}` stores a value derived from `{1}`, which changes later, derive it from `{1}` at each use",
        "A stored snapshot, view, or count can differ from the state it came from after that state changes. Immutable sources never change.");

    public static readonly DiagnosticDescriptor SharedInstanceRelease = Create(
        "TNET0409", ResourcesCategory,
        "Release of an instance its owner shares",
        "`{0}` can hold a shared instance from `{1}`, leave its release to its owner",
        "A SharedInstance entry can name the shared implementation in its third column. Callers can receive the same instance, " +
            "so one reader's `using`, `use` or `Dispose` ends it for all others. " +
            "Remove a release automatically only when every reaching resource is shared and the edit preserves acquisition.",
        [Fixable]);
}
