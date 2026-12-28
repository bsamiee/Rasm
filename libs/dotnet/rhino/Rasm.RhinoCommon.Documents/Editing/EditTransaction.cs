using System.Collections.Generic;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Custom;

namespace Rasm.RhinoCommon.Documents.Editing;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class EditTransaction {
    private readonly record struct Restoration(Option<(Guid Id, Option<Prior> Prior)> Object, bool Recorded, bool Created, IO<Unit> Run);

    private sealed class Prior(RhinoObject found, Option<ObjectAttributes> attributes) {
        internal uint Serial { get; } = found.RuntimeSerialNumber;

        internal Option<ObjectAttributes> Attributes { get; } = attributes.Map(static row => row.Duplicate());

        internal int Selection { get; } = found.IsSelected(checkSubObjects: false);

        internal GripSet Grips { get; } = GripSet.Of(found);

        internal Option<RhinoObject> Replaceable { get; } = Optional(found).Filter(static held => !held.HasHistoryRecord());

        internal Option<(GeometryBase Geometry, ObjectAttributes Attributes)> Copy { get; set; }
    }

    private sealed class DocumentWrites(uint document) {
        internal uint Document { get; } = document;

        internal Dictionary<Guid, uint> Revisions { get; } = [];

        internal System.Collections.Generic.HashSet<Guid> Restyled { get; } = [];

        internal bool Shared { get; set; }
    }

    private static readonly System.Threading.AsyncLocal<EditTransaction?> s_running = new();

    private readonly Stack<Restoration> _restorations = new();
    private readonly Dictionary<Guid, Option<Prior>> _objects = [];
    private readonly Option<EditTransaction> _outer;
    private readonly Option<DocumentWrites> _writes;
    private readonly bool _undoable;
    private readonly EnvIO _scope;
    private Seq<IO<Unit>> _unsettled = [];
    private bool _closed;
    private int _covers;

    private EditTransaction(EnvIO scope, Option<(uint Document, bool Undoable)> edited) {
        _outer = Optional(s_running.Value);
        Option<DocumentWrites> above = _outer.Bind(static outer => outer._writes);
        _writes = edited.Map(row => above.Filter(held => held.Document == row.Document).IfNone(() => new DocumentWrites(row.Document))) || above;
        _undoable = edited.Exists(static row => row.Undoable);
        _scope = _outer.Map(static outer => outer._scope).IfNone(scope);
    }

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
            from edit in IO.lift(() => new EditTransaction(scope, Some((doc.RuntimeSerialNumber, undoable))))
            from watched in edit._writes.Filter(writes => !edit._outer.Exists(outer => outer._writes == Some(writes))).Traverse(writes => Watch(doc, writes)).As()
            from value in run(edit, body.Scoped(Some(caller)))
            select value).Bracket()).OnMainThread;

    private IO<T> Executed<T>(IO<T> body)
        => Entered(this, body).Ensuring(outcome => IO.lift(() => Closed(outcome.IsFail)).Bind(rest => Entered(this, Calls.Each(rest).Map(unit))).OnMainThread);

    private static IO<T> Entered<T>(EditTransaction running, IO<T> body)
        => IO.liftVAsync(async environment => {
            EditTransaction? previous = s_running.Value;
            s_running.Value = running;
            try {
                return await body.RunAsync(environment).ConfigureAwait(true);
            } finally {
                s_running.Value = previous;
            }
        });

    private Seq<IO<Unit>> Closed(bool failed) {
        _closed = true;
        Seq<Restoration> held = toSeq(_restorations).Strict();
        _restorations.Clear();
        _ = _outer.Filter(outer => !failed && !outer._closed).Iter(outer => outer.Adopt(held));
        bool undone = _undoable && !_writes.Exists(static writes => writes.Shared);
        return failed
            ? toSeq(held.Filter(row => !(undone && row.Recorded)).OrderBy(static row => row.Created)).Map(row => undone ? Retried(row.Run) : row.Run).Strict() + (_undoable ? [] : Seq(Reselected))
            : [];
    }

    private IO<Unit> Retried(IO<Unit> run) => run.Catch(_ => IO.lift(() => { _unsettled = _unsettled.Add(run); })).As();

    private IO<Unit> Settled => Reselected >> IO.lift(() => Calls.Each(_unsettled)).Flatten().Map(unit);

    private void Adopt(Seq<Restoration> later) {
        foreach (Restoration row in later.Rev())
            if ((!row.Recorded || _writes.IsSome) && row.Object.ForAll(touched => Adopt(touched.Id, touched.Prior)))
                _restorations.Push(row);
    }

    private bool Adopt(Guid id, Option<Prior> later) {
        if (!_objects.ContainsKey(id)) return _covers is 0 && _objects.TryAdd(id, later);
        _ = _objects[id].Filter(static held => held.Copy.IsNone).Iter(held => later.Filter(row => row.Serial == held.Serial).Iter(row => held.Copy = row.Copy));
        return false;
    }

    // --- [WRITES]

    public IO<T> Apply<T>(IO<T> write, Func<T, IO<Unit>> restore) => Applied(write, restore, recorded: false, created: false);

    public static IO<T> Recorded<T>(IO<T> write, Func<T, IO<Unit>> restore) => Registered(write, restore, created: false);

    public static IO<T> Created<T>(IO<T> create, Func<T, IO<Unit>> remove) => Registered(create, remove, created: true);

    public static IO<T> Recorded<TPrior, T>(IO<TPrior> prior, IO<T> write, Func<TPrior, T, IO<Unit>> restore)
        => IO.lift(Restoring).Bind(running => running.Match(
            Some: edit => prior.Scoped(Some(edit._scope)).Bind(held => edit.Applied(write, written => restore(held, written), recorded: true, created: false)),
            None: () => write));

    public static IO<T> Held<T>(IO<DocumentHold> hold, IO<T> write, bool coversObjects = false) {
        IO<DocumentHold> acquired = Scopes.Acquired(hold, static held => held.Release);
        return IO.lift(static () => Optional(s_running.Value).Filter(static edit => !edit._closed)).Bind(running => running.Match(
            Some: edit => acquired.Scoped(Some(edit._scope)).Bind(held => edit.Applied(
                coversObjects ? edit.Covered(Reverting(held)) : Reverting(held), _ => held.Revert, recorded: false, created: false)),
            None: () => acquired.Bind(Reverting).Bracket()));

        IO<T> Reverting(DocumentHold held)
            => write.Catch(error => held.Revert.MapFail(failure => Error.Many(Seq(error, failure))) >> IO.fail<T>(error)).As();
    }

    private IO<T> Covered<T>(IO<T> write) => (IO.lift(() => { _covers++; }) >> write).Ensuring(IO.lift(() => { _covers--; }));

    private static IO<T> Registered<T>(IO<T> write, Func<T, IO<Unit>> restore, bool created)
        => IO.lift(Restoring).Bind(running => running.Match(Some: edit => edit.Applied(write, restore, recorded: true, created), None: () => write));

    private IO<T> Applied<T>(IO<T> write, Func<T, IO<Unit>> restore, bool recorded, bool created)
        => (from open in IO.lift(() => Fault.Unless(!_closed, RhinoReason.Unavailable, nameof(EditTransaction)))
            from written in write
            from registered in IO.lift(() => _restorations.Push(new(None, recorded, created, IO.lift(() => restore(written)).Flatten())))
            select written).Uninterrupted.OnMainThread;

    internal static bool OwnsRecord => Optional(s_running.Value).Exists(static edit => edit._undoable);

    private static Option<EditTransaction> Restoring() => Optional(s_running.Value).Filter(static edit => edit._writes.IsSome && !edit._closed);

    // --- [OBJECTS]

    internal static IO<Unit> Keep(RhinoDoc doc, Seq<Guid> ids)
        => IO.lift(() => Restoring().Iter(edit => ids.Choose(id => Optional(doc.Objects.FindId(id)))
            .Iter(found => edit.Touch(doc, found.Id, Some(found), Optional(found.Attributes), leaving: false))));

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
                + DocumentEvents.ObjectAdded.In(doc).Choose(Appeared) + DocumentEvents.ObjectUndeleted.In(doc).Choose(Appeared)
                + DocumentEvents.AttributesChanged.In(doc).Choose(static args =>
                    Some((ObjectId: args.RhinoObject.Id, Left: Option<uint>.None, Prior: Optional(args.RhinoObject), Attributes: Optional(args.OldAttributes)))))
            .Subscribe(row => Running(writes).Match(
                Some: edit => {
                    if (!edit._closed) edit.Touch(doc, row.ObjectId, row.Prior, row.Attributes, leaving: row.Left.IsSome);
                    row.Left.Filter(_ => !edit._closed || writes.Revisions.GetValueOrDefault(row.ObjectId) == row.Prior.Map(static held => held.RuntimeSerialNumber).IfNone(0u))
                        .Iter(serial => writes.Revisions[row.ObjectId] = serial);
                },
                None: () => {
                    writes.Shared = true;
                    if (row.Left.IsNone) writes.Restyled.Add(row.ObjectId);
                }))
            >> (DocumentEvents.LayersChanged.In(doc).Signal() + DocumentEvents.LinetypesChanged.In(doc).Signal() + DocumentEvents.HatchPatternsChanged.In(doc).Signal()
                + DocumentEvents.DimensionStylesChanged.In(doc).Signal() + DocumentEvents.SectionStylesChanged.In(doc).Signal()
                + DocumentEvents.MaterialsChanged.In(doc).Signal() + DocumentEvents.LightsChanged.In(doc).Signal()
                + DocumentEvents.GroupsChanged.In(doc).Signal() + DocumentEvents.BlocksChanged.In(doc).Signal())
            .Subscribe(_ => writes.Shared |= Running(writes).IsNone);

    private static Option<EditTransaction> Running(DocumentWrites writes) => Optional(s_running.Value).Filter(edit => edit.Within(writes));

    private bool Within(DocumentWrites writes) => _writes == Some(writes) || _outer.Exists(outer => outer.Within(writes));

    private static Option<(Guid ObjectId, Option<uint> Left, Option<RhinoObject> Prior, Option<ObjectAttributes> Attributes)> Appeared(ObjectTableChange args)
        => Optional(args.TheObject).Filter(static made => !made.IsInstanceDefinitionGeometry)
            .Map(made => (args.ObjectId, Left: Some(made.RuntimeSerialNumber), Prior: Option<RhinoObject>.None, Attributes: Option<ObjectAttributes>.None));

    private void Touch(RhinoDoc doc, Guid id, Option<RhinoObject> found, Option<ObjectAttributes> attributes, bool leaving)
        => _ = _writes.Filter(held => held.Document == doc.RuntimeSerialNumber && !found.Exists(static row => row.IsInstanceDefinitionGeometry)).Iter(writes => {
            if (!_objects.ContainsKey(id) && _covers is 0) First(writes, id, found.Map(held => new Prior(held, attributes)));
            _ = _objects.GetValueOrDefault(id).Filter(held => leaving && held.Copy.IsNone && !doc.UndoRecordingIsActive)
                .Iter(held => found.Filter(row => row.RuntimeSerialNumber == held.Serial).Iter(row => {
                    (GeometryBase geometry, ObjectAttributes style) = (row.Geometry.Duplicate(), held.Attributes.Map(static prior => prior.Duplicate()).IfNone(row.Attributes.Duplicate));
                    _scope.Resources.Acquire(geometry);
                    _scope.Resources.Acquire(style);
                    held.Copy = (geometry, style);
                }));
        });

    private void First(DocumentWrites writes, Guid id, Option<Prior> prior) {
        _ = prior.Bind(static row => row.Attributes).Iter(row => _scope.Resources.Acquire(row));
        _objects.Add(id, prior);
        _ = writes.Revisions.TryAdd(id, prior.Map(static row => row.Serial).IfNone(0u));
        _restorations.Push(new(Some((id, prior)), Recorded: true, Created: false, IO.lift(() =>
            RhinoDoc.FromRuntimeSerialNumber(writes.Document) is { IsClosing: false } open ? Restored(open, id, prior, writes) : unit)));
    }

    private IO<Unit> Reselected
        => IO.lift(() => _writes.Bind(static writes => Optional(RhinoDoc.FromRuntimeSerialNumber(writes.Document))).Filter(static doc => !doc.IsClosing))
            .Bind(open => open.Traverse(doc => toSeq(_objects)
                .Choose(static row => row.Value.Filter(static prior => prior.Selection > 0 || prior.Grips is not GripSet.Off).Map(prior => (Id: row.Key, Prior: prior))).Strict()
                .IterM(row => Reselect(doc, row.Id, row.Prior))).As()).Map(unit);

    private static IO<Unit> Reselect(RhinoDoc doc, Guid id, Prior prior)
        => IO.lift(() => Optional(doc.Objects.FindId(id))).Bind(found => found.Traverse(live =>
            IO.lift(() => Conversions.Present(prior.Selection > 0 && live.IsSelected(checkSubObjects: false) is 0, live).Iter(held => ignore(held.Select(
                on: true, syncHighlight: true, persistentSelect: prior.Selection is 2, ignoreGripsState: true, ignoreLayerLocking: true, ignoreLayerVisibility: true))))
            >> when(prior.Grips is not GripSet.Off && !live.GripsOn,
                Grips.Show(doc, new ObjectTarget.Ids([id]), prior.Grips).Map(unit) | @catch(static error => !error.Is(Errors.Cancelled), static _ => unitIO)).As()).As()).Map(unit);

    private static Fin<Unit> Restored(RhinoDoc doc, Guid id, Option<Prior> prior, DocumentWrites writes) {
        Option<RhinoObject> live = Optional(doc.Objects.FindId(id));
        return live.Map(static held => held.RuntimeSerialNumber).IfNone(0u) != writes.Revisions[id]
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
        => (Optional(RhinoObject.FromRuntimeSerialNumber(prior.Serial)).Map(static held => held.Geometry) || prior.Copy.Map(static copy => copy.Geometry))
            .Exists(geometry => prior.Replaceable.Exists(held => (held, geometry) switch {
                (IDefinedObject defined, _) => defined.Renewed(geometry).Exists(renewed => Renewed(doc, id, renewed)),
                (CustomCurveObject or CustomBrepObject or CustomMeshObject or CustomPointObject, _) => false,
                (_, InstanceReferenceGeometry placed) => Placed(doc, id, placed),
                (_, not ClippingPlaneSurface and (Curve or Brep or Surface or Mesh or SubD or Point or PointCloud or AnnotationBase or TextDot or Hatch)) =>
                    doc.Objects.Replace(id, geometry, ignoreModes: true),
                _ => false,
            }));

    private static bool Renewed(RhinoDoc doc, Guid id, RhinoObject renewed) {
        using ObjRef target = new(doc, id);
        using (renewed) return doc.Objects.Replace(target, renewed);
    }

    private static bool Placed(RhinoDoc doc, Guid id, InstanceReferenceGeometry prior)
        => Optional(doc.InstanceDefinitions.Find(prior.ParentIdefId, ignoreDeletedInstanceDefinitions: true)).Exists(definition =>
            doc.Objects.FindId(id) is InstanceObject { InstanceXform: var current } live
            && (live.InstanceDefinition.Id == definition.Id || doc.Objects.ReplaceInstanceObject(id, definition.Index))
            && (current == prior.Xform || (current.TryGetInverse(out Transform inverse) && doc.Objects.Transform(id, prior.Xform * inverse, deleteOriginal: true) == id)));

    private static Fin<Unit> Deleted(RhinoDoc doc, Guid id)
        => Conversions.Required(doc.Objects.FindId(id), subject: id).Bind(live => Fault.Unless(doc.Objects.Delete(live, quiet: true, ignoreModes: true), RhinoReason.Declined, id));

    private static Fin<Unit> Undeleted(RhinoDoc doc, Guid id, Prior prior)
        => Fault.Unless(doc.Objects.Undelete(prior.Serial) || prior.Copy.Exists(copy => doc.Objects.Add(copy.Geometry, copy.Attributes) == id), RhinoReason.Declined, id);
}
