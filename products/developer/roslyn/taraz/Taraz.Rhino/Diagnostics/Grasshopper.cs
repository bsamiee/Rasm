using Microsoft.CodeAnalysis;

namespace Taraz;

// --- [MODELS] --------------------------------------------------------------------------

internal static partial class Descriptors {
    private const string GrasshopperCategory = "Grasshopper";

    public static readonly DiagnosticDescriptor UiThreadRead = Create(
        "TRH0601", GrasshopperCategory,
        "Marshal UI access from a solver thread",
        "`{0}` reads {1} on a Grasshopper 2 solver thread, marshal the read to Rhino's UI thread",
        "Grasshopper applies the component's threading mode after its default batch processor handles the single-iteration case. ComputeInternal, " +
        "pre- and post-processing hooks, custom batch processors, and animation progress callbacks can run on a solver thread. " +
        "A document the code opens headlessly requires no UI access.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    public static readonly DiagnosticDescriptor UiThreadSolve = Create(
        "TRH0602", GrasshopperCategory,
        "`StartWait` on the UI thread, call `Start` or move it to a pool thread",
        "`{0}` solves on its calling thread, and `{1}` runs on the UI thread, call `Start` or wrap it in `Task.Run`",
        "`SolutionServer.StartWait` runs a solution on its caller's thread. A command, dispatched callback, Eto control event or component iteration " +
        "running on the UI thread must start the solution without holding up that thread.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    public static readonly DiagnosticDescriptor DroppedTreeEdit = Create(
        "TRH0603", GrasshopperCategory,
        "Result of an immutable tree edit dropped, use the result",
        "`{0}` returns a new `{1}` and leaves its receiver unchanged, use the result",
        "Tree, twig, path, modifier and metadata edits return immutable results. Retain the resulting value or pass it to the next operation.");

    public static readonly DiagnosticDescriptor MutatedInput = Create(
        "TRH0604", GrasshopperCategory,
        "Duplicate borrowed geometry before editing it",
        "`{0}` changes the instance shared through `{1}`, edit a duplicate",
        "Input data can expose shared geometry through item, twig and tree readers and collection views. Setting a property or calling a mutating method " +
        "on the geometry or a list of its components can affect other readers. `Deform.ToMorph` returns a cached morph, and `CreateMorph` returns one to configure.");

    public static readonly DiagnosticDescriptor UnbudgetedParallel = Create(
        "TRH0605", GrasshopperCategory,
        "`Parallel` loop inside `Process`, call `ParallelBudget`",
        "`{0}` takes pool threads outside its solver's budget, call `ParallelBudget.For`",
        "Grasshopper already schedules component work in parallel. Nested parallel loops and executed parallel queries can consume threads outside its " +
        "budget. Use `ParallelBudget.For` to share the available budget.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    public static readonly DiagnosticDescriptor UnstoredObject = Create(
        "TRH0606", GrasshopperCategory,
        "Preserve the document object's serialization contract",
        "`{0}` cannot reliably round-trip its base state, register a concrete type with a reader constructor and forward the reader and writer",
        "Grasshopper IO needs a constructible type with a single-parameter constructor accepting the reader. The reader can reach the base through " +
        "another constructor. Every returning store path must forward the original writer. Discovery alone cannot close a generic host.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    public static readonly DiagnosticDescriptor MismatchedAccess = Create(
        "TRH0607", GrasshopperCategory,
        "Match the declared parameter access",
        "`{0}` at index {1} meets a parameter declared `Access.{2}`, which throws `AccessException`, call `{3}`",
        "The item, twig and tree members of `IDataAccess` must match the access of the input they read or the output they write. `GetPears` and `GetIPears` " +
        "accept item and twig access. A parameter with `AccessVariability` changes access at runtime, so test `AccessIn` or `AccessOut` before choosing the member.");

    public static readonly DiagnosticDescriptor UnitScalingResult = Create(
        "TRH0608", GrasshopperCategory,
        "Unit scale applied only when it equals one, apply it on every path",
        "`{0}` guards multiplication by a factor known to equal one, apply the factor for non-unit scales",
        "Both installed `GetUnitScaling` overloads return true when the factor equals one. The Boolean result is useful for testing identity. Apply the " +
        "factor unconditionally or in the non-identity branch.");

    public static readonly DiagnosticDescriptor RejectedDeclaration = Create(
        "TRH0609", GrasshopperCategory,
        "Grasshopper cannot use this declaration",
        "`{0}` {1}, so Grasshopper 2 {2}",
        "Conversion registration requires a supported signature, merit and a pair no other method converts. A plug-in assembly needs a `Guid` attribute, " +
        "and an assistant derives `TypeAssistant<T>` and overrides both halves of a pair. Settings need a supported value type, a file, a nonblank name and a " +
        "static field. Invalid constant formats, overwritten sandbox subscriptions, generated user names and null or duplicate registrations also lose data or fail.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    public static readonly DiagnosticDescriptor SolveWrite = Create(
        "TRH0610", GrasshopperCategory,
        "Bake document changes outside the solution",
        "`{0}` writes the Rhino document from `{1}`, which reruns on every solution, bake the result through `BakeContext`",
        "A solution can repeat whenever upstream data changes. Posting an object, table or script edit to the UI thread changes its thread but still " +
        "schedules an edit on each solution. Bake on request. A document the code opens headlessly can be edited.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    public static readonly DiagnosticDescriptor UncancelledSolve = Create(
        "TRH0611", GrasshopperCategory,
        "Observe solution cancellation in long-running loops",
        "The loop reached from `{0}` has no observed solution cancellation, check `Solution.Token` in the loop",
        "Check the solution's cancellation token, or a parameter or linked source that receives it, in each unbounded loop or a helper it invokes. Reading the " +
        "token elsewhere in the component does not make a loop cancellable.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    public static readonly DiagnosticDescriptor CollapsedTree = Create(
        "TRH0612", GrasshopperCategory,
        "Persistent data rebuilt on one path",
        "`{0}` puts every item of `{1}` on one path, edit it with `ConvertPears` or `WithSite`, or call `Flatten`",
        "`AllItems`, `AllPears` and their non-null forms list a tree without its paths, and `Garden` puts a list on a single path. Writing that tree back to the " +
        "parameter it came from drops the branches a user stored. `ConvertPears` keeps paths, nulls and metadata, and `Flatten` states a wanted flattening.");

    public static readonly DiagnosticDescriptor MismatchedItem = Create(
        "TRH0613", GrasshopperCategory,
        "Read the item type the parameter holds",
        "`GetItem<{0}>` at index {1} reads a parameter holding `{2}` and always returns false, read `{2}`",
        "`GetItem` tests the stored item against its type argument without a conversion. An `int` item also reads as an enumeration. Read the parameter's own type " +
        "and convert the value, or call `GetPear`, which converts.");
}
