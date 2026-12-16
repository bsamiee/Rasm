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
        => Objects.In(doc).Bind(objects => NamedSelections.Change(doc, Name, prior => (Change.Clears, Change.Selects) switch {
            (true, _) => Write(doc, objects, doc.NamedSelections.Save),
            (false, true) => Write(doc, objects, doc.NamedSelections.Append),
            (false, false) => IO.lift(prior.ToFin(NamedSelections.Table.Missing(Name))).Bind(stored => {
                LanguageExt.HashSet<Guid> removed = toHashSet(objects.Map(static item => item.Id));
                LanguageExt.HashSet<(Guid, ComponentIndex)> parts = toHashSet(SubObjects);
                return Products.Accepted(() => doc.NamedSelections.Save(Name, stored.Filter(row =>
                    !removed.Contains(row.ObjectId) && !parts.Contains((row.ObjectId, row.GeometryComponentIndex))
                        && !(row.Object() is GripObject grip && removed.Contains(grip.OwnerId)))));
            }),
        }));

    private IO<Unit> Write(RhinoDoc doc, Seq<RhinoObject> objects, Func<string, IEnumerable<ObjRef>, bool> save)
        => (from whole in toSeq(objects.DistinctBy(static item => item.RuntimeSerialNumber)).MapM(static item => use(() => new ObjRef(item)))
            from parts in SubObjects.Distinct().MapM(part =>
                from owner in IO.lift(() => Conversions.Required(doc.Objects.FindId(part.ObjectId), subject: part.ObjectId))
                from row in use(() => new ObjRef(doc, owner.Id, part.Component))
                from valid in IO.lift(() => Fault.Unless(!part.Component.IsUnset() && row.Geometry() is not null, RhinoReason.Invalid, part))
                select row)
            from written in Products.Accepted(() => save(Name, whole + parts))
            select written).Bracket();
}

public sealed record SelectionRestore(StateName Name, SelectionChange Change) : NamedRestore(NamedSelections.Table, Name) {
    protected internal override IO<NamedWrite> Restore(RhinoDoc doc)
        => from held in NamedSelections.Table.Hold(doc, None)
           from restored in held.OrUndo(Change.Clears
               ? Products.Accepted(() => doc.NamedSelections.Select(Name) > 0)
               : NamedSelections.Recorded(doc, Name).Bind(members => members.Select(doc, Change)))
           select held;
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
                from cleared in ObjectEdits.Remove(doc, new ObjectTarget.Ids(stale), Prune.Delete)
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
        => IO.lift(() => entry.Id.Match(Some: static id => Fin.Succ(id),
            None: () => Conversions.Present(doc.NamedPositions.Id(entry.Name)).ToFin(Table.Missing(entry.Name))));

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

    internal static Fin<Unit> Saved(NamedPositionTable table, string name, LanguageExt.HashSet<Guid> wanted) {
        Fin<Unit> Created() => Fault.Unless(table.Save(name, wanted) != Guid.Empty, RhinoReason.Declined, name);
        return Conversions.Present(table.Id(name)).Match(
            Some: id => {
                LanguageExt.HashSet<Guid> held = toHashSet(table.ObjectIds(id));
                return held.IsSubsetOf(wanted)
                    ? Fault.Unless(held.Count == wanted.Count || table.Append(id, wanted.Except(held)), RhinoReason.Declined, name)
                        .Bind(_ => Fault.Unless(table.Update(id), RhinoReason.Declined, name))
                    : Created();
            },
            None: Created);
    }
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
        => Change(doc, entry.Name, _ => Products.Accepted(() => doc.NamedSelections.Delete(entry.Name)));

    protected internal override IO<NamedWrite> Hold(RhinoDoc doc, Option<Guid> viewport)
        => Selection.Read(doc).Map(held => new NamedWrite(held.Select(doc, SelectionChange.Replaced)));

    protected internal override Fin<Unit> Accepted(StateName entry) => Fault.Unless(!((string)entry).Contains("::", StringComparison.Ordinal), RhinoReason.Invalid, (string)entry);

    public override Option<Func<RhinoDoc, NamedEntry, IO<Seq<Guid>>>> Members
        => Some<Func<RhinoDoc, NamedEntry, IO<Seq<Guid>>>>(static (doc, entry) =>
            Table.Entries(doc).Bind(entries => IO.lift(Table.Present(entries, entry)))
                .Bind(found => Recorded(doc, found.Name))
                .Map(static held => (held.Objects.Map(static row => row.Id) + held.SubObjects.Map(static row => row.ObjectId)
                    + held.Grips.Map(static row => row.OwnerId)).Distinct().Strict()).OnMainThread);

    // --- [HOSTS]

    internal static IO<NamedWrite> Change(RhinoDoc doc, string name, Func<Option<Seq<ObjRef>>, IO<Unit>> write)
        => from original in IO.lift(() => Conversions.Rows(doc.NamedSelections.Names).Find(held => Table.Comparer.Equals(held, name)))
           from prior in original.Traverse(held => Products.Owned(Products.Acquired(IO.lift(() => Conversions.Rows(doc.NamedSelections.Objects(held)))))).As()
           let undo = prior.Map(held => new NamedWrite(Products.Accepted(() => doc.NamedSelections.Save(original.IfNone(name), held.Value)), held.Release))
               .IfNone(() => new NamedWrite(Products.Accepted(() => doc.NamedSelections.Delete(name))))
           from changed in write(prior.Map(static held => held.Value)).Catch(error => undo.Release >> IO.fail<Unit>(error)).As()
           select undo;

    internal static IO<Selection> Recorded(RhinoDoc doc, string name)
        => Products.Acquired(IO.lift(() => Conversions.Rows(doc.NamedSelections.Objects(name))))
            .Map(static references => references.Fold(Selection.Empty, static (held, row) => row.Object() switch {
                GripObject grip => held with { Grips = held.Grips.Add((grip.OwnerId, grip.Index)) },
                _ when row.GeometryComponentIndex is var part && !part.IsUnset() => held with { SubObjects = held.SubObjects.Add((row.ObjectId, part)) },
                _ => held with { Objects = held.Objects.Add((row.ObjectId, ObjectSelection.Persistent)) },
            }))
            .Bracket();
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
