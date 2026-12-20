using System.Collections.Generic;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.DocObjects.Custom;

namespace Rasm.RhinoCommon.Documents.Objects;

// --- [TYPES] ---------------------------------------------------------------------------

public enum GripCommit {
    InPlace = (int)rhino_grip_commit.in_place,
    Copies = (int)rhino_grip_commit.copies,
    GroupedCopies = (int)rhino_grip_commit.grouped_copies,
}

public enum GripOrigin { Original, Current }

// --- [MODELS] --------------------------------------------------------------------------

public closed record GripSet {
    public sealed record Off : GripSet;

    public sealed record ControlPoints : GripSet;

    public sealed record EditPoints : GripSet;

    public sealed record Custom(Guid Kind) : GripSet;

    public static GripSet Of(RhinoObject owner)
        => owner switch {
            { GripsOn: false } => new Off(),
            { EditPointGripsOn: true } => new EditPoints(),
            _ => FromKind(owner.EnabledGripsId),
        };

    internal static GripSet FromKind(Guid kind) => kind == Guid.Empty ? new ControlPoints() : new Custom(kind);
}

public closed record GripReference(Guid OwnerId, GripSet Set) {
    public sealed record Indexed(Guid OwnerId, GripSet Set, int Index) : GripReference(OwnerId, Set) {
        public Indexed(Guid ownerId, Guid kind, int index) : this(ownerId, GripSet.FromKind(kind), index) { }
    }

    public sealed record SubD(Guid OwnerId, GripSet Set, uint ComponentId) : GripReference(OwnerId, Set) {
        public SubD(Guid ownerId, Guid kind, uint componentId) : this(ownerId, GripSet.FromKind(kind), componentId) { }
    }

    public sealed record Installed(Guid OwnerId, GripSet Set, uint DocumentSerial, uint OwnerSerial, uint GripSerial) : GripReference(OwnerId, Set) {
        internal Fin<GripObject> Current(RhinoDoc doc, Option<int> index = default)
            => doc.RuntimeSerialNumber != DocumentSerial
                ? Fault.Of(RhinoReason.Mismatched, this, index)
                : RhinoObject.FromRuntimeSerialNumber(GripSerial) switch {
                    GripObject { IsDeleted: false, Owner: { IsDeleted: false, Document.RuntimeSerialNumber: var document } owner } found
                        when document == DocumentSerial && owner.RuntimeSerialNumber == OwnerSerial && owner.Id == OwnerId && GripSet.Of(owner) == Set => found,
                    _ => Fault.Of(RhinoReason.Missing, this, index),
                };
    }

    public static Option<GripReference> Of(GripObject grip)
        => Optional(grip.Owner).Bind(owner => GripSet.Of(owner) switch {
            GripSet.Off => Option<GripReference>.None,
            var set => Some(Of(owner.Id, set, grip)),
        });

    public static Option<Installed> InstalledOf(GripObject grip)
        => grip is { IsDeleted: false, Owner: { IsDeleted: false, Document: { IsClosing: false } doc } owner } && GripSet.Of(owner) is not GripSet.Off and var set
            ? Some(new Installed(owner.Id, set, doc.RuntimeSerialNumber, owner.RuntimeSerialNumber, grip.RuntimeSerialNumber))
            : None;

    public IO<GripObject> Find(RhinoDoc doc)
        => IO.lift(() => this is Installed held ? held.Current(doc) : Conversions.Required(doc.Objects.FindId(OwnerId), subject: this).Bind(owner =>
            Fault.Unless(GripSet.Of(owner) == Set, RhinoReason.Mismatched, this)
                .Bind(_ => Unique(Available(owner).Filter(row => row.Reference == this).Map(static row => row.Grip), this)))).OnMainThread;

    internal static Seq<(GripReference Reference, GripObject Grip)> Available(RhinoObject owner) {
        Guid id = owner.Id;
        GripSet set = GripSet.Of(owner);
        return set is GripSet.Off ? [] : Conversions.Rows(owner.GetGrips()).Map(grip => (Of(id, set, grip), grip));
    }

    internal static Fin<Seq<(GripReference Reference, GripObject Grip)>> Resolve(Seq<GripReference> grips, Seq<RhinoObject> owners) {
        FrozenSet<Guid> semantic = grips.Filter(static key => key is not Installed).Map(static key => key.OwnerId).ToFrozenSet();
        ILookup<GripReference, GripObject> available = owners.Filter(owner => semantic.Contains(owner.Id)).Bind(Available)
            .ToLookup(static row => row.Reference, static row => row.Grip);
        FrozenDictionary<uint, RhinoObject> installed = owners.DistinctBy(static owner => owner.RuntimeSerialNumber)
            .ToFrozenDictionary(static owner => owner.RuntimeSerialNumber);
        return Calls.Each(grips, (key, index) => (key switch {
            Installed held when installed.TryGetValue(held.OwnerSerial, out RhinoObject? owner) && owner.Document is { } doc => held.Current(doc, index),
            Installed => Fault.Of(RhinoReason.Missing, key, index),
            Indexed or SubD => Unique(available[key], key, index),
        }).Map(active => (Reference: key, Grip: active)))
            .Map(static found => toSeq(found.DistinctBy(static row => row.Grip.RuntimeSerialNumber)).Strict());
    }

    private static Fin<GripObject> Unique(IEnumerable<GripObject> matches, GripReference key, Option<int> index = default)
        => matches.Take(2).ToArray() switch {
            [GripObject found] => found,
            [] => Fault.Of(RhinoReason.Missing, key, index),
            _ => Fault.Of(RhinoReason.Mismatched, key, index),
        };

    private static GripReference Of(Guid owner, GripSet set, GripObject grip)
        => grip.SubDComponentId switch {
            0u => new Indexed(owner, set, grip.Index),
            var component => new SubD(owner, set, component),
        };
}

public closed record GripControlPoint {
    public sealed record Curve(int Index) : GripControlPoint;
    public sealed record Surface(int U, int V) : GripControlPoint;
    public sealed record Cage(int R, int S, int T) : GripControlPoint;
    public sealed record Mesh(uint Vertex) : GripControlPoint;
    public sealed record SubD(uint Component) : GripControlPoint;
}

public sealed record GripPublication(
    uint DocumentSerial, Seq<(ObjectRevision Owner, Option<ObjectRevision> Installed)> Revisions, Seq<ObjectRevision> PendingRevisions, Option<Error> Refusal) {
    public Seq<(Guid Owner, Option<Guid> Installed)> Processed
        => Revisions.Map(static row => (row.Owner.Id, row.Installed.Map(static installed => installed.Id))).Strict();

    public Seq<Guid> Pending => PendingRevisions.Map(static revision => revision.Id).Strict();

    public Seq<Guid> Updated => Revisions.Choose(static row => row.Installed.Map(static installed => installed.Id)).Strict();
}

public readonly union GripParameters(double, ValueTuple<double, double>, ValueTuple<double, double, double>);

public readonly union GripMotion(Transform, Vector3d, Point3d, SpaceMorph, Func<Seq<Point3d>, IO<Seq<Point3d>>>);

public sealed record CustomGripsDefinition<T>(
    ObjectGripsType GripsType,
    Func<RhinoObject, Fin<(T State, Seq<Point3d> Locations)>> Build,
    Func<T, Seq<Point3d>, Fin<GeometryBase>> Geometry) where T : notnull {
    public Option<Func<T, Seq<Point3d>, GripsDrawEventArgs, IO<Unit>>> Drawn { get; init; }

    public Option<Func<T, MeshType, IO<Unit>>> UpdatedMesh { get; init; }

    public Option<Func<T, int, (int Dr, int Ds, int Dt), bool, Option<int>>> Neighbor { get; init; }

    public IO<Unit> Register<TGrips>(Func<T, Seq<Point3d>, TGrips> create) where TGrips : DefinedObjectGrips<TGrips, T>, IDefined<CustomGripsDefinition<T>>
        => IO.lift(() => CustomObjectGrips.RegisterGripsEnabler(
            owner => Optional(owner).Iter(live => Build(live).Iter(pair => {
                TGrips grips = create(pair.State, pair.Locations);
                if (!live.EnableCustomGrips(grips)) grips.Dispose();
            })),
            typeof(TGrips))).OnMainThread;
}

// --- [SERVICES] ------------------------------------------------------------------------

public abstract class DefinedObjectGrips<TSelf, T> : CustomObjectGrips
    where TSelf : DefinedObjectGrips<TSelf, T>, IDefined<CustomGripsDefinition<T>> where T : notnull {
    private readonly T _state;

    protected DefinedObjectGrips(T state, Seq<Point3d> locations) : base(TSelf.Definition.GripsType) {
        _state = state;
        foreach (Point3d point in locations) {
            CustomGripObject? grip = new();
            try {
                grip.OriginalLocation = point;
                AddGrip(grip);
                grip = null;
            } finally {
                grip?.Dispose();
            }
        }
    }

    private Seq<Point3d> CurrentLocations()
        => toSeq(Range(0, GripCount)).Map(index => Grip(index).CurrentLocation).Strict();

    protected sealed override GeometryBase? NewGeometry()
        => TSelf.Definition.Geometry(_state, CurrentLocations())
            .Map(static geometry => geometry.IsDocumentControlled ? geometry.Duplicate() : geometry).ToOption().ValueUnsafe();

    protected sealed override void OnDraw(GripsDrawEventArgs args) {
        TSelf.Definition.Drawn.Iter(draw => ignore(Session.Run(draw(_state, CurrentLocations(), args))));
        base.OnDraw(args);
    }

    protected sealed override void OnUpdateMesh(MeshType meshType) {
        TSelf.Definition.UpdatedMesh.Iter(update => ignore(Session.Run(update(_state, meshType))));
        base.OnUpdateMesh(meshType);
    }

    protected sealed override GripObject? NeighborGrip(int gripIndex, int dr, int ds, int dt, bool wrap)
        => TSelf.Definition.Neighbor
            .Bind(find => find(_state, gripIndex, (dr, ds, dt), wrap))
            .Filter(index => index >= 0 && index < GripCount)
            .Match(Some: Grip, None: () => base.NeighborGrip(gripIndex, dr, ds, dt, wrap));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static unsafe class Grips {

    public static IO<Seq<GripReference>> Read(RhinoDoc doc, ObjectTarget owners)
        => owners.In(doc).Map(static found => found.Bind(GripReference.Available).Map(static row => row.Reference).Strict()).OnMainThread;

    public static IO<Seq<GripReference.Installed>> Capture(RhinoDoc doc, Seq<GripReference> grips)
        => IO.lift(() => Resolved(doc, grips).Bind(found => Calls.Each(found, static (grip, index) => Installed(grip, index)))).OnMainThread;

    public static IO<Seq<Guid>> Commit(RhinoDoc doc, ObjectTarget owners, GripCommit commit)
        => IO.lift(() => Conversions.Known(commit)).Bind(valid => Commits.Commit(doc, nameof(Commit),
            Published(doc, owners, valid, keepStationary: false).Bind(result => IO.lift(result.Refusal.Match(
                Some: error => Fin.Fail<Seq<Guid>>(Fault.Of(RhinoReason.Declined, result, inner: error)),
                None: () => result.Updated))), new Redraw.Silent())).Map(static committed => committed.Value);

    public static IO<Committed<GripPublication>> Publish(RhinoDoc doc, ObjectTarget owners, GripCommit commit, string name, Option<Redraw> redraw = default)
        => IO.lift(() => Conversions.Known(commit)).Bind(valid => Commits.Commit(doc, name, Published(doc, owners, valid, keepStationary: true), redraw));

    private static IO<GripPublication> Published(RhinoDoc doc, ObjectTarget owners, GripCommit commit, bool keepStationary)
        => owners.In(doc).Bind(found => IO.lift(() => PublishOwners(doc, toSeq(found.DistinctBy(static owner => owner.RuntimeSerialNumber))
            .Map(static owner => (ObjectRevision.Of(owner), Grip: 0u)).Strict(), commit, keepStationary))).OnMainThread;

    private static Fin<GripPublication> PublishOwners(
        RhinoDoc doc, Seq<(ObjectRevision Owner, uint Grip)> targets, GripCommit commit, bool keepStationary, Func<uint, Fin<Unit>>? prepare = null)
        => targets switch {
            [] => new GripPublication(doc.RuntimeSerialNumber, [], [], None),
            _ when Native.Available => PublishNative(doc, targets, commit, keepStationary, prepare),
            _ => PublishManaged(doc, targets, commit, prepare),
        };

    private static Fin<GripPublication> PublishNative(
        RhinoDoc doc, Seq<(ObjectRevision Owner, uint Grip)> targets, GripCommit commit, bool keepStationary, Func<uint, Fin<Unit>>? prepare) {
        Seq<rhino_grip_owner> revisions = targets.Map(static target => new rhino_grip_owner {
            owner_serial = target.Owner.RuntimeSerialNumber,
            grip_serial = target.Grip,
        }).Strict();
        uint document = doc.RuntimeSerialNumber;
        using GripPreparation? preparation = prepare is null ? null : new(prepare);
        rhino_grip_prepare before = preparation?.Receiver ?? default;
        return Native.Pinned(revisions, owners => Native.Rows<rhino_status, rhino_grip_update, (ObjectRevision Owner, Option<ObjectRevision> Installed)>(
            (commit, targets), static update => (new ObjectRevision(update.owner, update.owner_serial),
                Conversions.Present(update.installed_serial).Map(serial => new ObjectRevision(update.installed, serial))),
            (stopped, rows) => DocumentNative.rhino_grips_publish(document, owners, (nuint)revisions.Count, (rhino_grip_commit)commit, keepStationary, before, stopped, rows)))
            .Map(result => Complete(targets, new GripPublication(document, result.Rows, [], (preparation?.Refusal ?? None)
                || result.Value.ToFin(commit, unit, result.Rows.Count).Match(Succ: static _ => Option<Error>.None, Fail: static error => Some(error)))));
    }

    private sealed class GripPreparation : IDisposable {
        private GCHandle<Func<uint, rhino_status>> _context;

        public GripPreparation(Func<uint, Fin<Unit>> prepare)
            => _context = new(owner => Try.lift<Unit>(() => prepare(owner)).Run().Match(
                Succ: static _ => rhino_status.done,
                Fail: error => {
                    Refusal = Some(error);
                    return rhino_status.declined;
                }));

        public Option<Error> Refusal { get; private set; }
        public rhino_grip_prepare Receiver => new() { context = (void*)GCHandle<Func<uint, rhino_status>>.ToIntPtr(_context), before_owner = &PrepareOwner };

        [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
        private static rhino_status PrepareOwner(void* context, uint owner)
            => Native.Dispatch<Func<uint, rhino_status>>(context, prepare => prepare(owner));

        public void Dispose() => _context.Dispose();
    }

    private static Fin<GripPublication> PublishManaged(
        RhinoDoc doc, Seq<(ObjectRevision Owner, uint Grip)> targets, GripCommit commit, Func<uint, Fin<Unit>>? prepare) {
        uint document = doc.RuntimeSerialNumber;
        Fin<Unit> Active()
            => Fault.Unless(RhinoDoc.ActiveDoc is { IsClosing: false } active && active.RuntimeSerialNumber == document, RhinoReason.Unsupported, document);

        Fin<RhinoObject> Live((ObjectRevision Owner, uint Grip) target)
            => doc.Objects.FindId(target.Owner.Id) switch {
                { IsDeleted: false, GripsOn: true, Document.RuntimeSerialNumber: var serial } found
                    when serial == document && found.RuntimeSerialNumber == target.Owner.RuntimeSerialNumber
                        && (target.Grip is 0 || (RhinoObject.FromRuntimeSerialNumber(target.Grip) is GripObject {
                            IsDeleted: false, Owner.RuntimeSerialNumber: var owner
                        } && owner == found.RuntimeSerialNumber)) => found,
                { IsDeleted: false } => Fault.Of(RhinoReason.Mismatched, target),
                _ => Fault.Of(RhinoReason.Missing, target),
            };

        GripPublication Install(GripPublication result, (ObjectRevision Owner, uint Grip) target)
            => Try.lift<ObjectRevision>(() =>
                from ready in prepare?.Invoke(target.Owner.RuntimeSerialNumber) ?? unit
                from active in Active()
                from owner in Live(target)
                from installed in Optional(doc.Objects.GripUpdate(owner, deleteOriginal: commit is GripCommit.InPlace)).ToFin(Fault.Of(RhinoReason.Declined, target))
                select ObjectRevision.Of(installed)).Run().Match(
                    Succ: installed => result with {
                        Revisions = result.Revisions.Add((target.Owner, Some(installed))),
                        Refusal = Try.lift<Unit>(() =>
                            from present in Fault.Unless(doc.Objects.FindId(installed.Id)?.RuntimeSerialNumber == installed.RuntimeSerialNumber,
                                RhinoReason.Missing, installed)
                            from disposition in Fault.Unless((commit is GripCommit.InPlace) == (installed.Id == target.Owner.Id)
                                && (commit is GripCommit.InPlace || doc.Objects.FindId(target.Owner.Id)?.RuntimeSerialNumber == target.Owner.RuntimeSerialNumber),
                                RhinoReason.Mismatched, (target.Owner, installed))
                            select unit).Run().Match(Succ: static _ => Option<Error>.None, Fail: Some),
                    },
                    Fail: error => result with { Refusal = Some(error) });

        return from supported in Fault.Unless(commit is not GripCommit.GroupedCopies, RhinoReason.Unsupported, commit)
               from active in Active()
               select Complete(targets, targets.FoldWhile(new GripPublication(document, [], [], None), Install, static step => step.State.Refusal.IsNone));
    }

    private static GripPublication Complete(Seq<(ObjectRevision Owner, uint Grip)> targets, GripPublication publication)
        => publication with { PendingRevisions = targets.Skip(publication.Revisions.Count).Map(static target => target.Owner).Strict() };

    public static IO<Seq<Guid>> Show(RhinoDoc doc, ObjectTarget owners, GripSet set)
        => owners.In(doc).Bind(found => IO.lift(() => Calls.Each(found, (owner, index) => {
            ObjectRevision revision = ObjectRevision.Of(owner);
            GripSet prior = GripSet.Of(owner);
            bool turned = set switch {
                _ when prior == set => true,
                GripSet.Off => TurnedOff(owner),
                GripSet.ControlPoints => owner.EnableGrips(Guid.Empty),
                GripSet.EditPoints => owner.EnableEditPointGrips(),
                GripSet.Custom { Kind: var kind } => kind != Guid.Empty && owner.EnableGrips(kind),
            };
            return from accepted in Fault.Unless(turned, RhinoReason.Declined, revision, index)
                   from current in Conversions.Required(doc.Objects.FindId(revision.Id), index, revision)
                   from same in Fault.Unless(current.RuntimeSerialNumber == revision.RuntimeSerialNumber, RhinoReason.Mismatched, revision, index)
                   from shown in Fault.Unless(GripSet.Of(current) == set, RhinoReason.Mismatched, revision, index)
                   select Conversions.Present(prior != set, revision.Id);
        }).Map(static changes => changes.Somes().Strict()))).OnMainThread;

    private static bool TurnedOff(RhinoObject owner) {
        owner.GripsOn = false;
        return !owner.GripsOn;
    }

    public static IO<Unit> Drag(RhinoDoc doc, Seq<GripReference> grips, (Vector3d By, Line Pointer, Guid Viewport) motion)
        => Capture(doc, grips).Bind(held => IO.lift(() => {
            Seq<uint> serials = held.Map(static grip => grip.GripSerial).Strict();
            return serials.IsEmpty ? unit : Native.Pinned(serials, indices => Native.Value<byte>(motion, _ =>
                DocumentNative.rhino_grips_drag_serials(doc.RuntimeSerialNumber, motion.Viewport, motion.Pointer, motion.By, indices, (nuint)serials.Count))).Map(static _ => unit);
        })).OnMainThread;

    public static IO<Unit> Move(RhinoDoc doc, Seq<GripReference> grips, GripMotion motion)
        => Move(doc, grips, motion, GripOrigin.Original);

    public static IO<Unit> Move(RhinoDoc doc, Seq<GripReference> grips, GripMotion motion, GripOrigin origin)
        => PlanMotion(doc, grips, motion, origin).Bind(edits => IO.lift(() => ApplyMotion(doc, edits, static _ => unit))).OnMainThread;

    public static IO<Committed<GripPublication>> PublishMotion(
        RhinoDoc doc, Seq<GripReference> grips, GripMotion motion, GripOrigin origin, GripCommit commit, string name,
        Option<Redraw> redraw = default, Option<Seq<Point3d>> expectedCurrent = default)
        => IO.lift(() => Conversions.Known(commit))
            .Bind(valid => PlanMotion(doc, grips, motion, origin, expectedCurrent).Bind(edits => Commits.Commit(doc, name,
                IO.lift(() => PublishMotion(doc, edits, valid)), redraw))).OnMainThread;

    private readonly record struct GripPose(Point3d Original, Point3d Current, double Weight, bool Moved, Option<Transform> Full) {
        internal static Fin<GripPose> Of(RhinoDoc doc, GripObject grip) {
            GripPose Pose(Option<Transform> full) => new(grip.OriginalLocation, grip.CurrentLocation, grip.Weight, grip.Moved, full);
            return Native.Available ? ReadTransformation(doc, grip).Map(read => Pose(Conversions.Present(read.Full, read.Value))) : Pose(None);
        }
    }

    private readonly record struct GripEdit(GripReference.Installed Address, GripPose Before, Action<GripObject> Place, bool Changes);

    private static IO<Seq<GripEdit>> PlanMotion(RhinoDoc doc, Seq<GripReference> grips, GripMotion motion, GripOrigin origin, Option<Seq<Point3d>> expectedCurrent = default) {
        Fin<(GripReference.Installed Address, GripPose Before)> CapturePose(GripObject grip, int index)
            => from address in Installed(grip, index)
               from pose in GripPose.Of(doc, grip)
               select (address, pose);

        return (from start in IO.lift(() => Conversions.Known(origin))
                let current = start is GripOrigin.Current
                from captured in IO.lift(() => Resolved(doc, grips).Bind(found => Calls.Each(found, CapturePose)))
                let live = captured.Map(static row => row.Before.Current).Strict()
                from same in IO.lift(Fault.Unless(expectedCurrent.ForAll(expected => expected.SequenceEqual(live)), RhinoReason.Mismatched, grips))
                from points in Positions(motion, current ? live : captured.Map(static row => row.Before.Original).Strict())
                let targets = points.Strict()
                from sized in IO.lift(Fault.Unless(targets.Count == captured.Count, RhinoReason.Mismatched, (targets.Count, captured.Count)))
                from edits in IO.lift(() => Calls.Each(captured, (row, index) => PlanEdit(row.Address, row.Before, targets[index], motion, current, index)))
                select edits).OnMainThread;
    }

    private static Fin<GripEdit> PlanEdit(GripReference.Installed address, GripPose before, Point3d target, GripMotion motion, bool current, int index)
        => Fault.Unless(target.IsValid, RhinoReason.Invalid, target, index).Bind<GripEdit>(_ => motion switch {
            Transform transform => Fault.Ensure(current ? transform * before.Full.IfNone(() => Transform.Translation(before.Current - before.Original)) : transform,
                static value => value.IsValid && value.IsAffine, RhinoReason.Invalid)
                .Map(next => new GripEdit(address, before, grip => grip.Move(next),
                    before.Full.Match(Some: previous => previous != next, None: () => target != before.Current || !transform.IsTranslation))),
            Vector3d delta when !current => new GripEdit(address, before, grip => grip.Move(delta), target != before.Current || before.Full.IsSome),
            Vector3d or Point3d or SpaceMorph or Func<Seq<Point3d>, IO<Seq<Point3d>>> => new GripEdit(address, before, grip => grip.Move(target), target != before.Current),
            null => Fault.Of(RhinoReason.Invalid, nameof(motion), index),
        });

    private static Fin<GripObject> AtPose(RhinoDoc doc, GripEdit edit, GripPose expected, Option<int> index = default)
        => from grip in edit.Address.Current(doc, index)
           from pose in GripPose.Of(doc, grip)
           from same in Fault.Unless(pose == expected, RhinoReason.Mismatched, edit.Address, index)
           select grip;

    private static Fin<Unit> ApplyMotion(RhinoDoc doc, Seq<GripEdit> edits, Func<GripEdit, Fin<Unit>> record)
        => Calls.Each(edits, (edit, index) => AtPose(doc, edit, edit.Before, index))
            .Bind(_ => edits.FoldM(unit, (_, edit) => AtPose(doc, edit, edit.Before).Bind(grip => {
                edit.Place(grip);
                return record(edit);
            })).As());

    private static Fin<GripPublication> PublishMotion(RhinoDoc doc, Seq<GripEdit> plan, GripCommit commit) {
        Seq<GripEdit> changes = plan.Filter(static edit => edit.Changes).Strict();
        Seq<(ObjectRevision Owner, uint Grip)> targets = toSeq(changes.DistinctBy(static edit => edit.Address.OwnerSerial))
            .Map(static edit => (new ObjectRevision(edit.Address.OwnerId, edit.Address.OwnerSerial), edit.Address.GripSerial)).Strict();
        FrozenSet<uint> edited = changes.Map(static edit => edit.Address.GripSerial).ToFrozenSet();
        List<(GripEdit Edit, GripPose After)> applied = [];

        Fin<Unit> Available(uint serial)
            => Conversions.Required(doc.Objects.Find(serial), subject: serial).Bind(owner =>
                Fault.Unless(Conversions.Rows(owner.GetGrips()).ForAll(grip => !grip.Moved || edited.Contains(grip.RuntimeSerialNumber)), RhinoReason.Taken, serial));

        Fin<GripPublication> Publish()
            => from supported in Fault.Unless(commit is not GripCommit.GroupedCopies || Native.Available || targets.IsEmpty, RhinoReason.Unsupported, commit)
               from available in Calls.Each(targets, (target, _) => Available(target.Owner.RuntimeSerialNumber))
               from moved in ApplyMotion(doc, changes, edit => edit.Address.Current(doc).Bind(grip => GripPose.Of(doc, grip))
                   .Map(pose => fun(() => applied.Add((edit, pose)))()))
               let byOwner = applied.ToLookup(static row => row.Edit.Address.OwnerSerial)
               from published in PublishOwners(doc, targets, commit, keepStationary: true, prepare: serial =>
                   from ready in Available(serial)
                   from live in Calls.Each(toSeq(byOwner[serial]), (row, index) => AtPose(doc, row.Edit, row.After, index))
                   select unit)
               select published;

        Fin<GripPublication> outcome = Try.lift<GripPublication>(Publish).Run();
        FrozenSet<uint> installed = outcome.Match(
            Succ: result => result.Revisions.Filter(static row => row.Installed.IsSome).Map(static row => row.Owner.RuntimeSerialNumber).ToFrozenSet(),
            Fail: static _ => []);
        Seq<Error> failures = toSeq(Enumerable.Reverse(applied))
            .Filter(row => commit is not GripCommit.InPlace || !installed.Contains(row.Edit.Address.OwnerSerial))
            .Choose(row => Try.lift<Unit>(() => Restore(doc, row.Edit, row.After, installed.Contains(row.Edit.Address.OwnerSerial)))
                .Run().Match(Succ: static _ => Option<Error>.None, Fail: static error => Some(error))).Strict();
        return failures.IsEmpty ? outcome : outcome.Match(
            Succ: result => result with { Refusal = Some(Error.Many(result.Refusal.ToSeq() + failures)) },
            Fail: error => Fin.Fail<GripPublication>(Error.Many(Seq(error) + failures)));
    }

    private static Fin<Unit> Restore(RhinoDoc doc, GripEdit edit, GripPose after, bool copied) {
        bool Reset(GripPose pose) => pose.Original == edit.Before.Original && pose.Current == pose.Original
            && pose.Weight == edit.Before.Weight && !pose.Moved && pose.Full.IsNone;

        Fin<Unit> Replay()
            => !edit.Before.Moved && edit.Before.Full.IsNone ? unit
                : from grip in edit.Address.Current(doc)
                  from pose in GripPose.Of(doc, grip)
                  select Reset(pose) ? edit.Before.Full.Match(
                      Some: transform => fun(() => grip.Move(transform))(),
                      None: () => fun(() => grip.Move(edit.Before.Current))()) : unit;

        return (from grip in edit.Address.Current(doc)
                from pose in GripPose.Of(doc, grip)
                from restored in pose == after ? Fin.Succ(fun(grip.UndoMove)()).Bind(_ => Replay())
                    : copied && Reset(pose) ? Replay() : unit
                select restored).Match<Fin<Unit>>(Succ: static _ => unit, Fail: static error =>
                    error.Only(RhinoReason.Missing, RhinoReason.Mismatched) ? unit : error);
    }

    private static IO<Seq<Point3d>> Positions(GripMotion motion, Seq<Point3d> origins)
        => motion switch {
            Transform transform => IO.lift(() => Fault.Unless(transform.IsValid && transform.IsAffine, RhinoReason.Invalid, transform).Map(_ => origins.Map(origin => transform * origin))),
            Vector3d delta => IO.lift(() => Fault.Unless(delta.IsValid, RhinoReason.Invalid, delta).Map(_ => origins.Map(origin => origin + delta))),
            Point3d location => IO.lift(() => Fault.Unless(location.IsValid, RhinoReason.Invalid, location).Map(_ => origins.Map(_ => location))),
            SpaceMorph morph => IO.lift(() => origins.Map(morph.MorphPoint).Strict()),
            Func<Seq<Point3d>, IO<Seq<Point3d>>> map => origins.IsEmpty ? IO.pure(origins) : map(origins),
            null => IO.fail<Seq<Point3d>>(Fault.Of(RhinoReason.Invalid, nameof(motion))),
        };

    public static IO<Unit> UndoMove(RhinoDoc doc, Seq<GripReference> grips)
        => Capture(doc, grips).Bind(held => IO.lift(() => held.FoldM(unit, (_, address) => address.Current(doc).Map(grip => fun(grip.UndoMove)())).As())).OnMainThread;

    public static IO<Unit> Delete(RhinoDoc doc, Seq<GripReference> grips)
        => Capture(doc, grips).Bind(found => found.IsEmpty ? unitIO : Commits.Commit(doc, nameof(Delete),
            toSeq(found.GroupBy(static grip => grip.OwnerSerial)).IterM(ownerGrips => IO.lift(() =>
                from owner in Conversions.Required(doc.Objects.Find(ownerGrips.Key), subject: ownerGrips.Key)
                from current in Calls.Each(toSeq(ownerGrips), (address, index) => address.Current(doc, index).Map(static grip => grip.Index))
                from deleted in Remove(doc, owner, current.Distinct().Strict())
                select deleted).OnMainThread), new Redraw.Silent()).Map(static _ => unit)).OnMainThread;

    private static Fin<Unit> Remove(RhinoDoc doc, RhinoObject owner, Seq<int> indices)
        => Native.Available
            ? Native.Pinned(indices, held => Native.Value<byte>(owner.Id, _ => DocumentNative.rhino_grips_delete(Address(doc, owner.Id), held, (nuint)indices.Count))).Map(static _ => unit)
            : Fault.Unless(doc.Objects.DeleteGrips(owner, indices) == indices.Count, RhinoReason.Declined, owner.Id);

    public static IO<Unit> SetWeight(RhinoDoc doc, GripReference grip, double weight)
        => (from valid in IO.lift(() => Fault.Unless(weight is >= 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, weight))
            from found in grip.Find(doc)
            from written in IO.lift(() => SetWeight(doc, found, weight))
            select written).OnMainThread;

    private static Fin<Unit> SetWeight(RhinoDoc doc, GripObject grip, double weight)
        => grip.Weight switch {
            RhinoMath.UnsetValue => Fault.Of(RhinoReason.Unsupported, grip.OwnerId),
            var prior when prior == weight => unit,
            _ => Installed(grip, default).Bind(address => {
                grip.Weight = weight;
                return address.Current(doc).Bind(live => Fault.Unless(live.Weight == weight, RhinoReason.Declined, address));
            }),
        };

    public static IO<Option<(Vector3d X, Vector3d Y, Vector3d Z)>> Directions(RhinoDoc doc, GripReference grip)
        => grip.Find(doc).Map(static found => Conversions.Present(
            found.GetGripDirections(out Vector3d x, out Vector3d y, out Vector3d z), (X: x, Y: y, Z: z))).OnMainThread;

    public static IO<Option<GripParameters>> Parameters(RhinoDoc doc, GripReference grip)
        => grip.Find(doc).Map(static found => found.GetCurveParameters(out double parameter) ? Some<GripParameters>(parameter)
            : found.GetSurfaceParameters(out double u, out double v) ? Some<GripParameters>((u, v))
            : found.GetCageParameters(out double r, out double s, out double t) ? Some<GripParameters>((r, s, t)) : None).OnMainThread;

    public static IO<Option<GripReference>> Neighbors(RhinoDoc doc, GripReference grip, (int Dr, int Ds, int Dt) step, bool wrap = false)
        => grip.Find(doc).Map(found => Optional(found.NeighborGrip(step.Dr, step.Ds, step.Dt, wrap)).Bind(GripReference.Of)).OnMainThread;

    public static IO<Seq<GripReference.Installed>> Neighbors(RhinoDoc doc, GripReference grip, bool wrap = false)
        => grip.Find(doc).Bind(found => IO.lift(() => Native.Rows<uint, uint>(
                grip, static serial => serial, rows => DocumentNative.rhino_grip_neighbors_read(doc.RuntimeSerialNumber, found.RuntimeSerialNumber, wrap, *rows))
            .Bind(serials => Calls.Each(serials, (serial, index) => GripAt(doc, serial, index))))).OnMainThread;

    public static IO<(Transform Value, bool Full)> Transformation(RhinoDoc doc, GripReference grip)
        => grip.Find(doc).Bind(found => IO.lift(() => ReadTransformation(doc, found))).OnMainThread;

    private static Fin<(Transform Value, bool Full)> ReadTransformation(RhinoDoc doc, GripObject grip)
        => Native.Value<rhino_grip_transform>(grip.RuntimeSerialNumber,
            row => DocumentNative.rhino_grip_transform_read(doc.RuntimeSerialNumber, grip.RuntimeSerialNumber, row))
            .Map(static row => (row.value, row.full));

    public static IO<Unit> WatchTransformation(RhinoDoc doc, GripReference grip, bool enabled = true)
        => grip.Find(doc).Bind(found => IO.lift(() => Native.Value<byte>(grip,
                _ => DocumentNative.rhino_grip_transform_watch(doc.RuntimeSerialNumber, found.RuntimeSerialNumber, enabled)).Map(static _ => unit))).OnMainThread;

    public static IO<Seq<(int I, int J, int K)>> CageCVIndices(RhinoDoc doc, GripReference grip)
        => grip.Find(doc).Bind(found => IO.lift(() => CageIndices(doc, found))).OnMainThread;

    private static Fin<Seq<(int I, int J, int K)>> CageIndices(RhinoDoc doc, GripObject grip)
        => Native.Rows<rhino_cage_cv_index, (int I, int J, int K)>(grip.OwnerId, static index => (index.i, index.j, index.k),
            rows => DocumentNative.rhino_grip_cage_cv_indices_read(Address(doc, grip.OwnerId), grip.Index, *rows));

    public static IO<Option<uint>> MeshVertexIndex(RhinoDoc doc, GripReference grip)
        => grip.Find(doc).Bind(found => IO.lift(() => MeshIndex(doc, found))).OnMainThread;

    private static Fin<Option<uint>> MeshIndex(RhinoDoc doc, GripObject grip)
        => Native.Value<uint>(grip.OwnerId, vertex => DocumentNative.rhino_grip_mesh_vertex_read(Address(doc, grip.OwnerId), grip.Index, vertex)).Found;

    public static IO<Seq<GripControlPoint>> ControlPoints(RhinoDoc doc, GripReference grip)
        => grip.Find(doc).Bind(found => IO.lift(() => Controls(doc, found))).OnMainThread;

    private static Fin<Seq<GripControlPoint>> Controls(RhinoDoc doc, GripObject grip)
        => grip.SubDComponentId switch {
            > 0u and var component => Seq<GripControlPoint>(new GripControlPoint.SubD(component)),
            _ when grip.Owner is { ObjectType: ObjectType.Mesh } => MeshIndex(doc, grip).Map(static vertex => vertex.Map<GripControlPoint>(static index => new GripControlPoint.Mesh(index)).ToSeq()),
            _ => SplineControls(grip) switch {
                { IsEmpty: true } when grip.Owner is { ObjectType: ObjectType.Cage or ObjectType.MorphControl } =>
                    CageIndices(doc, grip).Map(static rows => rows.Map<GripControlPoint>(static index => new GripControlPoint.Cage(index.I, index.J, index.K)).Strict()),
                var points => points,
            },
        };

    private static Seq<GripControlPoint> SplineControls(GripObject grip)
        => grip.GetCurveCVIndices(out int[] curve) > 0 ? toSeq(curve).Map<GripControlPoint>(static index => new GripControlPoint.Curve(index)).Strict()
            : grip.GetSurfaceCVIndices(out Tuple<int, int>[] surface) > 0
                ? toSeq(surface).Map<GripControlPoint>(static index => new GripControlPoint.Surface(index.Item1, index.Item2)).Strict() : [];

    public static IO<Option<GripReference.Installed>> OfControlPoint(RhinoDoc doc, Guid owner, GripControlPoint point)
        => IO.lift(() => point switch {
            GripControlPoint.Curve(var at) => FindControl(doc, owner, point, rhino_grip_cv.curve, new() { i = at }),
            GripControlPoint.Surface(var u, var v) => FindControl(doc, owner, point, rhino_grip_cv.surface, new() { i = u, j = v }),
            GripControlPoint.Cage(var r, var s, var t) => FindNativeControl(doc, owner, rhino_grip_cv.cage, new() { i = r, j = s, k = t }),
            GripControlPoint.Mesh { Vertex: <= int.MaxValue and var vertex } => FindNativeControl(doc, owner, rhino_grip_cv.mesh, new() { i = (int)vertex }),
            GripControlPoint.Mesh => Fault.Of(RhinoReason.OutOfRange, point),
            GripControlPoint.SubD(var component) => FindManagedControl(doc, owner, grip => component > 0 && grip.SubDComponentId == component),
        }).OnMainThread;

    private static Fin<Option<GripReference.Installed>> FindControl(RhinoDoc doc, Guid owner, GripControlPoint point, rhino_grip_cv kind, rhino_cage_cv_index index)
        => Native.Available ? FindNativeControl(doc, owner, kind, index) : Fault.Unless(index.i >= 0 && index.j >= 0, RhinoReason.OutOfRange, point)
            .Bind(_ => FindManagedControl(doc, owner, grip => SplineControls(grip).Exists(control => control == point)));

    private static Fin<Option<GripReference.Installed>> FindNativeControl(RhinoDoc doc, Guid owner, rhino_grip_cv kind, rhino_cage_cv_index index)
        => Native.Value<uint>((owner, kind, index), serial => DocumentNative.rhino_grip_cv_find(Address(doc, owner), kind, index, serial)).Found
            .Bind(found => found.Traverse(serial => GripAt(doc, serial)).As());

    private static Fin<Option<GripReference.Installed>> FindManagedControl(RhinoDoc doc, Guid owner, Func<GripObject, bool> matches)
        => Conversions.Required(doc.Objects.FindId(owner), subject: owner)
            .Bind(held => Conversions.Rows(held.GetGrips()).Filter(matches).Take(2).ToArray() switch {
                [] => Option<GripReference.Installed>.None,
                [GripObject grip] => Installed(grip, default).Map(static found => Some(found)),
                _ => Fault.Of(RhinoReason.Mismatched, owner),
            });

    private static Fin<GripReference.Installed> GripAt(RhinoDoc doc, uint serial, Option<int> index = default)
        => RhinoObject.FromRuntimeSerialNumber(serial) is GripObject { IsDeleted: false } found ? Installed(found, index)
                .Bind(address => Fault.Unless(address.DocumentSerial == doc.RuntimeSerialNumber, RhinoReason.Mismatched, address, index).Map(_ => address))
            : Fault.Of(RhinoReason.Missing, serial, index);

    private static Fin<GripReference.Installed> Installed(GripObject grip, Option<int> index)
        => GripReference.InstalledOf(grip).ToFin(Fault.Of(RhinoReason.Missing, grip.OwnerId, index));

    private static Fin<Seq<GripObject>> Resolved(RhinoDoc doc, Seq<GripReference> grips)
        => from owners in Calls.Each(grips.Map(static grip => grip.OwnerId).Distinct(), (id, index) => Conversions.Required(doc.Objects.FindId(id), index, id))
           from rows in GripReference.Resolve(grips, owners)
           select rows.Map(static row => row.Grip).Strict();

    public static IO<Option<int>> OfCage(RhinoDoc doc, Guid owner, (int I, int J, int K) at)
        => IO.lift(() => Native.Value<int>((owner, at), grip => DocumentNative.rhino_cage_grip_read(
            Address(doc, owner), at.I, at.J, at.K, grip)).Found).OnMainThread;

    private static rhino_object Address(RhinoDoc doc, Guid owner) => new() { document = doc.RuntimeSerialNumber, id = owner };
}
