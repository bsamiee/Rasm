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
using Rhino.FileIO;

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
    public bool FailOnSkipped { get; init; }

    public IO<Seq<Guid>> Skipped(RhinoDoc doc)
        => IO.lift(() => Conversions.Present(doc.NamedPositions.Id(Name)).ToFin(NamedPositions.Table.Missing(Name))
                .Map(id => NamedPositions.HistoryMembers(doc.NamedPositions, id)))
            .OnMainThread;

    protected internal override IO<NamedWrite> Restore(RhinoDoc doc)
        => (from skipped in FailOnSkipped
                ? Skipped(doc).Bind(held => IO.lift(Fault.Unless(held.IsEmpty, RhinoReason.Declined, (Name, Skipped: held))))
                : unitIO
            from restored in NamedPositions.Restore(doc, Name)
            select NamedWrite.Undoable).OnMainThread;
}

public sealed record NamedSelection(string Name, Selection Members);

public sealed record SelectionState(StateName Name, ObjectTarget Objects, SelectionChange Change) : NamedState(NamedSelections.Table, Name) {
    public Seq<(Guid ObjectId, ComponentIndex Component)> SubObjects { get; init; }

    protected internal override IO<bool> Matches(RhinoDoc doc, NamedEntry entry)
        => !Change.Clears
            ? IO.pure(value: false)
            : from objects in Objects.In(doc)
              from current in NamedSelections.Recorded(doc, entry.Name)
              select current.Grips.IsEmpty
                  && toHashSet(current.Objects.Map(static row => row.Id)) == toHashSet(objects.Map(static item => item.Id))
                  && toHashSet(current.SubObjects) == toHashSet(SubObjects);

    protected internal override IO<NamedWrite> Save(RhinoDoc doc)
        => Objects.In(doc).Bind(objects => NamedSelections.Change(doc, Name, prior => (Change.Clears, Change.Selects) switch {
            (true, _) => Write(doc, objects, doc.NamedSelections.Save),
            (false, true) => Write(doc, objects, doc.NamedSelections.Append),
            (false, false) => IO.lift(prior.ToFin(NamedSelections.Table.Missing(Name))).Bind(stored => {
                HashSet<Guid> removed = toHashSet(objects.Map(static item => item.Id));
                HashSet<(Guid, ComponentIndex)> parts = toHashSet(SubObjects);
                return Calls.Accepted(() => doc.NamedSelections.Save(Name, stored.Filter(row =>
                    !removed.Contains(row.ObjectId) && !parts.Contains((row.ObjectId, row.GeometryComponentIndex))
                        && !(row.Object() is GripObject grip && removed.Contains(grip.OwnerId)))));
            }),
        }));

    private IO<Unit> Write(RhinoDoc doc, Seq<RhinoObject> objects, Func<string, System.Collections.Generic.IEnumerable<ObjRef>, bool> save)
        => (from whole in toSeq(objects.DistinctBy(static item => item.RuntimeSerialNumber)).MapM(static item => use(() => new ObjRef(item)))
            from parts in SubObjects.Distinct().MapM(part =>
                from owner in IO.lift(() => Conversions.Required(doc.Objects.FindId(part.ObjectId), subject: part.ObjectId))
                from row in use(() => new ObjRef(doc, owner.Id, part.Component))
                from valid in IO.lift(() => Fault.Unless(!part.Component.IsUnset() && row.Geometry() is not null, RhinoReason.Invalid, part))
                select row)
            from written in Calls.Accepted(() => save(Name, whole + parts))
            select written).Bracket();
}

public sealed record SelectionRestore(StateName Name, SelectionChange Change) : NamedRestore(NamedSelections.Table, Name) {
    protected internal override IO<NamedWrite> Restore(RhinoDoc doc)
        => from present in IO.lift(() => Conversions.Rows(doc.NamedSelections.Names)
               .Find(held => NamedSelections.Table.Comparer.Equals(held, Name))
               .ToFin(NamedSelections.Table.Missing(Name)))
           from held in NamedSelections.Table.Hold(doc, None)
           from restored in held.OrUndo(Change.Clears
               ? IO.lift(() => {
                   if (doc.NamedSelections.Select(Name) is 0) _ = doc.Objects.UnselectAll();
               })
               : NamedSelections.Recorded(doc, Name).Bind(members => members.Select(doc, Change)))
           select held;
}

public sealed record MarkupState(StateName Name, RhinoView Source, Seq<GeometryPair> Geometry) : NamedState(MarkupStates.Table, Name) {
    protected internal override IO<NamedWrite> Save(RhinoDoc doc)
        => IO.lift(() => Conversions.Present(doc.Markups.Find(Name)))
            .Bind(prior => prior.Match(
                Some: index => Replaced(doc, index),
                None: () => MarkupStates.Ended(doc) >> Created(doc)))
            .Map(static _ => NamedWrite.Undoable);

    private IO<Unit> Created(RhinoDoc doc)
        => GeometryPair.WithAttributes(doc.CreateDefaultAttributes, Geometry, (geometry, attributes) =>
                IO.lift(() => Conversions.Required(Conversions.Present(doc.Markups.Create(Source, geometry, attributes)))))
            .Bind(index => MarkupStates.Named(doc, index, Name))
            .Map(unit);

    private IO<Unit> Replaced(RhinoDoc doc, int index)
        => (from shown in use(() => new ViewInfo(Source.ActiveViewport))
            from held in MarkupStates.Hold(doc)
            from saved in (
                from ended in MarkupStates.Ended(doc)
                from opened in Calls.Accepted(() => doc.Markups.Edit(index))
                from viewed in Calls.Accepted(() => (doc.Views.ActiveView ?? Source).ActiveViewport.PushViewInfo(shown, includeTraceImage: true))
                from stale in IO.lift(() => Conversions.Rows(doc.Markups.GetActiveObjectIds()))
                from cleared in ObjectEdits.Remove(doc, new ObjectTarget.Ids(stale), Prune.Delete)
                from drawn in ObjectEdits.Add(doc, Geometry)
                from stored in Calls.Accepted(doc.Markups.Save)
                select stored).Ensuring(held.Undone)
            select saved).Bracket();
}

public sealed record MarkupRestore(StateName Name) : NamedRestore(MarkupStates.Table, Name) {
    protected internal override IO<NamedWrite> Restore(RhinoDoc doc)
        => from index in MarkupStates.Index(doc, Name)
           from held in MarkupStates.Hold(doc)
           from viewed in held.OrUndo(MarkupStates.Ended(doc) >> Calls.Accepted(() => doc.Markups.View(index)))
           select held;
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class NamedPositions : NamedTable {

    // --- [ROWS]

    private NamedPositions() : base(StringComparer.OrdinalIgnoreCase) { }

    public static NamedPositions Table { get; } = new();

    public static IO<Seq<NamedPosition>> Read(RhinoDoc doc)
        => IO.lift(() => Calls.Each(Conversions.Rows(doc.NamedPositions.Ids), (id, _) => {
            Seq<RhinoObject> members = Conversions.Rows(doc.NamedPositions.Objects(id));
            return Calls.Each(members, (found, index) => {
                Transform xform = Transform.Unset;
                return Fault.Unless(doc.NamedPositions.ObjectXform(id, found, ref xform), RhinoReason.Missing, found.Id, index).Map(_ => (ObjectId: found.Id, Xform: xform));
            })
                .Map(objects => new NamedPosition(
                    id, doc.NamedPositions.Name(id), objects, members.Filter(static found => found.HasHistoryRecord()).Map(static found => found.Id).Strict()));
        }))
            .OnMainThread;

    public static IO<Seq<Guid>> Restore(RhinoDoc doc, StateName name)
        => (from id in IO.lift(() => Conversions.Present(doc.NamedPositions.Id(name)).ToFin(Table.Missing(name)))
            let skipped = HistoryMembers(doc.NamedPositions, id)
            from restored in Calls.Accepted(() => doc.NamedPositions.Restore(id))
            select skipped).OnMainThread;

    internal static Seq<Guid> HistoryMembers(NamedPositionTable table, Guid id)
        => Conversions.Rows(table.Objects(id)).Filter(static found => found.HasHistoryRecord()).Map(static found => found.Id).Strict();

    public override IO<Seq<NamedEntry>> Entries(RhinoDoc doc)
        => IO.lift(() => Conversions.Rows(doc.NamedPositions.Ids).Map(id => new NamedEntry(Table, doc.NamedPositions.Name(id), Some(id))).Strict()).OnMainThread;

    protected internal override IO<NamedWrite> Rename(RhinoDoc doc, NamedEntry entry, StateName name)
        => Located(doc, entry).Bind(id => Calls.Accepted(() => doc.NamedPositions.Rename(id, name))).Map(static _ => NamedWrite.Undoable);

    protected internal override IO<NamedWrite> Delete(RhinoDoc doc, NamedEntry entry)
        => Located(doc, entry).Bind(id => Calls.Accepted(() => doc.NamedPositions.Delete(id))).Map(static _ => NamedWrite.Undoable);

    public override Option<Func<RhinoDoc, NamedEntry, IO<Seq<Guid>>>> Members
        => Some<Func<RhinoDoc, NamedEntry, IO<Seq<Guid>>>>(static (doc, entry) => Located(doc, entry).Map(id => Conversions.Rows(doc.NamedPositions.ObjectIds(id))));

    private static IO<Guid> Located(RhinoDoc doc, NamedEntry entry)
        => IO.lift(() => entry.Id.Match(
            Some: static id => id,
            None: () => Conversions.Present(doc.NamedPositions.Id(entry.Name)).ToFin(Table.Missing(entry.Name))));

    // --- [HOLDS]

    protected internal override IO<DocumentHold> Hold(RhinoDoc doc, HoldScope scope)
        => IO.lift(() => Conversions.Rows(doc.NamedPositions.Ids)
                .Bind(id => Conversions.Rows(doc.NamedPositions.ObjectIds(id))).Distinct()
                .Choose(id => Optional(doc.Objects.FindId(id)).Filter(ObjectSnapshot.IsLocal))
                .Map(static found => Calls.Of(() => ObjectSnapshot.Copy(found))))
            .Bind(Scopes.Transfer)
            .Bind(captured => new ObjectSnapshotStore(captured).Hold(doc))
            .OnMainThread;

    protected internal override IO<NamedWrite> Hold(RhinoDoc doc, Option<Guid> viewport)
        => Hold(doc, new HoldScope(viewport.Map(static id => Seq(id)))).Map(static hold => new NamedWrite(hold.Revert, hold.Release));

    // --- [HOSTS]

    internal static Fin<Unit> Saved(NamedPositionTable table, string name, HashSet<Guid> wanted) {
        Fin<Unit> Created() => Fault.Unless(table.Save(name, wanted) != Guid.Empty, RhinoReason.Declined, name);
        return Conversions.Present(table.Id(name)).Match(
            Some: id => {
                HashSet<Guid> held = toHashSet(table.ObjectIds(id));
                return held.IsSubsetOf(wanted)
                    ? Fault.Unless(held.Count == wanted.Count || table.Append(id, wanted.Except(held)), RhinoReason.Declined, name)
                        .Bind(_ => Fault.Unless(table.Update(id), RhinoReason.Declined, name))
                        .Bind(_ => Fault.Unless(StringComparer.Ordinal.Equals(table.Name(id), name) || table.Rename(id, name), RhinoReason.Declined, name))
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
        => IO.lift(() => toSeq(Conversions.Rows(doc.NamedSelections.Names).Distinct(Table.Comparer)).Strict())
            .Bind(names => names.MapM(name => Recorded(doc, name).Map(members => new NamedSelection(name, members))))
            .OnMainThread;

    public override IO<Seq<NamedEntry>> Entries(RhinoDoc doc)
        => IO.lift(() => toSeq(Conversions.Rows(doc.NamedSelections.Names).Distinct(Table.Comparer)).Map(static name => new NamedEntry(Table, name, None)).Strict())
            .OnMainThread;

    protected internal override IO<NamedWrite> Rename(RhinoDoc doc, NamedEntry entry, StateName name)
        => Calls.Accepted(() => doc.NamedSelections.Rename(entry.Name, name))
            .Map(_ => new NamedWrite(Calls.Accepted(() => doc.NamedSelections.Rename(name, entry.Name))));

    protected internal override IO<NamedWrite> Delete(RhinoDoc doc, NamedEntry entry) => Change(doc, entry.Name, _ => Calls.Accepted(() => doc.NamedSelections.Delete(entry.Name)));

    protected internal override IO<NamedWrite> Hold(RhinoDoc doc, Option<Guid> viewport) => Selection.Read(doc).Map(held => new NamedWrite(held.Select(doc, SelectionChange.Replaced)));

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
           from prior in original.Traverse(held => Scopes.Owned(Scopes.Acquired(IO.lift(() => Conversions.Rows(doc.NamedSelections.Objects(held)))))).As()
           let undo = prior.Map(held => new NamedWrite(Calls.Accepted(() => doc.NamedSelections.Save(original.IfNone(name), held.Value)), held.Release))
               .IfNone(() => new NamedWrite(Calls.Accepted(() => doc.NamedSelections.Delete(name))))
           from changed in write(prior.Map(static held => held.Value)).Catch(error => undo.Release >> IO.fail<Unit>(error)).As()
           select undo;

    internal static IO<Selection> Recorded(RhinoDoc doc, string name)
        => Scopes.Acquired(IO.lift(() => Conversions.Rows(doc.NamedSelections.Objects(name))))
            .Map(static references => references.Fold(Selection.Empty, static (held, row) => row.Object() switch {
                GripObject grip => held with { Grips = held.Grips + GripReference.Of(grip).ToSeq() },
                _ when row.GeometryComponentIndex is var part && !part.IsUnset() => held with { SubObjects = held.SubObjects.Add((row.ObjectId, part)) },
                _ => held with { Objects = held.Objects.Add((row.ObjectId, ObjectSelection.Persistent)) },
            }))
            .Bracket();
}

public sealed class MarkupStates : NamedTable {

    // --- [ROWS]

    private MarkupStates() : base(Markups.Table.Names) { }

    public static MarkupStates Table { get; } = new();

    public override HostEvent<uint> Marks => DocumentEvents.MarkupsChanged.Marks() + DocumentEvents.MarkupViewChanged.Marks();

    public override IO<Seq<NamedEntry>> Entries(RhinoDoc doc)
        => IO.lift(() => Markups.Table.Live(doc).Filter(static row => !row.IsReference && Conversions.Present(row.Name).IsSome).Map(Entry).Strict()).OnMainThread;

    public override IO<Seq<NamedEntry>> Entries(File3dm file)
        => IO.lift(() => Conversions.Rows(file.AllMarkups).Filter(static row => !row.IsReference && Conversions.Present(row.Name).IsSome).Map(Entry).Strict());

    protected internal override IO<NamedWrite> Rename(RhinoDoc doc, NamedEntry entry, StateName name)
        => Index(doc, entry.Name).Bind(index => Named(doc, index, name)).Map(static _ => NamedWrite.Undoable);

    protected internal override IO<Unit> Rename(File3dm file, NamedEntry entry, StateName name)
        => IO.lift(() => Filed(file, entry.Name).Map(markup => markup.Name = name)).Map(unit);

    protected internal override IO<NamedWrite> Delete(RhinoDoc doc, NamedEntry entry)
        => Index(doc, entry.Name).Bind(index => Calls.Accepted(() => doc.Markups.Delete(index, quiet: true))).Map(static _ => NamedWrite.Undoable);

    protected internal override IO<Unit> Delete(File3dm file, NamedEntry entry)
        => IO.lift(() => Filed(file, entry.Name)).Bind(markup => Calls.Accepted(() => file.AllMarkups.Delete(markup)));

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

    private static Fin<Markup> Filed(File3dm file, string name) => Optional(file.AllMarkups.FindName(name)).ToFin(Table.Missing(name));

    // --- [HOLDS]

    internal static IO<NamedWrite> Hold(RhinoDoc doc)
        => IO.lift(() => {
            uint serial = doc.RuntimeSerialNumber;
            MarkupMode priorMode = doc.MarkupMode;
            Option<int> priorIndex = Conversions.Present(doc.Markups.ActiveIndex);
            Option<Guid> priorId = priorIndex.Bind(index => Optional(doc.Markups.FindIndex(index)).Map(static row => row.Id));
            Option<(RhinoView View, ViewInfo Info)> priorView = Optional(doc.Views.ActiveView).Map(static view => (View: view, Info: new ViewInfo(view.ActiveViewport)));
            IO<Unit> revert = IO.lift(() => Optional(RhinoDoc.FromRuntimeSerialNumber(serial))).OnMainThread.Bind(live => live.Match(
                Some: open => {
                    IO<Unit> restoreView = priorView.Match(
                        Some: held => Commits.Drawn(open, new Redraw.View(held.View),
                            Calls.Accepted(() => held.View.ActiveViewport.PushViewInfo(held.Info, includeTraceImage: true))),
                        None: static () => unitIO);
                    IO<Unit> restoreMode = priorMode switch {
                        MarkupMode.View => RestoreMarkup(open, priorId, priorIndex, static (table, index) => table.View(index)),
                        MarkupMode.Edit => RestoreMarkup(open, priorId, priorIndex, static (table, index) => table.Edit(index)),
                        MarkupMode.None or MarkupMode.Create => unitIO,
                    };
                    return Ended(open) >> restoreView >> restoreMode;
                },
                None: static () => unitIO));
            IO<Unit> release = IO.lift(() => priorView.Iter(static held => held.Info.Dispose())).Uninterrupted;
            return new NamedWrite(revert, release);
        }).OnMainThread;

    private static IO<Unit> RestoreMarkup(RhinoDoc doc, Option<Guid> id, Option<int> fallbackIndex, Func<MarkupTable, int, bool> apply)
        => IO.lift(() => (id.Bind(found => Conversions.Present(doc.Markups.Find(found, ignoreDeletedMarkups: true)))
                || fallbackIndex.Filter(index => Optional(doc.Markups.FindIndex(index)).Exists(static row => !row.IsDeleted)))
            .Match<Fin<Unit>>(
                Some: index => Fault.Unless(apply(doc.Markups, index), RhinoReason.Declined, index),
                None: static () => unit));

    // --- [HOSTS]

    internal static IO<int> Index(RhinoDoc doc, string name) => Table.Found(name, () => Conversions.Present(doc.Markups.Find(name)));

    internal static IO<Markup> Named(RhinoDoc doc, int index, StateName name)
        => Markups.Table.Put(doc, Some<ComponentRef<Markup>>(new ComponentRef<Markup>.ByIndex(index)), [Step.Set<Markup, string>(static row => row.Name, static (row, held) => row.Name = held, name)]);

    internal static IO<Unit> Ended(RhinoDoc doc) => when(IO.lift(() => doc.MarkupMode is not MarkupMode.None), Calls.Accepted(doc.Markups.Cancel)).As();
}

file sealed record ObjectSnapshot(Guid Id, uint Serial, GeometryBase Geometry, ObjectAttributes Attributes) : IDisposable {
    internal static bool IsLocal(RhinoObject value) => !value.IsDeleted && !value.IsReference;

    internal static ObjectSnapshot? Copy(RhinoObject value) {
        GeometryBase? geometry = value.Geometry.Duplicate();
        ObjectAttributes? attributes = null;
        try {
            if (geometry is null || (attributes = value.Attributes.Duplicate()) is null) return null;
            ObjectSnapshot snapshot = new(value.Id, value.RuntimeSerialNumber, geometry, attributes);
            geometry = null;
            attributes = null;
            return snapshot;
        } finally {
            attributes?.Dispose();
            geometry?.Dispose();
        }
    }

    internal Fin<Unit> Restore(RhinoDoc doc, int index)
        => Optional(doc.Objects.FindId(Id)).Filter(IsLocal).Match<Fin<Unit>>(
            Some: found => (found.RuntimeSerialNumber == Serial
                    ? unit
                    : Fault.Unless(Geometry switch {
                        Light light => doc.Lights.Modify(Id, light),
                        _ => doc.Objects.Replace(Id, Geometry, ignoreModes: true),
                    }, RhinoReason.Declined, Id, index))
                .Bind(_ => Optional(doc.Objects.FindId(Id)).Match<Fin<Unit>>(
                    Some: current => Fault.Unless(doc.Objects.ModifyAttributes(current, Attributes, quiet: true), RhinoReason.Declined, Id, index),
                    None: static () => unit)),
            None: static () => unit);

    public void Dispose() {
        Geometry.Dispose();
        Attributes.Dispose();
    }
}

file sealed class ObjectSnapshotStore(Seq<ObjectSnapshot> initial) {
    private readonly Lock _gate = new();
    private (HashMap<Guid, ObjectSnapshot> Entries, bool Disposed) _state = (toHashMap(initial.Map(static item => (item.Id, item))), false);

    private Seq<ObjectSnapshot> Entries {
        get {
            lock (_gate) return toSeq(_state.Entries.Values).Strict();
        }
    }

    internal IO<DocumentHold> Hold(RhinoDoc doc)
        => IO.lift(() => doc.RuntimeSerialNumber).Bind(serial =>
            Scopes.Transfer(static () => EnvIO.New(token: CancellationToken.None), watcher =>
                DocumentEvents.ObjectReplacing.WithHeadless(HeadlessSources.All).In(doc)
                    .Subscribe(Capture).Scoped(Some(watcher))
                    .Map(_ => {
                        int detached = 0;
                        IO<Unit> detach = IO.lift(() => {
                            if (Interlocked.Exchange(ref detached, 1) is 0) watcher.Dispose();
                        }).Uninterrupted;
                        return new DocumentHold(
                            detach >> IO.lift(() => Optional(RhinoDoc.FromRuntimeSerialNumber(serial)).Match<Fin<Unit>>(
                                Some: open => Calls.Each(Entries, (entry, index) => entry.Restore(open, index)).Map(static _ => unit),
                                None: static () => unit)).OnMainThread,
                            detach >> IO.lift(DisposeAll).Uninterrupted);
                    })))
            .Catch(error => IO.lift(DisposeAll).Uninterrupted >> IO.fail<DocumentHold>(error)).As();

    private void Capture(RhinoReplaceObjectEventArgs args) {
        if (args.OldRhinoObject is not { } old || !ObjectSnapshot.IsLocal(old)) return;
        lock (_gate)
            if (_state.Disposed || _state.Entries.ContainsKey(old.Id)) return;
        ObjectSnapshot? snapshot = null;
        try {
            snapshot = ObjectSnapshot.Copy(old);
            if (snapshot is null) return;
            lock (_gate)
                if (!_state.Disposed && !_state.Entries.ContainsKey(snapshot.Id)) {
                    _state = (_state.Entries.Add(snapshot.Id, snapshot), false);
                    snapshot = null;
                }
        } finally {
            snapshot?.Dispose();
        }
    }

    private void DisposeAll() {
        HashMap<Guid, ObjectSnapshot> removed;
        lock (_gate) {
            if (_state.Disposed) return;
            removed = _state.Entries;
            _state = (HashMap<Guid, ObjectSnapshot>(), true);
        }

        removed.Values.Iter(static entry => entry.Dispose());
    }
}
