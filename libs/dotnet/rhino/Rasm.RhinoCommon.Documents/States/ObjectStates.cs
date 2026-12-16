using System.Collections.Generic;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.DocObjects.Tables;

namespace Rasm.RhinoCommon.Documents.States;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record NamedPosition(Guid Id, string Name, Seq<(Guid ObjectId, Transform Xform)> Objects, Seq<Guid> Skipped);

public sealed record PositionState(StateName Name, ObjectTarget Objects) : NamedState(NamedPositions.Table, Name) {
    protected internal override IO<NamedWrite> Save(RhinoDoc doc)
        => from objects in Objects.In(doc)
           from saved in IO.lift(() => NamedPositions.Saved(doc.NamedPositions, Name, toHashSet(objects.Map(static found => found.Id))))
           select NamedWrite.Undoable;
}

public sealed record PositionRestore(StateName Name) : NamedRestore(NamedPositions.Table, Name) {
    protected internal override IO<NamedWrite> Restore(RhinoDoc doc)
        => from id in IO.lift(() => Conversions.Present(doc.NamedPositions.Id(Name)).ToFin(NamedPositions.Table.Missing(Name)))
           from restored in Products.Accepted(() => doc.NamedPositions.Restore(id))
           select NamedWrite.Undoable;
}

public sealed record NamedSelection(string Name, Selection Members);

public sealed record SelectionState(StateName Name, ObjectTarget Objects, SelectionChange Change) : NamedState(NamedSelections.Table, Name) {
    public Seq<(Guid ObjectId, ComponentIndex Component)> SubObjects { get; init; }

    protected internal override IO<NamedWrite> Save(RhinoDoc doc)
        => from objects in Objects.In(doc).Map(static found => toHashSet(found.Map(static held => held.Id)))
           from prior in NamedSelections.Prior(doc, Name)
           from saved in (Change.Clears, Change.Selects) switch {
               (true, _) => NamedSelections.Written(doc, Name, toSeq(objects), SubObjects, doc.NamedSelections.Save),
               (false, true) => NamedSelections.Written(doc, Name, toSeq(objects), SubObjects, doc.NamedSelections.Append),
               (false, false) => IO.lift(() => prior.ToFin(NamedSelections.Table.Missing(Name))).Bind(held => NamedSelections.Written(
                   doc, Name,
                   held.Objects.Map(static row => row.Id).Filter(id => !objects.Contains(id)).Strict(),
                   held.SubObjects.Filter(part => !objects.Contains(part.ObjectId)).Strict(),
                   doc.NamedSelections.Save)),
           }
           select new NamedWrite(prior
               .Map(held => NamedSelections.Written(doc, Name, held.Objects.Map(static row => row.Id).Strict(), held.SubObjects, doc.NamedSelections.Save))
               .IfNone(() => Products.Accepted(() => doc.NamedSelections.Delete(Name))));
}

public sealed record SelectionRestore(StateName Name, SelectionChange Change) : NamedRestore(NamedSelections.Table, Name) {
    protected internal override IO<NamedWrite> Restore(RhinoDoc doc)
        => from members in NamedSelections.Found(doc, Name)
           from held in Selection.Read(doc)
           from restored in iff(Change.Clears, Products.Accepted(() => doc.NamedSelections.Select(Name) > 0), members.Select(doc, Change))
               .As()
               .Catch(error => held.Select(doc, SelectionChange.Replaced) >> IO.fail<Unit>(error))
               .As()
           select new NamedWrite(held.Select(doc, SelectionChange.Replaced));
}

public sealed record MarkupState(StateName Name, RhinoView Source, Seq<GeometryPair> Geometry) : NamedState(MarkupStates.Table, Name) {
    protected internal override IO<NamedWrite> Save(RhinoDoc doc)
        => from ended in MarkupStates.Ended(doc)
           from prior in IO.lift(() => Conversions.Present(doc.Markups.Find(Name)))
           from saved in prior.Map(index => Replaced(doc, index)).IfNone(() => Created(doc))
           select NamedWrite.Undoable;

    private IO<Unit> Created(RhinoDoc doc)
        => GeometryPair.WithAttributes(doc.CreateDefaultAttributes, Geometry, (geometry, attributes) =>
                IO.lift(() => Conversions.Required(Conversions.Present(doc.Markups.Create(Source, geometry, attributes)))))
            .Bind(index => MarkupStates.Named(doc, index, Name))
            .Map(unit);

    private IO<Unit> Replaced(RhinoDoc doc, int index)
        => (from shown in use(() => new ViewInfo(Source.ActiveViewport))
            from held in MarkupStates.Hold(doc)
            from saved in (
                from opened in Products.Accepted(() => doc.Markups.Edit(index))
                from viewed in Products.Accepted(() => doc.Views.ActiveView.ActiveViewport.PushViewInfo(shown, includeTraceImage: true))
                from stale in IO.lift(() => Conversions.Rows(doc.Markups.GetActiveObjectIds()))
                from cleared in IO.lift(() => Fault.Unless(doc.Objects.Delete(stale, quiet: true) == stale.Count, RhinoReason.Declined, (string)Name))
                from drawn in ObjectEdits.Add(doc, Geometry)
                from stored in Products.Accepted(doc.Markups.Save)
                select stored).Ensuring(held.Undone)
            select saved).Bracket();
}

public sealed record MarkupRestore(StateName Name) : NamedRestore(MarkupStates.Table, Name) {
    protected internal override IO<NamedWrite> Restore(RhinoDoc doc)
        => from index in MarkupStates.Index(doc, Name)
           from held in MarkupStates.Hold(doc)
           from viewed in held.OrUndo(Products.Accepted(() => doc.Markups.View(index)))
           select held;
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class NamedPositions : NamedTable {

    // --- [ROWS]

    private NamedPositions() : base(StringComparer.Ordinal) { }

    public static NamedPositions Table { get; } = new();

    public static IO<Seq<NamedPosition>> Read(RhinoDoc doc)
        => IO.lift(() => Products.Each(Conversions.Rows(doc.NamedPositions.Ids), (id, _) => {
            Seq<RhinoObject> members = Conversions.Rows(doc.NamedPositions.Objects(id));
            return Products.Each(members, (found, index) => {
                Transform xform = Transform.Unset;
                return Fault.Unless(doc.NamedPositions.ObjectXform(id, found, ref xform), RhinoReason.Missing, found.Id, index).Map(_ => (ObjectId: found.Id, Xform: xform));
            })
                .Map(objects => new NamedPosition(
                    id, doc.NamedPositions.Name(id), objects, members.Filter(static found => found.HasHistoryRecord()).Map(static found => found.Id).Strict()));
        }))
            .OnMainThread;

    public override IO<Seq<NamedEntry>> Entries(RhinoDoc doc)
        => IO.lift(() => Conversions.Rows(doc.NamedPositions.Ids).Map(id => new NamedEntry(Table, doc.NamedPositions.Name(id), Some(id))).Strict()).OnMainThread;

    protected internal override IO<NamedWrite> Rename(RhinoDoc doc, NamedEntry entry, StateName name)
        => Located(doc, entry).Bind(id => Products.Accepted(() => doc.NamedPositions.Rename(id, name))).Map(static _ => NamedWrite.Undoable);

    protected internal override IO<NamedWrite> Delete(RhinoDoc doc, NamedEntry entry)
        => Located(doc, entry).Bind(id => Products.Accepted(() => doc.NamedPositions.Delete(id))).Map(static _ => NamedWrite.Undoable);

    public override Option<Func<RhinoDoc, NamedEntry, IO<Seq<Guid>>>> Members
        => Some<Func<RhinoDoc, NamedEntry, IO<Seq<Guid>>>>(static (doc, entry) => Located(doc, entry).Map(id => Conversions.Rows(doc.NamedPositions.ObjectIds(id))));

    private static IO<Guid> Located(RhinoDoc doc, NamedEntry entry)
        => IO.lift(() => (entry.Id || Conversions.Present(doc.NamedPositions.Id(entry.Name))).ToFin(Table.Missing(entry.Name)));

    // --- [HOLDS]

    protected internal override IO<NamedWrite> Hold(RhinoDoc doc, Option<Guid> viewport)
        => from members in IO.lift(() => toHashSet(Conversions.Rows(doc.NamedPositions.Ids).Bind(id => Conversions.Rows(doc.NamedPositions.ObjectIds(id)))))
           from held in iff(
                   members.IsEmpty,
                   IO.pure(Option<Guid>.None),
                   IO.lift(() => Conversions.Required(Conversions.Present(doc.NamedPositions.Save(Guid.NewGuid().ToString(), members))).Map(Some)))
               .As()
           select new NamedWrite(
               held.Traverse(id => Products.Accepted(() => doc.NamedPositions.Restore(id))).As().Map(unit),
               held.Traverse(id => Products.Accepted(() => doc.NamedPositions.Delete(id))).As().Map(unit));

    // --- [HOSTS]

    internal static Fin<Unit> Saved(NamedPositionTable table, string name, LanguageExt.HashSet<Guid> wanted)
        => Conversions.Present(table.Id(name))
            .Map(id => (Id: id, Held: toHashSet(table.ObjectIds(id))))
            .Filter(row => row.Held.IsSubsetOf(wanted))
            .Match(
                Some: row => (wanted.Count == row.Held.Count ? unit : Fault.Unless(table.Append(row.Id, wanted.Except(row.Held)), RhinoReason.Declined, name))
                    .Bind(_ => Fault.Unless(table.Update(row.Id), RhinoReason.Declined, name)),
                None: () => Fault.Unless(table.Save(name, wanted) != Guid.Empty, RhinoReason.Declined, name));
}

public sealed class NamedSelections : NamedTable {

    // --- [ROWS]

    private NamedSelections() : base(StringComparer.OrdinalIgnoreCase) { }

    public static NamedSelections Table { get; } = new();

    public override HostEvent<uint> Marks => HostEvent.Empty<uint>();

    public static IO<Seq<NamedSelection>> Read(RhinoDoc doc)
        => IO.lift(() => Conversions.Rows(doc.NamedSelections.Names)).Bind(names => names.MapM(name => Recorded(doc, name).Map(members => new NamedSelection(name, members)))).OnMainThread;

    public override IO<Seq<NamedEntry>> Entries(RhinoDoc doc)
        => IO.lift(() => Conversions.Rows(doc.NamedSelections.Names).Map(static name => new NamedEntry(Table, name, None)).Strict()).OnMainThread;

    protected internal override IO<NamedWrite> Rename(RhinoDoc doc, NamedEntry entry, StateName name)
        => Products.Accepted(() => doc.NamedSelections.Rename(entry.Name, name))
            .Map(_ => new NamedWrite(Products.Accepted(() => doc.NamedSelections.Rename(name, entry.Name))));

    protected internal override IO<NamedWrite> Delete(RhinoDoc doc, NamedEntry entry)
        => from held in Found(doc, entry.Name)
           from deleted in Products.Accepted(() => doc.NamedSelections.Delete(entry.Name))
           select new NamedWrite(Written(doc, entry.Name, held.Objects.Map(static row => row.Id).Strict(), held.SubObjects, doc.NamedSelections.Save));

    protected internal override IO<NamedWrite> Hold(RhinoDoc doc, Option<Guid> viewport)
        => Selection.Read(doc).Map(held => new NamedWrite(held.Select(doc, SelectionChange.Replaced)));

    protected internal override Fin<Unit> Accepted(StateName entry) => Fault.Unless(!((string)entry).Contains("::", StringComparison.Ordinal), RhinoReason.Invalid, (string)entry);

    public override Option<Func<RhinoDoc, NamedEntry, IO<Seq<Guid>>>> Members
        => Some<Func<RhinoDoc, NamedEntry, IO<Seq<Guid>>>>(static (doc, entry) => Found(doc, entry.Name).Map(static held => held.Objects.Map(static row => row.Id).Strict()));

    // --- [HOSTS]

    internal static IO<Option<Selection>> Prior(RhinoDoc doc, string name)
        => iff(
                IO.lift(() => Conversions.Rows(doc.NamedSelections.Names).Exists(held => Table.Comparer.Equals(held, name))),
                Recorded(doc, name).Map(Some),
                IO.pure(Option<Selection>.None))
            .As();

    internal static IO<Selection> Found(RhinoDoc doc, string name) => Prior(doc, name).Bind(found => IO.lift(found.ToFin(Table.Missing(name))));

    private static IO<Selection> Recorded(RhinoDoc doc, string name)
        => Products.Acquired(IO.lift(() => Conversions.Rows(doc.NamedSelections.Objects(name))))
            .Map(static held => held.Map(static row => (Row: row, Grip: Optional(row.Object() as GripObject), Component: Conversions.Present(row.GeometryComponentIndex))).Strict())
            .Map(static rows => new Selection(
                rows.Filter(static row => row.Grip.IsNone && row.Component.IsNone).Map(static row => (row.Row.ObjectId, ObjectSelection.Persistent)).Strict(),
                rows.Filter(static row => row.Grip.IsNone).Choose(static row => row.Component.Map(component => (row.Row.ObjectId, component))).Strict(),
                rows.Choose(static row => row.Grip.Map(static grip => (grip.OwnerId, grip.Index))).Strict()))
            .Bracket();

    internal static IO<Unit> Written(
        RhinoDoc doc, string name, Seq<Guid> objects, Seq<(Guid ObjectId, ComponentIndex Component)> parts, Func<string, IEnumerable<ObjRef>, bool> host)
        => (from whole in Products.Acquired(IO.lift(() => objects.Map(id => new ObjRef(doc, id)).Strict()))
            from pieces in Products.Acquired(IO.lift(() => parts.Map(part => new ObjRef(doc, part.ObjectId, part.Component)).Strict()))
            from written in Products.Accepted(() => host(name, whole + pieces))
            select unit).Bracket();
}

public sealed class MarkupStates : NamedTable {

    // --- [ROWS]

    private MarkupStates() : base(Markups.Table.Names) { }

    public static MarkupStates Table { get; } = new();

    public override HostEvent<uint> Marks => DocumentEvents.MarkupsChanged.Marks;

    public override IO<Seq<NamedEntry>> Entries(RhinoDoc doc)
        => IO.lift(() => Markups.Table.Live(doc).Filter(static row => !row.IsReference && Conversions.Present(row.Name).IsSome).Map(Entry).Strict()).OnMainThread;

    protected internal override IO<NamedWrite> Rename(RhinoDoc doc, NamedEntry entry, StateName name)
        => Index(doc, entry.Name).Bind(index => Named(doc, index, name)).Map(static _ => NamedWrite.Undoable);

    protected internal override IO<NamedWrite> Delete(RhinoDoc doc, NamedEntry entry)
        => Index(doc, entry.Name).Bind(index => Products.Accepted(() => doc.Markups.Delete(index, quiet: true))).Map(static _ => NamedWrite.Undoable);

    protected internal override IO<NamedWrite> Hold(RhinoDoc doc, Option<Guid> viewport) => Hold(doc);

    public override Option<Func<RhinoDoc, NamedEntry, IO<Seq<Guid>>>> Members
        => Some<Func<RhinoDoc, NamedEntry, IO<Seq<Guid>>>>(static (doc, entry) => Index(doc, entry.Name).Map(index => Conversions.Rows(doc.Markups.GetObjectIds(index))));

    public override Option<Func<RhinoDoc, Guid, IO<Option<NamedEntry>>>> Current
        => Some<Func<RhinoDoc, Guid, IO<Option<NamedEntry>>>>(static (doc, viewport) => IO.lift(() =>
            Optional(doc.Views.ActiveView).Filter(view => view.ActiveViewportID == viewport)
                .Bind(_ => Conversions.Present(doc.Markups.ActiveIndex))
                .Bind(index => Optional(doc.Markups.FindIndex(index)))
                .Map(Entry)));

    private static NamedEntry Entry(Markup row) => new(Table, row.Name, Conversions.Present(row.Id));

    // --- [HOLDS]

    internal static IO<NamedWrite> Hold(RhinoDoc doc)
        => from view in Products.Of(() => doc.Views.ActiveView)
           from held in IO.lift(() => new ViewInfo(view.ActiveViewport))
           select new NamedWrite(
               Commits.Drawn(doc, new Redraw.View(view), Ended(doc) >> Products.Accepted(() => view.ActiveViewport.PushViewInfo(held, includeTraceImage: true))),
               IO.lift(held.Dispose));

    // --- [HOSTS]

    internal static IO<int> Index(RhinoDoc doc, string name) => Table.Found(name, () => Conversions.Present(doc.Markups.Find(name)));

    internal static IO<Markup> Named(RhinoDoc doc, int index, StateName name)
        => Markups.Table.Put(doc, Some<ComponentRef<Markup>>(new ComponentRef<Markup>.ByIndex(index)), [Step.Set<Markup, string>(static row => row.Name, static (row, held) => row.Name = held, name)]);

    internal static IO<Unit> Ended(RhinoDoc doc) => when(IO.lift(() => doc.MarkupMode is not MarkupMode.None), Products.Accepted(doc.Markups.Cancel)).As();
}
