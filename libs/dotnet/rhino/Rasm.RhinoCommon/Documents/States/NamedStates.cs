using System.Collections.Generic;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Events;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Documents.States;

// --- [TYPES] ---------------------------------------------------------------------------

public abstract record NamedState {
    private static readonly string s_aside = Guid.NewGuid().ToString("N");

    internal NamedTable Kind { get; }

    public string Name { get; init; }
    public Option<Guid> Id { get; init; }

    protected NamedState(NamedTable kind, string name) => (Kind, Name) = (kind, name);

    // --- [STATES]

    public IO<Unit> Save(RhinoDoc doc) => Edited(doc, IO.lift(() => Kind.Accepted(Name)) >> SaveCore(doc));
    public IO<Unit> Restore(RhinoDoc doc) => Edited(doc, Restored(doc), new Redraw.AllViews(Deferred: true));

    public IO<T> Within<T>(RhinoDoc doc, IO<T> body, HoldScope? scope = null)
        => DocumentHold.Run(doc, scope ?? new HoldScope(), Hold(doc), RestoreCore(doc) >> body).OnMainThread;

    public IO<Unit> Rename(RhinoDoc doc, string name)
        => Edited(doc,
            from rows in Kind.Rows(doc)
            from found in IO.lift(() => Kind.Found(rows, this))
            from accepted in IO.lift(() => Kind.Accepted(name))
            from free in IO.lift(() => Fault.Unless(rows.ForAll(row => row == found || !Kind.Names.Equals(row.Name, name)), RhinoReason.Taken, name))
            from renamed in Kind.RecordsRename
                ? EditTransaction.Recorded(RenameCore(doc, found.Name, name), _ => RenameCore(doc, name, found.Name))
                : UndoRecords.Write(doc, $"{nameof(Rename)} {found.Name}", IO.pure((From: name, To: found.Name)),
                    names => RenameCore(doc, names.From, names.To), (From: found.Name, To: name), Delivery.Posted)
            select renamed);

    public IO<Unit> Delete(RhinoDoc doc) => Edited(doc, Kind.Rows(doc).Bind(rows => IO.lift(() => Kind.Found(rows, this))).Bind(found => found.DeleteCore(doc)));
    public virtual IO<Seq<Guid>> ObjectIds(RhinoDoc doc) => IO.fail<Seq<Guid>>(Fault.Of(RhinoReason.Unsupported, GetType()));

    public static IO<Unit> Export(RhinoDoc doc, Seq<NamedState> states, FilePath path)
        => use(static () => new File3dm()).Bind(archive =>
                (IO.lift(() => {
                    File3dmSettings settings = archive.Settings;
                    using EarthAnchorPoint anchor = doc.EarthAnchorPoint;
                    (settings.ModelBasepoint, archive.EarthAnchorPoint) = (doc.ModelBasepoint, anchor);
                    (settings.ModelUnits, settings.ModelAbsoluteTolerance, settings.ModelRelativeTolerance, settings.ModelAngleToleranceRadians) =
                        (doc.ModelUnits, doc.ModelAbsoluteTolerance, doc.ModelRelativeTolerance, doc.ModelAngleToleranceRadians);
                    (settings.ModelDistanceDisplayMode, settings.ModelDistanceDisplayPrecision) = (doc.ModelDistanceDisplayMode, doc.ModelDistanceDisplayPrecision);
                    (settings.PageUnits, settings.PageAbsoluteTolerance, settings.PageRelativeTolerance, settings.PageAngleToleranceRadians) =
                        (doc.PageUnits, doc.PageAbsoluteTolerance, doc.PageRelativeTolerance, doc.PageAngleToleranceRadians);
                    (settings.PageDistanceDisplayMode, settings.PageDistanceDisplayPrecision) = (doc.PageDistanceDisplayMode, doc.PageDistanceDisplayPrecision);
                })
                    >> states.IterM(state => state.ArchiveCore(doc, archive))).OnMainThread
                >> Archives.Write(archive, path))
            .Bracket();

    // --- [CONTRACT]

    protected abstract IO<Unit> SaveCore(RhinoDoc doc);
    protected abstract IO<Unit> RestoreCore(RhinoDoc doc);
    protected abstract IO<Unit> RenameCore(RhinoDoc doc, string from, string to);
    protected abstract IO<Unit> DeleteCore(RhinoDoc doc);

    protected virtual IO<Unit> ArchiveCore(RhinoDoc doc, File3dm archive) => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, (GetType(), nameof(Export))));
    protected virtual IO<DocumentHold> Hold(RhinoDoc doc) => Kind.Hold(doc, None);
    protected virtual IO<Unit> Restored(RhinoDoc doc) => EditTransaction.Held(Hold(doc), RestoreCore(doc));
    protected internal virtual IO<bool> Matches(RhinoDoc doc) => IO.pure(value: false);

    protected internal static IO<Unit> Edited(RhinoDoc doc, IO<Unit> edit, Option<Redraw> redraw = default)
        => Commits.Write(doc, edit, redraw).Ensuring(NamedTable.Written(doc)).OnMainThread;

    // --- [ASIDE]

    internal static string Aside() => $"{s_aside}{Guid.NewGuid():N}";
    internal static bool Stands(NamedState row) => !row.Name.StartsWith(s_aside, StringComparison.Ordinal);

    private protected IO<Unit> SetAside(RhinoDoc doc, Func<string, bool> holds, Func<string, IO<Unit>> delete)
        => IO.lift(Aside).Bind(aside => {
            IO<bool> present = IO.lift(() => doc.IsLive && holds(aside));
            IO<Unit> restore = when(IO.lift(() => doc.IsLive && (holds(aside) || !holds(Name))), RenameCore(doc, aside, Name)).As();
            IO<Unit> move = RenameCore(doc, Name, aside);
            return EditTransaction.SetAside(Kind.RecordsRename ? move : UndoRecords.Register(doc, $"{nameof(Delete)} {Name}", restore,
                    when(IO.lift(() => doc.IsLive && holds(Name) && !holds(aside)), move).As(), Delivery.Posted) >> move,
                restore, when(present, delete(aside)).As());
        });
}

public sealed class NamedTable(IEqualityComparer<string> names, Func<RhinoDoc, IO<Seq<NamedState>>> rows) {
    private static readonly Atom<(uint Document, ulong Run)> s_written = Atom((Document: 0u, Run: 0UL));

    public IEqualityComparer<string> Names { get; } = names;

    public HostEvent<uint> Marks { get; init; } = DocumentEvents.PropertiesChanged.Marks();
    public bool RecordsRename { get; init; }
    public Func<string, bool> Accepts { get; init; } = static _ => true;
    public Func<RhinoDoc, Option<Seq<Guid>>, IO<DocumentHold>> Hold { get; init; } = static (_, _) => IO.pure(DocumentHold.Empty);
    public Option<Func<RhinoDoc, FilePath, Option<Seq<string>>, IO<Unit>>> Importing { get; init; }

    // --- [ROWS]

    public IO<Seq<NamedState>> Rows(RhinoDoc doc) => rows(doc).Map(static found => found.Filter(NamedState.Stands).Strict()).OnMainThread;
    public IO<Option<NamedState>> Find(RhinoDoc doc, string name) => Rows(doc).Map(found => found.Find(row => Names.Equals(row.Name, name)));

    public static ReadModel<Seq<NamedState>> Catalog(params Seq<NamedTable> tables)
        => new(
            tables.Map(static table => table.Marks).Distinct().Fold(
                DocumentEvents.Opened.Marks() + DocumentEvents.UndoRedone.Marks() + HostEvent.Of(s_written).Choose(static written => Some(written.Document)),
                static (marks, table) => marks + table),
            doc => tables.MapM(table => table.Rows(doc)).Map(static found => found.Flatten().Strict()));

    public static Seq<(Option<NamedState> Before, Option<NamedState> After)> Changes((Seq<NamedState> Before, Seq<NamedState> After) change) {
        return (change.Before.Map(row => (Before: Some(row), After: change.After.Find(next => Same(row, next)))).Filter(static pair => !pair.After.Exists(next => pair.Before.Exists(row => string.Equals(row.Name, next.Name, StringComparison.Ordinal))))
            + change.After.Filter(next => !change.Before.Exists(row => Same(row, next))).Map(static next => (Before: Option<NamedState>.None, After: Some(next)))).Strict();

        static bool Same(NamedState row, NamedState next)
            => row.Kind == next.Kind && (row.Id.IsSome || next.Id.IsSome ? row.Id == next.Id : row.Kind.Names.Equals(row.Name, next.Name));
    }

    internal Fin<NamedState> Found(Seq<NamedState> standing, NamedState wanted)
        => standing.Find(row => wanted.Id.IsSome ? row.Id == wanted.Id : Names.Equals(row.Name, wanted.Name)).ToFin(Fault.Of(RhinoReason.Missing, wanted.Name));

    internal Fin<Unit> Accepted(string name)
        => Fault.Unless(name.Length > 0 && !name.Contains('\0', StringComparison.Ordinal) && Accepts(name), RhinoReason.Unqualified, name);

    internal Fin<FrozenSet<string>> Selected(Seq<string> filed, Seq<string> wanted) {
        FrozenSet<string> available = filed.ToFrozenSet(Names);
        return toSeq(wanted.Distinct(Names)).Traverse(name => available.TryGetValue(name, out string? found)
            ? Fin.Succ(found) : Fault.Of(RhinoReason.Missing, name)).As().Map(chosen => chosen.ToFrozenSet(Names));
    }

    // --- [WRITES]

    public IO<Unit> Import(RhinoDoc doc, FilePath path, Option<Seq<string>> names = default)
        => IO.lift(() => Importing.ToFin(Fault.Of(RhinoReason.Unsupported, (nameof(Import), path)))).Bind(import => NamedState.Edited(doc, import(doc, path, names)));

    public IO<T> Held<T>(RhinoDoc doc, IO<T> body, HoldScope? scope = null) {
        HoldScope held = scope ?? new HoldScope();
        return DocumentHold.Run(doc, held, Hold(doc, held.Viewports), body).OnMainThread;
    }

    public static IO<Seq<RowPlan<NamedState, NamedState>>> Plan(RhinoDoc doc, Seq<NamedState> states, params Seq<NamedTable> pruned)
        => (states.Map(static state => state.Kind) + pruned).Distinct().Strict()
            .MapM(table => table.Rows(doc).Bind(standing => RowPlan.Of(
                standing, states.Filter(state => state.Kind == table).Strict(), static row => row.Name, static state => state.Name, table.Names,
                Conversions.Present(pruned.Exists(row => row == table), Prune.Delete), (_, state) => state.Matches(doc))))
            .Map(static plans => plans.Flatten().Strict()).OnMainThread;

    public static IO<Unit> Apply(RhinoDoc doc, Seq<RowPlan<NamedState, NamedState>> plan)
        => Commits.Write(doc, plan.IterM(step => step switch {
            RowPlan<NamedState, NamedState>.Create create => create.Spec.Save(doc),
            RowPlan<NamedState, NamedState>.Change change => change.Spec.Save(doc),
            RowPlan<NamedState, NamedState>.Remove remove => remove.Row.Delete(doc),
            RowPlan<NamedState, NamedState>.Order => unitIO,
        }));

    internal static IO<Unit> Written(RhinoDoc doc) => s_written.SwapIO(written => (doc.RuntimeSerialNumber, written.Run + 1)).Map(unit);
}
