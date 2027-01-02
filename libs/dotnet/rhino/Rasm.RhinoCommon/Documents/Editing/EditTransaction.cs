using System.Collections.Generic;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Custom;

namespace Rasm.RhinoCommon.Documents.Editing;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class EditTransaction {
    private enum Stage {
        Open,
        Settling,
        Closed,
    }

    private readonly record struct Restoration(Option<(Guid Id, Option<Prior> Prior)> Object, bool Recorded, bool Created, IO<Unit> Run, Seq<IO<Unit>> Commit = default);

    private sealed class Prior(RhinoObject found, Option<ObjectAttributes> attributes) {
        internal uint Serial { get; } = found.RuntimeSerialNumber;
        internal Option<ObjectAttributes> Attributes { get; } = attributes.Map(static row => row.Duplicate());
        internal ObjectSelection Selection { get; } = ObjectSelection.Of(found);
        internal GripSet Grips { get; } = GripSet.Of(found);
        internal Option<RhinoObject> Replaceable { get; } = Optional(found).Filter(static held => !held.HasHistoryRecord());
        internal Option<(GeometryBase Geometry, ObjectAttributes Attributes)> Copy { get; private set; }

        internal void Keep(Option<(GeometryBase Geometry, ObjectAttributes Attributes)> copy) => Copy = Copy || copy;
    }

    private sealed class DocumentWrites(uint document) {
        internal uint Document { get; } = document;
        internal Dictionary<Guid, uint> Revisions { get; } = [];
        internal System.Collections.Generic.HashSet<Guid> Restyled { get; } = [];
        internal bool Shared { get; private set; }

        internal void Share(bool elsewhere) => Shared |= elsewhere;
    }

    private static readonly AsyncLocal<EditTransaction?> s_running = new();

    private readonly Stack<Restoration> _restorations = new();
    private readonly Dictionary<Guid, Option<Prior>> _objects = [];
    private readonly Option<EditTransaction> _outer;
    private readonly Option<DocumentWrites> _writes;
    private readonly bool _undoable;
    private readonly EnvIO _scope;
    private Seq<IO<Unit>> _unsettled = [];
    private Stage _stage;
    private int _covers;

    private EditTransaction(EnvIO scope, Option<(uint Document, bool Undoable)> edited) {
        _outer = Active;
        Option<DocumentWrites> above = _outer.Bind(static outer => outer._writes);
        _writes = edited.Map(row => above.Filter(held => held.Document == row.Document).IfNone(() => new DocumentWrites(row.Document))) || above;
        _undoable = edited.Exists(static row => row.Undoable);
        _scope = _outer.Map(static outer => outer._scope).IfNone(scope);
    }

    private static Option<EditTransaction> Active => Optional(s_running.Value).Filter(static edit => edit._stage is not Stage.Closed);
    private static Option<EditTransaction> Current => Active.Filter(static edit => edit._stage is Stage.Open);
    internal static bool OwnsRecord => Current.Exists(static edit => edit._undoable);

    private IO<Unit> Settled => Reselected.Ensuring(_ => _unsettled.RunEvery());

    private IO<Unit> Reselected
        => IO.lift(() => _writes.Bind(static writes => RhinoDoc.Live(writes.Document)))
            .Bind(open => open.Traverse(doc => toSeq(_objects)
                .Choose(static row => row.Value.Filter(static prior => prior.Selection.On || prior.Grips is not GripSet.Off).Map(prior => (Id: row.Key, Prior: prior))).Strict()
                .IterM(row => Reselect(doc, row.Id, row.Prior))).As()).Map(unit);

    private static Option<EditTransaction> Restoring() => Current.Filter(static edit => edit._writes.IsSome);

    // --- [RUNS]

    public static IO<T> Run<T>(Func<EditTransaction, IO<T>> body)
        => IO.env.Bind(scope => IO.lift(() => new EditTransaction(scope, None)).Bind(edit => edit.Executed(IO.lift(() => body(edit)).Flatten())))
            .Bracket().OnMainThread;

    internal static IO<T> Joined<T>(RhinoDoc doc, IO<T> body) => Opened(doc, undoable: false, body, static (edit, run) => edit.Executed(run));

    internal static IO<(Fin<T> Outcome, bool Shared, IO<Unit> Settled)> Owned<T>(RhinoDoc doc, IO<T> body)
        => Opened(doc, undoable: true, body, static (edit, run) => edit.Executed(run).Try().runFin.As()
                .Map(outcome => (outcome, edit._writes.Exists(static writes => writes.Shared), edit.Settled)))
            .Catch(static error => IO.pure<(Fin<T> Outcome, bool Shared, IO<Unit> Settled)>((error, false, unitIO))).As();

    private static IO<TResult> Opened<T, TResult>(RhinoDoc doc, bool undoable, IO<T> body, Func<EditTransaction, IO<T>, IO<TResult>> run)
        => IO.env.Bind(caller => IO.env.Bind(scope =>
            from edit in IO.lift(() => new EditTransaction(undoable ? caller : scope, Some((doc.RuntimeSerialNumber, undoable))))
            from watched in edit._writes.Filter(writes => !edit._outer.Exists(outer => outer._writes == Some(writes))).Traverse(writes => Watch(doc, writes)).As()
            from value in run(edit, body.Scoped(Some(caller)))
            select value).Bracket()).OnMainThread;

    private IO<T> Executed<T>(IO<T> body)
        => body.Ensuring(outcome => outcome.IsSucc && (_undoable || !_outer.Exists(static outer => outer._stage is Stage.Open))
                ? IO.lift(() => toSeq(_restorations).Bind(static row => row.Commit).Strict()).Bind(static jobs => jobs.IterM(identity)).OnMainThread
                : unitIO)
            .Ensuring(outcome => IO.lift(() => Finish(outcome.IsFail)).Bind(static rest => rest.RunEvery())
                .Ensuring(IO.lift(() => { _stage = Stage.Closed; })).OnMainThread)
            .Holding(s_running, this);

    private Seq<IO<Unit>> Finish(bool failed) {
        _stage = Stage.Settling;
        Seq<Restoration> held = toSeq(_restorations).Strict();
        _restorations.Clear();
        _ = _outer.Filter(outer => !failed && outer._stage is Stage.Open).Iter(outer => outer.Adopt(_undoable ? held.Filter(static row => row.Commit.IsEmpty) : held));
        bool undone = _undoable && !_writes.Exists(static writes => writes.Shared);
        return failed
            ? toSeq(held.Filter(row => !(undone && row.Recorded)).OrderBy(static row => row.Created))
                .Map(row => undone && row.Commit.IsEmpty ? Retried(row.Run) : row.Run).Strict() + (_undoable ? [] : Seq(Reselected))
            : [];
    }

    private IO<Unit> Retried(IO<Unit> run) => run.Catch(_ => IO.lift(() => { _unsettled = _unsettled.Add(run); })).As();

    private void Adopt(Seq<Restoration> later) {
        foreach (Restoration row in later.Rev())
            if ((!row.Recorded || !row.Commit.IsEmpty || _writes.IsSome) && row.Object.ForAll(touched => Adopt(touched.Id, touched.Prior)))
                _restorations.Push(row);
    }

    private bool Adopt(Guid id, Option<Prior> later) {
        if (!_objects.TryGetValue(id, out Option<Prior> prior)) return _covers is 0 && _objects.TryAdd(id, later);
        _ = prior.Iter(held => later.Filter(row => row.Serial == held.Serial).Iter(row => held.Keep(row.Copy)));
        return false;
    }

    // --- [WRITES]

    public IO<T> Apply<T>(IO<T> write, Func<T, IO<Unit>> restore) => Apply(unitIO, write, (_, written) => restore(written));
    public IO<T> Apply<TPrior, T>(IO<TPrior> prior, IO<T> write, Func<TPrior, T, IO<Unit>> restore)
        => Applied(prior, write, restore, recorded: false, created: false);

    public static IO<T> Recorded<T>(IO<T> write, Func<T, IO<Unit>> restore) => Registered(unitIO, write, (_, written) => restore(written), created: false);
    public static IO<T> Created<T>(IO<T> create, Func<T, IO<Unit>> remove) => Registered(unitIO, create, (_, made) => remove(made), created: true);
    public static IO<T> Recorded<TPrior, T>(IO<TPrior> prior, IO<T> write, Func<TPrior, T, IO<Unit>> restore) => Registered(prior, write, restore, created: false);

    internal static IO<Unit> SetAside(IO<Unit> move, IO<Unit> restore, IO<Unit> delete)
        => IO.lift(Restoring).Bind(running => running.Match(
            Some: edit => edit.Applied(unitIO, move, (_, _) => restore, recorded: true, created: true, commit: [delete]),
            None: () => Scopes.Restoring(move >> delete, restore)));

    public static IO<T> Held<T>(IO<DocumentHold> hold, IO<T> write, bool coversObjects = false)
        => IO.lift(static () => Current).Bind(running => running.Match(
            Some: edit =>
                from held in Scopes.Acquired(hold, static held => held.Disposal).Scoped(Some(edit._scope))
                let guarded = write.Ensuring(outcome => outcome.IsFail ? held.Revert : unitIO)
                from written in coversObjects ? edit.Covered(guarded) : guarded
                from registered in IO.lift(() => edit._restorations.Push(new(None, Recorded: false, Created: false, held.Revert, held.Commit)))
                select written,
            None: () => hold.Using(_ => write, (held, outcome) => outcome.IsFail ? held.Reverted : held.Release).Bracket())).Uninterrupted.OnMainThread;

    private IO<T> Covered<T>(IO<T> write) => (IO.lift(() => { _covers++; }) >> write).Ensuring(IO.lift(() => { _covers--; }));

    private static IO<T> Registered<TPrior, T>(IO<TPrior> prior, IO<T> write, Func<TPrior, T, IO<Unit>> restore, bool created)
        => IO.lift(Restoring).Bind(running => running.Match(
            Some: edit => edit.Applied(prior, write, restore, recorded: true, created),
            None: () => write));

    private IO<T> Applied<TPrior, T>(IO<TPrior> prior, IO<T> write, Func<TPrior, T, IO<Unit>> restore, bool recorded, bool created, Seq<IO<Unit>> commit = default)
        => (from open in IO.lift(() => Fault.Unless(_stage is Stage.Open, RhinoReason.Unavailable, nameof(EditTransaction)))
            from held in prior.Scoped(Some(_scope))
            from written in write
            from registered in IO.lift(() => _restorations.Push(new(None, recorded, created, IO.lift(() => restore(held, written)).Flatten(), commit)))
            select written).Uninterrupted.OnMainThread;

    // --- [OBJECTS]

    public static IO<Unit> Keep(RhinoDoc doc, Seq<Guid> ids)
        => IO.lift(() => Restoring().Iter(edit => ids.Choose(id => Optional(doc.Objects.FindId(id)))
            .Iter(found => edit.Touch(doc, found.Id, Some(found), Optional(found.Attributes), leaving: false)))).OnMainThread;

    internal static IO<T> Rewriting<T>(RhinoDoc doc, Seq<Guid> ids, IO<T> write)
        => from kept in Keep(doc, ids)
           from written in write
           from left in IO.lift(() => Restoring().Bind(static edit => edit._writes).Iter(writes => ids.Iter(id =>
               writes.Revisions[id] = Optional(doc.Objects.FindId(id)).Map(static live => live.RuntimeSerialNumber).IfNone(0u))))
           select written;

    private static IO<Unit> Watch(RhinoDoc doc, DocumentWrites writes)
        => (DocumentEvents.ObjectReplacing.In(doc).Choose(static args =>
                    Some((args.ObjectId, Left: Some(args.Added.RuntimeSerialNumber), Prior: Optional(args.OldRhinoObject), Attributes: Option<ObjectAttributes>.None)))
                + DocumentEvents.ObjectDeleted.In(doc).Choose(static args =>
                    Some((args.ObjectId, Left: Some(0u), Prior: Optional(args.TheObject), Attributes: Option<ObjectAttributes>.None)))
                + (DocumentEvents.ObjectAdded.In(doc) + DocumentEvents.ObjectUndeleted.In(doc)).Choose(static args =>
                    Optional(args.TheObject).Filter(static made => !made.IsInstanceDefinitionGeometry)
                        .Map(made => (args.ObjectId, Left: Some(made.RuntimeSerialNumber), Prior: Option<RhinoObject>.None, Attributes: Option<ObjectAttributes>.None)))
                + DocumentEvents.AttributesChanged.In(doc).Choose(static args =>
                    Some((ObjectId: args.RhinoObject.Id, Left: Option<uint>.None, Prior: Optional(args.RhinoObject), Attributes: Optional(args.OldAttributes)))))
            .Subscribe(row => Running(writes).Match(
                Some: edit => {
                    if (edit._stage is Stage.Open) edit.Touch(doc, row.ObjectId, row.Prior, row.Attributes, leaving: row.Left.IsSome);
                    row.Left.Filter(_ => edit._stage is Stage.Open || writes.Revisions.GetValueOrDefault(row.ObjectId) == row.Prior.Map(static held => held.RuntimeSerialNumber).IfNone(0u))
                        .Iter(serial => writes.Revisions[row.ObjectId] = serial);
                },
                None: () => {
                    writes.Share(elsewhere: true);
                    if (row.Left.IsNone) writes.Restyled.Add(row.ObjectId);
                }))
            >> (DocumentEvents.LayersChanged.In(doc).Signal() + DocumentEvents.LinetypesChanged.In(doc).Signal() + DocumentEvents.HatchPatternsChanged.In(doc).Signal()
                + DocumentEvents.DimensionStylesChanged.In(doc).Signal() + DocumentEvents.SectionStylesChanged.In(doc).Signal()
                + DocumentEvents.MaterialsChanged.In(doc).Signal() + DocumentEvents.LightsChanged.In(doc).Signal()
                + DocumentEvents.GroupsChanged.In(doc).Signal() + DocumentEvents.BlocksChanged.In(doc).Signal())
            .Subscribe(_ => writes.Share(Running(writes).IsNone));

    private static Option<EditTransaction> Running(DocumentWrites writes) => Active.Filter(edit => edit.Within(writes));
    private bool Within(DocumentWrites writes) => _writes == Some(writes) || _outer.Exists(outer => outer.Within(writes));

    private void Touch(RhinoDoc doc, Guid id, Option<RhinoObject> found, Option<ObjectAttributes> attributes, bool leaving)
        => _ = _writes.Filter(held => held.Document == doc.RuntimeSerialNumber && !found.Exists(static row => row.IsInstanceDefinitionGeometry)).Iter(writes => {
            if (!_objects.ContainsKey(id) && _covers is 0) First(writes, id, found.Map(held => new Prior(held, attributes)));
            _ = _objects.GetValueOrDefault(id).Filter(held => leaving && held.Copy.IsNone && !doc.UndoRecordingIsActive)
                .Iter(held => found.Filter(row => row.RuntimeSerialNumber == held.Serial).Iter(row => {
                    (GeometryBase geometry, ObjectAttributes style) = (row.Geometry.Duplicate(), held.Attributes.Map(static prior => prior.Duplicate()).IfNone(row.Attributes.Duplicate));
                    _scope.Resources.Acquire(geometry);
                    _scope.Resources.Acquire(style);
                    held.Keep((geometry, style));
                }));
        });

    private void First(DocumentWrites writes, Guid id, Option<Prior> prior) {
        _ = prior.Bind(static row => row.Attributes).Iter(row => _scope.Resources.Acquire(row));
        _objects.Add(id, prior);
        _ = writes.Revisions.TryAdd(id, prior.Map(static row => row.Serial).IfNone(0u));
        _restorations.Push(new(Some((id, prior)), Recorded: true, Created: false, IO.lift(() =>
            RhinoDoc.Live(writes.Document).Map(open => Restored(open, id, prior, writes)).IfNone(unit))));
    }

    private static IO<Unit> Reselect(RhinoDoc doc, Guid id, Prior prior)
        => IO.lift(() => Optional(doc.Objects.FindId(id))).Bind(found => found.Traverse(live =>
            IO.lift(() => Conversions.Present(prior.Selection.On && !ObjectSelection.Of(live).On, live).Iter(held => ignore(held.Select(
                on: true, syncHighlight: true, prior.Selection.PersistentSelect, ignoreGripsState: true, ignoreLayerLocking: true, ignoreLayerVisibility: true))))
            >> unless(live.GripsOn, ObjectGrips.Reshown(doc, id, prior.Grips)).As()).As()).Map(unit);

    private static Fin<Unit> Restored(RhinoDoc doc, Guid id, Option<Prior> prior, DocumentWrites writes) {
        Option<RhinoObject> live = Optional(doc.Objects.FindId(id));
        return live.Map(static held => held.RuntimeSerialNumber).IfNone(0u) != writes.Revisions.GetValueOrDefault(id)
            ? unit
            : prior.Match(
                Some: row => from present in live.Match(
                                 Some: held => held.RuntimeSerialNumber == row.Serial || Replaced(doc, id, row)
                                     ? unit
                                     : Deleted(doc, id).Bind(_ => Undeleted(doc, id, row)),
                                 None: () => Undeleted(doc, id, row))
                             from dressed in (row.Attributes || Optional(RhinoObject.FromRuntimeSerialNumber(row.Serial)).Map(static held => held.Attributes) || row.Copy.Map(static copy => copy.Attributes))
                                 .Filter(held => !writes.Restyled.Contains(id) && !Optional(doc.Objects.FindId(id)).Exists(found => ComponentContent.Same(found.Attributes, held)))
                                 .Traverse(held => Fault.Unless(doc.Objects.ModifyAttributes(id, held, quiet: true), RhinoReason.Declined, id)).As()
                             select unit,
                None: () => live.Traverse(_ => Deleted(doc, id)).As().Map(static _ => unit));
    }

    private static bool Replaced(RhinoDoc doc, Guid id, Prior prior)
        => (Optional(RhinoObject.FromRuntimeSerialNumber(prior.Serial)).Bind(static held => Optional(held.Geometry)) || prior.Copy.Map(static copy => copy.Geometry))
            .Exists(geometry => prior.Replaceable.Exists(held => held switch {
                IDefinedObject defined => defined.Renewed(geometry).Exists(renewed => {
                    using (renewed) return ObjectEdits.Swapped(doc, id, renewed);
                }),
                CustomCurveObject or CustomBrepObject or CustomMeshObject or CustomPointObject => false,
                _ => ObjectEdits.Swapped(doc, id, geometry, ignoreModes: true),
            }));

    private static Fin<Unit> Deleted(RhinoDoc doc, Guid id)
        => Conversions.Required(doc.Objects.FindId(id), subject: id).Bind(live => Fault.Unless(doc.Objects.Delete(live, quiet: true, ignoreModes: true), RhinoReason.Declined, id));

    private static Fin<Unit> Undeleted(RhinoDoc doc, Guid id, Prior prior)
        => Fault.Unless(doc.Objects.Undelete(prior.Serial) || prior.Copy.Exists(copy => doc.Objects.Add(copy.Geometry, copy.Attributes) == id), RhinoReason.Declined, id);
}
