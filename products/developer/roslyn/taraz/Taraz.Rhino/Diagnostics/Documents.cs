using Microsoft.CodeAnalysis;

namespace Taraz;

// --- [MODELS] --------------------------------------------------------------------------

internal static partial class Descriptors {
    private const string DocumentsCategory = "Documents";

    public static readonly DiagnosticDescriptor OpenHostState = Create(
        "TRH0201", DocumentsCategory,
        "Close the host state on every exit",
        "`{0}` opens host state that can outlive this operation, pair it with `{1}` on the same receiver",
        "Pair display stack pushes, render changes, dynamic fields, archive chunks, log indentation and Metal encoders with their matching operations. " +
        "End an undo record on the document that issued its serial. Restore redraw, undo and solution switches from their earlier state. Use a finally " +
        "block or a resource release registered with the acquisition. Rhino resets per-object drawing effects itself.");

    public static readonly DiagnosticDescriptor ForeignTableIndex = Create(
        "TRH0202", DocumentsCategory,
        "Resolve a table index in the target document",
        "`{0}` passes an index that `{1}` gave for another document, find its row by name or id in the target document",
        "A table index identifies a layer, material, linetype, dimension style, instance definition, group, hatch pattern or section style within one document. " +
        "Resolve the component in the destination table before reusing its index. A document identity guard can establish that the tables belong to the same document.");

    public static readonly DiagnosticDescriptor DefinitionInUse = Create(
        "TRH0203", DocumentsCategory,
        "Use `InUse` to test for instance references",
        Replacement,
        "`InUse` answers the existence question for the same reference level without materializing a reference array. Calls that need the count or the " +
        "references still use `GetReferences`.",
        [Fixable]);

    public static readonly DiagnosticDescriptor ArchivePart = Create(
        "TRH0204", DocumentsCategory,
        "Dispose the archive after reading its metadata",
        "`{0}` leaves its `File3dm` undisposed, {1}",
        "Both `Read` and `ReadSettings` return disposable models. Scope the model with `using` or choose a dedicated reader whose failure behavior fits the caller.");

    public static readonly DiagnosticDescriptor UncheckedKeyRead = Create(
        "TRH0205", DocumentsCategory,
        "Settings getter throws on a missing key, call its `TryGet` form",
        "`{0}` throws when its key is missing, call `{1}`",
        "Getters without a default can throw when a key is absent. Establish presence in the same dictionary or child collection, handle the exception, " +
        "or use the matching `TryGet` form.");

    public static readonly DiagnosticDescriptor UncommittedChange = Create(
        "TRH0206", DocumentsCategory,
        "Persist changes to the document object",
        "A path leaves the `{0}` edit on `{1}` unsaved, store it with `{2}`",
        "Changes to object attributes and geometry can affect a copy. Commit the same object or store the edited value with `ModifyAttributes` or " +
        "`Replace`. A texture read from a material is a copy that its setter stores. User string writes take effect immediately and detached copies have " +
        "independent lifetimes.");

    public static readonly DiagnosticDescriptor UnrecordedEdit = Create(
        "TRH0207", DocumentsCategory,
        "Record document edits made from viewport controls",
        "`{0}` edits the document from `{1}` with no undo record, edit inside `OnRunCommand` or record the change on the target document",
        "Viewport input handlers run outside commands. Rhino records edits inside a command or an active undo record on the edited document. Use " +
        "`RhinoDocUndoRecord` or pair `BeginUndoRecord` and `EndUndoRecord` around the write. `BeginUndoRecord` returns zero when it opens no record.",
        [WellKnownDiagnosticTags.CompilationEnd]);

    public static readonly DiagnosticDescriptor StaleComponentIndex = Create(
        "TRH0208", DocumentsCategory,
        "Resolve the index after editing the collection",
        "`{0}` indexes `{2}` using a position recorded before `{1}`, resolve the index again",
        "Compacting a Brep or mesh renumbers its components. Removing a named view shifts later positions. Resolve the index after the edit and before " +
        "subscripting the edited collection.");

    public static readonly DiagnosticDescriptor SingleUseInstance = Create(
        "TRH0209", DocumentsCategory,
        "Value built for one use, hold it across calls",
        "`{0}` builds {1}, {2}",
        "`Region.ContainsFast` builds a lookup table on its first call, which a region tested once discards. `TryCopyFrameBuffer` fills an array its caller owns " +
        "and `VideoWriter.AddFrame` keeps no reference to it, so one array serves every frame of a recording.");

    public static readonly DiagnosticDescriptor ActiveCountBound = Create(
        "TRH0210", DocumentsCategory,
        "Table index bounded by `ActiveCount`, bound it by `Count`",
        "`{0}` leaves out deleted entries that keep their index, and `{1}` reads by index, bound the index with `Count` and test `IsDeleted`",
        "Deleted table entries keep their index. `ActiveCount` is the number of remaining entries, so an index bounded by it misses the " +
        "last entries once one is deleted.");
}
