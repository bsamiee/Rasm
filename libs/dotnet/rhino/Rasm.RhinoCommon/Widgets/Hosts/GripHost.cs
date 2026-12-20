using Rasm.RhinoCommon.Display.Conduits;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rasm.Skia.Editing;
using Rasm.Skia.Interfaces;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.DocObjects.Custom;

namespace Rasm.RhinoCommon.Widgets.Hosts;

// --- [MODELS] --------------------------------------------------------------------------

public sealed class GripGeometryReceipt : UserData {
    internal WeakReference<object>? Request { get; set; }

    protected override void OnDuplicate(UserData source)
        => Request = source is GripGeometryReceipt receipt ? receipt.Request : null;
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class GripHost : CustomObjectGrips {

    // --- [STATE]

    private static readonly Lazy<Unit> s_enabled = new(static () => {
        UserData.RegisterType(typeof(GripGeometryReceipt));
        RegisterGripsEnabler(static owner => Optional(owner.Document?.RuntimeData.TryGetValue<Func<RhinoObject, bool>>((typeof(WidgetHost.Grips), owner.Id)))
            .Iter(attach => ignore(attach(owner))), typeof(GripHost));
        return unit;
    });

    private sealed record Binding(WidgetPart Part, Point3d Origin);
    private sealed record Candidate(GeometryBase Shape, Func<RhinoObject, IO<Unit>> Publish);
    private sealed record Attachment(ShownWidget Shown, Func<object> Request, Func<IO<Unit>, IO<Unit>> Together, Func<object, RhinoObject, Seq<Sample>, IO<Candidate>> Replacement,
        EditSamples Edits, Seq<Binding> Bindings);

    private Attachment? _attachment;
    private readonly record struct Sample(int Index, Binding Binding, Point3d Place);
    private readonly Ref<Seq<Sample>> _queued = Ref(Seq<Sample>());
    private HashMap<int, Binding> _moved;
    private uint _owner;
    private uint _firstGrip;
    private bool _publishing;
    private bool _interrupted;
    private object? _request;

    private GripHost(Attachment attachment) => _attachment = attachment;

    private static Seq<Binding> Bound(Seq<WidgetPart> parts)
        => parts.Filter(static part => part.Input is PartInput.Hold && part.Viewport.IsNone)
            .Choose(static part => Conversions.Present(part.Anchor(ScalarScope.Still)).Map(at => new Binding(part, at))).Strict();

    private bool IsAttached(RhinoObject owner)
        => _attachment is not null && IsGeneration(owner);

    private bool IsGeneration(RhinoObject owner)
        => _owner == owner.RuntimeSerialNumber && _firstGrip is not 0u
            && owner.EnabledGripsId == typeof(GripHost).GUID && owner.GetGrips() is [var first, ..] && first.RuntimeSerialNumber == _firstGrip;

    private IO<Unit> Attach(RhinoObject owner, Seq<Binding> bindings)
        => bindings.IterM(binding => Scopes.Transfer(static () => new CustomGripObject(),
                grip => IO.lift(() => {
                    grip.OriginalLocation = binding.Origin;
                    AddGrip(grip);
                })))
            >> Calls.Accepted(() => (!owner.GripsOn || TurnOff(owner)) && owner.EnableCustomGrips(this) && Attached(owner));

    private bool Attached(RhinoObject owner) {
        (_owner, _firstGrip) = (owner.RuntimeSerialNumber, Grip(0).RuntimeSerialNumber);
        return true;
    }

    private bool Reuse(Seq<Binding> bindings)
        => _attachment is { } held && held.Bindings.Count == bindings.Count
            && held.Bindings.Zip(bindings).ForAll(static row => DisplayIdentity.Same(row.First.Part, row.Second.Part))
            && Adopt(held, bindings);

    private bool Adopt(Attachment held, Seq<Binding> bindings) {
        _ = held.Bindings.Zip(bindings).Map(static (row, index) => (row.First.Origin, Next: row.Second.Origin, Index: index))
            .Filter(static row => row.Origin != row.Next).Iter(row => {
                CustomGripObject grip = Grip(row.Index);
                grip.OriginalLocation = row.Next;
                grip.UndoMove();
            });
        _attachment = held with { Bindings = bindings };
        return true;
    }

    // --- [HOSTING]

    internal static IO<(ShownWidget Shown, IO<Unit> Refreshed)> Open<TState>(WidgetSource<TState>.State source, WidgetHost.Grips host,
        (Widget Widget, WidgetState<TState> State) initial, IO<(Widget Widget, WidgetState<TState> State)> define, Atom<Seq<CameraPicture>> pictures,
        Atom<HashMap<CameraPicture.ReadinessKey, CameraPicture.Availability>> readiness, Func<Widget, WidgetNeeds> unserved, IO<Unit> retire, Store<TState> store,
        Action<Widget, WidgetState<TState>> adopted) where TState : notnull
        => from edits in IO.lift(static () => new EditSamples())
           from staged in IO.lift(static () => Ref(Option<(Widget Widget, WidgetState<TState> State)>.None))
           from painted in OverlayHost<TState>.Open(source, host.Document, initial, define, pictures, readiness, unserved, retire, edits,
               (widget, state) => ignore(staged.Exchange(_ => Some((widget, state))).RunSafe()))
           from enabled in IO.lift(static () => s_enabled.Value).OnMainThread
           from mounted in IO.lift(static () => Ref(Option<GripHost>.None))
           from closing in IO.lift(static () => Ref(value: false))
           let key = (typeof(WidgetHost.Grips), host.Object)
           let replacement = fun((object capture, RhinoObject held, Seq<Sample> samples) => Replaced(source, store, edits, () => closing.Value, capture, held, samples))
           let install = fun((RhinoObject owner, Seq<Binding> bindings) => bindings.IsEmpty ? mounted.Exchange(static _ => None).Map(unit)
               : IO.lift(() => new GripHost(new Attachment(painted.Shown, () => painted.Host.Request, source.Together, replacement, edits, bindings)))
                   .Transferring(grips => grips.Attach(owner, bindings).Map(_ => grips), static grips => grips.Detach() >> IO.lift(grips.Dispose))
                   .Bind(attached => mounted.Exchange(_ => Some(attached)).Map(unit)))
           let attach = fun((RhinoObject owner) => Session.Run(
               from bindings in IO.lift(() => Bound(painted.Host.GripParts))
               from placed in mounted.Value.Filter(held => held.IsAttached(owner)).Match(
                   Some: held => held.Busy || held.Reuse(bindings) ? unitIO
                       : Calls.Accepted(() => TurnOff(owner)).Bind(_ => install(owner, bindings)),
                   None: () => install(owner, bindings))
               select placed).IsSucc)
           from registered in Scopes.Acquired(
               IO.lift(() => Fault.Unless(host.Document.RuntimeData.TryAdd(key, attach), RhinoReason.Taken, key.Object)).OnMainThread,
               _ => IO.lift(() => ignore(host.Document.RuntimeData.Remove(key))).OnMainThread)
           from grips in Scopes.Acquired(Calls.Accepted(() => host.Document.Objects.FindId(host.Object) is { } owner && attach(owner)).OnMainThread,
               _ => closing.Exchange(static _ => true).Map(unit)
                   >> mounted.Exchange(static _ => None).Bind(held => held.Traverse(grips => grips.Close(host.Document, host.Object)).As().Map(unit)).OnMainThread)
           let accepted = IO.lift(() => host.Document is { IsClosing: false }
                   && host.Document.Objects.FindId(host.Object) is { IsDeleted: false } owner
                   && mounted.Value.Exists(active => active.IsAttached(owner))).OnMainThread
               .Bind(live => staged.Exchange(static _ => None).Map(candidate => live
                   ? candidate.Iter(held => adopted(held.Widget, held.State)) : unit))
           from first in accepted
           let reattach = IO.lift(() => !host.Document.IsClosing).Bind(live => when(live, IO.lift(() => {
               _ = Optional(host.Document.Objects.FindId(host.Object)).Filter(owner =>
                   mounted.Value.Match(Some: held => held.IsAttached(owner) || (held._owner != owner.RuntimeSerialNumber && !owner.GripsOn),
                       None: () => !owner.GripsOn))
                   .Iter(owner => ignore(attach(owner)));
               host.Document.Views.Redraw(deferred: true);
           })).As()).OnMainThread >> accepted
           let visibleIn = fun((Guid viewport) => IO.lift(() => {
               using RhinoViewport? port = viewport == Guid.Empty || host.Document.IsClosing ? null : RhinoViewport.FromId(viewport);
               return port is not null
                   && host.Document.Objects.FindId(host.Object) is { IsDeleted: false, Visible: true } owner
                   && owner.IsActiveInViewport(port)
                   && mounted.Value.Exists(held => held.IsAttached(owner));
           }).OnMainThread)
           let presentation = fun((WidgetPresentation shown, object request) => new WidgetPresentation(viewport => visibleIn(viewport).Bind(live =>
               live ? shown.PresentationIn(viewport) : IO.pure(Option<bool>.None)),
               mounted.ValueIO.Bind(held => held.Match(
                   Some: grips => grips.Interrupt(request).Bind(stopped => stopped ? IO.pure(value: true) : shown.Interrupt()),
                   None: shown.Interrupt)),
               () => shown.IsHeld || mounted.Value.Exists(held => ReferenceEquals(held._request, request))))
           select (painted.Shown with {
               Presented = painted.Shown.Presentation.Map(shown => presentation(shown, painted.Host.Request)),
               Refreshed = painted.Shown.Refresh().Bind(shown => reattach.Map(_ => presentation(shown, painted.Host.Request))),
               ViewInput = viewport => visibleIn(viewport).Bind(live => live ? painted.Shown.AcceptsInputIn(viewport) : IO.pure(value: false)),
           }, painted.Refreshed >> reattach);

    private bool Busy => _publishing || GripsMoved || Dragging();

    private static bool TurnOff(RhinoObject owner) {
        owner.GripsOn = false;
        return !owner.GripsOn;
    }

    private IO<Unit> Close(RhinoDoc doc, Guid id) {
        uint serial = doc.RuntimeSerialNumber;
        return Detach().Ensuring(IO.lift(() => RhinoApp.IsRunningHeadless).Bind(headless =>
            headless ? Retry() : IO.lift(() => RhinoApp.Idle += Released))).OnMainThread;

        bool Done()
            => RhinoDoc.FromRuntimeSerialNumber(serial) is not { IsClosing: false } live
                || live.Objects.FindId(id) is not { } owner || !IsGeneration(owner) || (!_publishing && TurnOff(owner));

        IO<Unit> Retry() => MainLoop.Post(IO.lift(Done).Bind(done => done ? unitIO : Retry()));

        void Released(object? sender, EventArgs args) => _ = Done() ? fun(() => RhinoApp.Idle -= Released)() : unit;
    }

    // --- [GRIPS]

    protected override void OnDraw(GripsDrawEventArgs args) {
        _ = Optional(_attachment).Iter(held => ignore(Session.Run(
            when(!_publishing && !_interrupted && !FrameStage.Completes(args.Display) && NewLocation && Dragging(), Queued(held)).As() >> held.Shown.Draw(args.Display))));
        base.OnDraw(args);
    }

    protected override GeometryBase? NewGeometry()
        => RhinoApp.InvokeRequired || _publishing || _interrupted ? null : Optional(_attachment).Bind(held => Session.Run(
            (from preparing in IO.lift(() => _publishing = true)
             from queued in _queued.Exchange(static _ => [])
             from owner in Calls.Of(() => OwnerObject).Bind(found => IO.lift(Fault.Unless(IsAttached(found), RhinoReason.Mismatched, found.Id).Map(_ => found)))
             from sampled in IO.lift(() => Read(held))
             from started in held.Edits.Started(sampled.Map(static row => row.Binding.Part), this)
             from built in held.Replacement(this, owner, sampled).Transferring(made => Offered(held, owner, made), static made => IO.lift(made.Shape.Dispose))
             select built).Ensuring(result => result.IsFail
                ? Released(held).Ensuring(IO.lift(() => ignore(_publishing = false))) : unitIO)).ToOption()).ValueUnsafe();

    protected override void OnReset()
        => ignore(Session.Run(Optional(_attachment).Filter(_ => !_publishing).Traverse(Released).As().Ensuring(IO.lift(() => {
            _interrupted = false;
            base.OnReset();
        }))));

    protected override void OnResetMeshes() => ignore(Session.Run(Detach().Ensuring(IO.lift(base.OnResetMeshes))));

    private IO<Unit> Detach()
        => IO.lift(() => Optional(Interlocked.Exchange(ref _attachment, value: null))).Bind(prior => prior.Filter(_ => !_publishing).Traverse(Released).As().Map(unit)).OnMainThread;

    private IO<Unit> Queued(Attachment held)
        => from requested in IO.lift(() => _request ??= held.Request())
           from samples in IO.lift(() => Read(held))
           from prior in _queued.Exchange(_ => samples)
           from queued in when(prior.IsEmpty && !samples.IsEmpty,
               MainLoop.Post(_queued.Exchange(static _ => []).Bind(latest => !_publishing && !_interrupted && ReferenceEquals(_attachment, held) && Dragging()
                   ? Preview(held, latest) : unitIO))).As()
           select unit;

    private IO<bool> Interrupt(object request)
        => IO.lift(() => Optional(_attachment).Filter(_ => !_publishing && ReferenceEquals(_request, request))).Bind(held => held.Match(
            Some: active => IO.lift(() => _interrupted = true) >> Released(active).Map(static _ => true),
            None: static () => IO.pure(value: false))).OnMainThread;

    private Seq<Sample> Read(Attachment held) {
        Seq<Sample> samples = held.Bindings.Map((binding, index) => (Index: index, Binding: _moved.Find(index).IfNone(binding), Grip: Grip(index)))
            .Filter(row => row.Grip.Moved || _moved.ContainsKey(row.Index)).Map(static row => new Sample(row.Index, row.Binding, row.Grip.CurrentLocation)).Strict();
        NewLocation = false;
        return samples;
    }

    private IO<Unit> Preview(Attachment held, Seq<Sample> sampled)
        => (from keys in HeldKeys.Read
            let modifiers = HeldKeys.Modifiers(keys)
            let begun = sampled.Filter(row => !_moved.ContainsKey(row.Index)).Strict()
            from installed in IO.lift(() => _moved = sampled.Fold(_moved, static (prior, sample) => prior.AddOrUpdate(sample.Index, sample.Binding)))
            from started in held.Edits.Started(sampled.Map(static row => row.Binding.Part), this)
            from written in held.Together(Moved(held.Edits, this, begun, modifiers, EditPhase.Begin)
                >> Moved(held.Edits, this, sampled, modifiers, EditPhase.Preview))
            select unit).Ensuring(outcome => outcome.IsFail ? Released(held) : unitIO);

    private static IO<Unit> Moved(EditSamples edits, object capture, Seq<Sample> sampled, KeyModifiers modifiers, EditPhase phase) {
        ScalarScope scope = edits.Scoped(ScalarScope.Still with { Held = () => modifiers }, capture);
        return sampled.IterM(row => row.Binding.Part.Input is PartInput.Hold { Drag: var drag }
            ? drag.Moved(scope, row.Binding.Origin, row.Place, phase,
                feedback: phase == EditPhase.Preview ? edits.Feedback(capture) : None, carriers: row.Binding.Part.Motions)
            : unitIO);
    }

    private static IO<Candidate> Replaced<TState>(WidgetSource<TState>.State source, Store<TState> store, EditSamples edits, Func<bool> closing,
        object capture, RhinoObject owner, Seq<Sample> sampled) where TState : notnull {
        Candidate Made(GeometryBase shape, ObjectRevision origin, Option<TState> state, IO<Unit> write)
            => new(shape, installed => source.Responses.GripPublication.Published(new GripInstallation<TState>(origin, installed, state),
                IO.lift(closing).Bind(closed => closed ? unitIO : write)));

        return (from eligible in IO.lift(Fault.Unless(!sampled.IsEmpty && Stock(owner), RhinoReason.Unsupported, owner.Id))
                from keys in HeldKeys.Read
                let origin = new ObjectRevision(owner.Id, owner.RuntimeSerialNumber)
                from prepared in Prepared(store, edits, capture, sampled, HeldKeys.Modifiers(keys))
                from candidate in source.Responses.Replaced.Match(
                    Some: make => make(prepared.Candidate, Fidelity.Final).Using(shell => Stock(shell)
                        ? Calls.Of(shell.DuplicateGeometry).Map(shape => Made(shape, origin, Some(prepared.Candidate), prepared.Publish))
                        : IO.fail<Candidate>(Fault.Of(RhinoReason.Unsupported, shell.GetType())),
                        static shell => when(shell.Document is null, IO.lift(shell.Dispose)).As()),
                    None: () => Calls.Of(owner.DuplicateGeometry).Map(shape => Made(shape, origin, Some(prepared.Candidate), prepared.Publish)))
                select candidate).Bracket();
    }

    private static IO<(T Candidate, IO<Unit> Publish)> Prepared<T>(Store<T> store, EditSamples edits, object capture, Seq<Sample> sampled, KeyModifiers modifiers) where T : notnull {
        ScalarScope scope = edits.Scoped(ScalarScope.Still with { Held = () => modifiers }, capture);
        return IO.lift(() => sampled.TraverseM(row => row.Binding.Part.Input is PartInput.Hold { Drag: var drag }
                ? drag.Prepared(scope, row.Binding.Origin, row.Place, row.Binding.Part.Motions)
                : Fault.Of(RhinoReason.Mismatched, row.Index)).As().Map(static rows => rows.Flatten().Strict()))
            .Bind(store.Prepare);
    }

    private static bool Stock(RhinoObject owner)
        => owner.GetType().Assembly == typeof(RhinoObject).Assembly
            && owner is not (CustomBrepObject or CustomCurveObject or CustomMeshObject or CustomPointObject)
            && owner.Geometry is Curve or Brep or Surface or Rhino.Geometry.Point or PointCloud or Mesh;

    private IO<GeometryBase> Offered(Attachment held, RhinoObject owner, Candidate candidate)
        => Scopes.Transfer(() => new GeometryPublication(owner.Document.RuntimeSerialNumber, new ObjectRevision(owner.Id, owner.RuntimeSerialNumber),
                installed => installed.Traverse(candidate.Publish).As().Map(unit)
                    .Ensuring(Released(held).Ensuring(IO.lift(() => ignore(_publishing = false))))),
            pending => pending.Mark(candidate.Shape) >> pending.Watch).Map(_ => candidate.Shape);

    private sealed class GeometryPublication(uint document, ObjectRevision origin, Func<Option<RhinoObject>, IO<Unit>> terminal) : IDisposable {
        private readonly object _request = new();
        private Seq<ObjectRevision> _added;
        private uint _replacement;
        private bool _closed;

        internal IO<Unit> Mark(GeometryBase geometry)
            => IO.lift(() => geometry.HasUserData ? Optional(geometry.UserData.Find(typeof(GripGeometryReceipt)) as GripGeometryReceipt) : None)
                .Bind(found => found.Match(
                    Some: existing => IO.lift(() => ignore(existing.Request = new(_request))),
                    None: () => Scopes.Transfer(static () => new GripGeometryReceipt(),
                        receipt => IO.lift(() => ignore(receipt.Request = new(_request)))
                            >> Calls.Accepted(() => geometry.UserData.Add(receipt))).Uninterrupted));

        internal IO<Unit> Watch => IO.lift(() => {
            RhinoDoc.ReplaceRhinoObject += Replacing;
            RhinoDoc.AddRhinoObject += Added;
            RhinoDoc.CloseDocument += Closing;
        }) >> (RhinoApp.IsRunningHeadless ? MainLoop.Post(IO.lift(() => Complete(Installed()))) : IO.lift(() => RhinoApp.Idle += Idle));

        private bool Matches(GripGeometryReceipt receipt)
            => receipt.Request is { } marker && marker.TryGetTarget(out object? request) && ReferenceEquals(request, _request);

        private bool Matches(RhinoObject owner)
            => owner.Geometry is { HasUserData: true } geometry
                && geometry.UserData.Find(typeof(GripGeometryReceipt)) is GripGeometryReceipt receipt && Matches(receipt);

        private void Replacing(object? sender, RhinoReplaceObjectEventArgs args)
            => _replacement = args.DocumentSerialNumber == document && args.Document is { UndoActive: false, RedoActive: false } && args.ObjectId == origin.Id
                && args.OldRhinoObject?.RuntimeSerialNumber == origin.RuntimeSerialNumber && args.NewRhinoObject is { } next && Matches(next)
                    ? next.RuntimeSerialNumber : _replacement;

        private void Added(object? sender, RhinoObjectEventArgs args)
            => _added = args.TheObject is { } next && next.Document is { UndoActive: false, RedoActive: false } doc
                && doc.RuntimeSerialNumber == document && Matches(next)
                ? _added.Add(new ObjectRevision(next.Id, next.RuntimeSerialNumber)) : _added;

        private Option<RhinoObject> Installed()
            => RhinoDoc.FromRuntimeSerialNumber(document) is not { IsClosing: false } live ? None
                : _added.Distinct().Filter(added => _replacement is not 0u ? added.Id == origin.Id && added.RuntimeSerialNumber == _replacement
                       : added.Id != origin.Id && live.Objects.FindId(origin.Id)?.RuntimeSerialNumber == origin.RuntimeSerialNumber)
                    .Choose(added => Optional(live.Objects.FindId(added.Id))
                        .Filter(owner => !owner.IsDeleted && owner.RuntimeSerialNumber == added.RuntimeSerialNumber && Matches(owner)))
                    .Take(2).Strict() is [var installed] ? Some(installed) : None;

        private void Closing(object? sender, DocumentEventArgs args) => _ = args.DocumentSerialNumber == document ? Complete(None) : unit;

        private void Idle(object? sender, EventArgs args) => _ = Complete(Installed());

        private Unit Complete(Option<RhinoObject> installed)
            => _closed ? unit : fun(Dispose)().Return(installed.Iter(owner => _ =
                owner.Geometry is { HasUserData: true } geometry
                && geometry.UserData.Find(typeof(GripGeometryReceipt)) is GripGeometryReceipt receipt && Matches(receipt)
                    ? geometry.UserData.Remove(receipt) ? fun(receipt.Dispose)() : ignore(receipt.Request = null) : unit)
                .Return(ignore(Session.Run(terminal(installed)))));

        public void Dispose() {
            _closed = true;
            RhinoApp.Idle -= Idle;
            RhinoDoc.CloseDocument -= Closing;
            RhinoDoc.AddRhinoObject -= Added;
            RhinoDoc.ReplaceRhinoObject -= Replacing;
        }
    }

    private IO<Unit> Released(Attachment held)
        => _queued.Exchange(static _ => []).Map(unit) >> IO.lift(() => {
            _request = null;
            HashMap<int, Binding> moved = _moved;
            _moved = default;
            return toSeq(moved.Values).Strict();
        }).Bind(bindings => held.Edits.Release(this).Bind(owned => !owned || bindings.IsEmpty ? unitIO : held.Together(bindings.IterM(binding =>
            binding.Part.Moved(ScalarScope.Still, binding.Origin, EditPhase.Cancel)))));

    protected override GripObject? NeighborGrip(int gripIndex, int dr, int ds, int dt, bool wrap)
        => (ds, dt, gripIndex + dr) switch {
            (0, 0, var at) when at >= 0 && at < GripCount => Grip(at),
            _ => base.NeighborGrip(gripIndex, dr, ds, dt, wrap),
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SelectedGrips {
    public static IO<Seq<Guid>> Morph(RhinoDoc doc, string name, SpaceMorph morph)
        => IO.lift(() => Calls.Each(toSeq(doc.Objects.GetSelectedObjects(includeLights: false, includeGrips: true).OfType<GripObject>()
                .DistinctBy(static grip => grip.RuntimeSerialNumber)), static (grip, _) => GripReference.InstalledOf(grip)
                    .ToFin(Fault.Of(RhinoReason.Missing, grip.OwnerId))))
            .Bind(installed => installed.IsEmpty ? IO.pure(Seq<Guid>()) : Grips.PublishMotion(doc, installed.Map<GripReference>(static row => row),
                    morph, GripOrigin.Current, GripCommit.InPlace, name, new Redraw.AllViews(Deferred: true))
                .Bind(static committed => IO.lift(committed.Value.Refusal.Match(
                    Some: error => Fin.Fail<Seq<Guid>>(Fault.Of(RhinoReason.Declined, committed.Value, inner: error)),
                    None: () => committed.Value.Updated))))
            .OnMainThread;
}
