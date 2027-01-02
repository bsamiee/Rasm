using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.Units;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Documents.Objects;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record SolidCutter<T>(Guid Id, T State);

internal sealed record SolidCuts<T>(Guid Solid, Seq<SolidCutter<T>> Cutters, Seq<Point3d> Corners);

internal sealed record CutSolid<T>(SolidCuts<T> Cuts, GeometryBase Whole) where T : notnull {
    internal Transform Motion { get; private init; } = Transform.Identity;

    internal static DictionaryCodec<CutSolid<T>> Stored(string name, int version) {
        DictionaryCodec<SolidCuts<T>> cuts = DictionaryCodec.Json<SolidCuts<T>>(name, version);
        return new(name, version,
            held => cuts.Encode(held.Cuts).Bind(stored => Fault.Unless(stored.Set(nameof(Whole), held.Whole.Duplicate()), RhinoReason.Unwritable, held.Cuts.Solid).Map(_ => stored)),
            stored => from read in cuts.Decode(stored)
                      from whole in stored.Required<GeometryBase>(nameof(Whole))
                      select new CutSolid<T>(read, whole)) {
            Transformed = Some<Func<CutSolid<T>, Transform, Fin<CutSolid<T>>>>(static (held, motion) =>
                CutSolid.Under(held.Whole, motion).Map(whole => held with { Whole = whole, Motion = motion })),
        };
    }
}

public closed record CutNotice {
    public sealed record SolidGone : CutNotice;
    public sealed record SolidReshaped : CutNotice;
    public sealed record CutterClear : CutNotice;
    public sealed record CutterStayed(Error Reason) : CutNotice;
    public sealed record CutRefused(Error Reason) : CutNotice;
}

public sealed class CutSolids<T>(CustomObjectDefinition<T> cutters, string name, int version) where T : notnull {
    private readonly DictionaryCodec<CutSolid<T>> _codec = CutSolid<T>.Stored(name, version);
    private readonly ConditionalWeakTable<RhinoDoc, Atom<HashMap<Guid, (uint Serial, Lazy<Fin<Option<CutSolid<T>>>> Held)>>> _read = [];

    public required Lens<T, Seq<Guid>> Solids { get; init; }
    public required Func<GeometryBase, Seq<T>, Tolerances, IO<Brep>> Cut { get; init; }
    public required Func<RhinoObject, T, bool> Meets { get; init; }
    public required Func<T, T, double, bool> Coincides { get; init; }
    public required string Title { get; init; }
    public Func<CutNotice, IO<Unit>> Told { get; init; } = static _ => unitIO;
    public Option<Func<RhinoDoc, Option<(GeometryBase Whole, Seq<(Guid Id, T State)> Cutters)>, Fin<Step<ObjectAttributes>>>> Stated { get; init; }

    private static Option<RhinoObject> Live(RhinoDoc doc, Guid id) => Optional(doc.Objects.FindId(id)).Filter(static found => !found.IsDeleted);

    private Fin<Option<CutSolid<T>>> Read(RhinoObject solid) {
        return solid.Geometry is Brep { HasUserData: true } or Extrusion { HasUserData: true }
            ? Optional(solid.Document).Match(Some: Remembered, None: () => _codec.Read(solid.Geometry)) : Option<CutSolid<T>>.None;

        Fin<Option<CutSolid<T>>> Remembered(RhinoDoc doc) {
            Atom<HashMap<Guid, (uint Serial, Lazy<Fin<Option<CutSolid<T>>>> Held)>> rows = _read.GetValue(doc, static _ => Atom(HashMap<Guid, (uint Serial, Lazy<Fin<Option<CutSolid<T>>>> Held)>()));
            Guid id = solid.Id;
            uint serial = solid.RuntimeSerialNumber;
            return rows.Swap(known => known.Find(id).Exists(row => row.Serial == serial)
                ? known : known.AddOrUpdate(id, (serial, new Lazy<Fin<Option<CutSolid<T>>>>(() => _codec.Read(solid.Geometry)))))[id].Held.Value;
        }
    }

    private Option<CutSolid<T>> Held(RhinoObject solid) => Read(solid).ToOption().Flatten();
    private bool IsCut(RhinoObject solid) => Read(solid).Match(Succ: static held => held.IsSome, Fail: static _ => true);

    private IO<Seq<(RhinoObject Owner, T State)>> Linked(RhinoDoc doc, Guid solid)
        => cutters.States(doc).Read.Map(rows => rows.Filter(row => Solids.Get(row.State).Exists(solid.Equals)).Strict());

    private IO<Unit> Link(RhinoDoc doc, RhinoObject owner, Func<Seq<Guid>, Seq<Guid>> change)
        => cutters.Edit(doc, owner, state => Solids.Set(change(Solids.Get(state)).Distinct().Strict(), state));

    private Fin<T> Carried(CutSolid<T> solid, SolidCutter<T> cutter) => cutters.Transformed(cutter.State, solid.Motion);

    private bool Holds(CutSolid<T> solid, SolidCutter<T> cutter)
        => solid.Motion == Transform.Identity && solid.Cuts.Cutters.Exists(known => known.Id == cutter.Id && Coincides(known.State, cutter.State, 0d));

    // --- [READS]

    public Option<GeometryBase> Whole(RhinoObject solid) => Held(solid).Map(static held => held.Whole);

    public Seq<RhinoObject> CutBy(RhinoDoc doc, Guid cutter, T state)
        => Solids.Get(state).Choose(id => Live(doc, id)).Filter(solid => Held(solid).Exists(held =>
            held.Cuts.Solid == solid.Id && held.Cuts.Cutters.Exists(known => known.Id == cutter))).Strict();

    public IO<Func<T, IO<Brep>>> Trial(RhinoDoc doc, RhinoObject solid)
        => from tolerances in Tolerances.Read(doc, Space.Model)
           from whole in Scopes.Acquired(Calls.Copied(Whole(solid).IfNone(() => solid.Geometry)))
           let standing = Held(solid).Map(static held => held.Cuts.Cutters.Map(static known => known.State).Strict()).IfNone([])
           select fun((T state) => Cut(whole, standing.Add(state), tolerances));

    // --- [EDITS]

    private IO<TResult> Commit<TResult>(RhinoDoc doc, IO<TResult> edit)
        => Commits.Commit(doc, Title, edit, new Redraw.Silent());

    public IO<int> Open(RhinoDoc doc, Guid solid, Seq<Guid> objects)
        => Commit(doc,
            from found in Found(doc, solid)
            from owners in objects.Distinct().MapM(id => Found(doc, id).Bind(member => IO.lift(() => cutters.OwnerOf(member).ToFin(Fault.Of(RhinoReason.Unsupported, id)))))
            from fresh in IO.lift(() => toSeq(owners.DistinctBy(static owner => owner.Id)).Traverse(owner => cutters.State(owner).Map(state =>
                Conversions.Present(!CutBy(doc, owner.Id, state).Exists(held => held.Id == solid) && Meets(found, state), owner))).As().Map(static rows => rows.Somes().Strict()))
            from linked in fresh.IterM(owner => Link(doc, owner, held => held.Add(solid)))
            from cut in unless(fresh.IsEmpty, Update(doc, [solid])).As()
            select fresh.Count);

    public IO<Unit> Close(RhinoDoc doc, Guid target)
        => Commit(doc, Found(doc, target).Bind(found => cutters.OwnerOf(found).Match(
               Some: owner =>
                   from state in IO.lift(() => cutters.State(owner))
                   from cut in IO.lift(() => Fault.Unless(!CutBy(doc, owner.Id, state).IsEmpty, RhinoReason.Missing, owner.Id))
                   from freed in Link(doc, owner, static _ => [])
                   from whole in Update(doc, Solids.Get(state))
                   select unit,
               None: () => from held in IO.lift(() => Held(found).ToFin(Fault.Of(RhinoReason.Missing, target)))
                           from rows in Linked(doc, target)
                           from freed in rows.IterM(row => Link(doc, row.Owner, ids => ids.Filter(id => id != target)))
                           from whole in Written(doc, found, _ => held.Whole, None)
                           select whole)));

    public IO<Unit> Update(RhinoDoc doc, Seq<Guid> solids, bool again = false)
        => Commit(doc,
            from resolved in IO.lift(() => solids.Distinct().Map(id => (Id: id, Solid: Live(doc, id))).Strict())
            let present = resolved.Choose(static row => row.Solid).Strict()
            from read in IO.lift(() => present.Traverse(Read).As())
            from claimed in present.IterM(solid => Claimed(doc, solid))
            from lost in resolved.Filter(static row => row.Solid.IsNone).MapM(row => Lost(doc, row.Id))
            from left in Followed(doc, present)
            from cut in present.MapM(solid => Recut(doc, solid, again))
            from told in (lost.Flatten() + left + cut.Flatten()).Distinct().IterM(Told)
            select told);

    private IO<Unit> Claimed(RhinoDoc doc, RhinoObject solid)
        => Held(solid).Filter(held => held.Cuts.Solid != solid.Id).Match(
            Some: held => Linked(doc, held.Cuts.Solid).Bind(rows => rows
                .Filter(row => !held.Cuts.Cutters.Exists(known => known.Id == row.Owner.Id) && Meets(solid, row.State))
                .IterM(row => Link(doc, row.Owner, ids => ids.Filter(id => id != held.Cuts.Solid).Add(solid.Id)))),
            None: static () => unitIO);

    private static IO<RhinoObject> Found(RhinoDoc doc, Guid id) => IO.lift(() => Live(doc, id).ToFin(Fault.Of(RhinoReason.Missing, id)));

    private IO<Seq<CutNotice>> Lost(RhinoDoc doc, Guid solid)
        => from rows in Linked(doc, solid)
           from loosed in rows.IterM(row => Link(doc, row.Owner, ids => ids.Filter(id => id != solid)))
           select Conversions.Present<CutNotice>(!rows.IsEmpty, new CutNotice.SolidGone()).ToSeq();

    private IO<Seq<CutNotice>> Followed(RhinoDoc doc, Seq<RhinoObject> solids) {
        return toSeq(solids.Bind(solid => Held(solid).Filter(held => held.Cuts.Solid == solid.Id && held.Motion != Transform.Identity).ToSeq()
                .Bind(static held => held.Cuts.Cutters.Map(cutter => (Cutter: cutter, Solid: held)))).DistinctBy(static row => row.Cutter.Id))
            .MapM(row => (from owner in Live(doc, row.Cutter.Id)
                          from state in cutters.State(owner).ToOption()
                          where Coincides(state, row.Cutter.State, doc.ModelAbsoluteTolerance)
                          select Carried(row.Solid, row.Cutter).Match(
                              Succ: next => when(CutBy(doc, owner.Id, state).ForAll(solid => Carries(solid, owner.Id, next)), ObjectEdits.Transform(
                                  doc, new ObjectTarget.Ids(cutters.ObjectIds(owner)), row.Solid.Motion, modes: ObjectModes.Ignored).Map(unit)).As()
                                  .Map(static _ => Seq<CutNotice>()),
                              Fail: static error => IO.pure(Seq<CutNotice>(new CutNotice.CutterStayed(error)))))
                .IfNone(() => IO.pure(Seq<CutNotice>())))
            .Map(static notes => notes.Flatten());

        bool Carries(RhinoObject solid, Guid cutter, T next)
            => Held(solid).Exists(held => held.Cuts.Cutters.Find(known => known.Id == cutter)
                .Exists(known => Carried(held, known).Exists(moved => Coincides(moved, next, doc.ModelAbsoluteTolerance))));
    }

    private IO<Seq<CutNotice>> Recut(RhinoDoc doc, RhinoObject solid, bool again) {
        Option<CutSolid<T>> stored = Held(solid);
        Option<CutSolid<T>> own = stored.Filter(held => held.Cuts.Solid == solid.Id);
        bool shaped = stored.ForAll(held => solid.Geometry.KeepsCorners(held.Cuts.Corners, held.Motion, doc.ModelAbsoluteTolerance));
        return from linked in Linked(doc, solid.Id)
               let links = linked.Partition(row => shaped && (own.Exists(prior => prior.Cuts.Cutters.Exists(known => known.Id == row.Owner.Id)) || Meets(solid, row.State)))
               let held = links.First.Map(row => new SolidCutter<T>(row.Owner.Id, Solids.Set([], row.State))).Strict()
               let cutting = (held + own.Filter(_ => shaped).ToSeq().Bind(prior => prior.Cuts.Cutters.Filter(known => Broken(known.Id))
                   .Map(known => known with { State = Carried(prior, known).IfFail(known.State) }))).Strict()
               let notes = Conversions.Present<CutNotice>(!shaped || (stored.IsNone && !links.Second.IsEmpty), new CutNotice.SolidReshaped()).ToSeq()
                   + Conversions.Present<CutNotice>(held.Exists(cutter => !own.Exists(prior => Holds(prior, cutter)) && !Meets(solid, cutter.State)), new CutNotice.CutterClear()).ToSeq()
               from loosed in links.Second.IterM(row => Link(doc, row.Owner, ids => ids.Filter(id => id != solid.Id)))
               from written in (cutting.IsEmpty, stored.IsSome) switch {
                   (true, true) => Written(doc, solid, live => own.Filter(_ => shaped).Map(static prior => prior.Whole).IfNone(live), None),
                   (true, false) => unitIO,
                   _ => unless(!again && own.Exists(prior => prior.Cuts.Cutters.Count == cutting.Count && cutting.ForAll(cutter => Holds(prior, cutter))),
                       Renewed(doc, solid, stored, cutting, again)).As(),
               }
               select notes;

        bool Broken(Guid cutter) => Live(doc, cutter).Exists(owner => cutters.HasState(owner) && cutters.State(owner).IsFail);
    }

    private IO<Unit> Renewed(RhinoDoc doc, RhinoObject solid, Option<CutSolid<T>> stored, Seq<SolidCutter<T>> cutting, bool again)
        => (from tolerances in Tolerances.Read(doc, Space.Model)
            from bare in Scopes.Acquired(Calls.Copied(stored.Map(static held => held.Whole).IfNone(() => solid.Geometry), static copy => copy.UserData.Purge()))
            let known = stored.ToSeq().Bind(static held => held.Cuts.Cutters).Strict()
            let gone = known.Filter(cutter => !stored.Bind(held => Carried(held, cutter).ToOption()).Exists(next => cutting.Exists(one => Coincides(one.State, next, tolerances.Absolute))))
                .Map(static cutter => cutter.State).Strict()
            let kept = stored.Exists(held => held.Cuts.Solid != solid.Id) ? gone : []
            from whole in kept.IsEmpty ? IO.pure(bare) : Before(bare, stored.Map(static held => held.Motion).IfNone(Transform.Identity), kept, tolerances)
            let open = !again && gone.Count == kept.Count && known.Count == kept.Count + cutting.Count
            from made in Scopes.Acquired(open ? Calls.Copied(solid.Geometry)
                : Cut(whole, cutting.Map(static cutter => cutter.State).Strict(), tolerances).Map(static GeometryBase (cut) => cut))
            from written in Written(doc, solid, _ => made, Some(new CutSolid<T>(new SolidCuts<T>(solid.Id, cutting, made.Corners), whole)))
            select unit).Bracket();

    private IO<GeometryBase> Before(GeometryBase solid, Transform motion, Seq<T> states, Tolerances tolerances)
        => from back in IO.lift(() => Conversions.Present(motion.TryGetInverse(out Transform inverse), inverse).ToFin(Fault.Of(RhinoReason.Declined, motion)))
           from stood in Scopes.Acquired(IO.lift(() => CutSolid.Under(solid, back)))
           from opened in Scopes.Acquired(Cut(stood, states, tolerances))
           from carried in IO.lift(() => Fault.Unless(opened.Transform(motion), RhinoReason.Declined, motion))
           select (GeometryBase)opened;

    private IO<Unit> Written(RhinoDoc doc, RhinoObject solid, Func<GeometryBase, GeometryBase> shape, Option<CutSolid<T>> cut)
        => (from editable in IO.lift(() => Fault.Unless(!solid.IsReference && !solid.IsLocked, RhinoReason.Unwritable, solid.Id))
            from stated in IO.lift(() => Stated.Traverse(read => read(doc, cut.Map(static held =>
                (held.Whole, held.Cuts.Cutters.Map(static cutter => (cutter.Id, cutter.State)).Strict())))).As())
            from made in Scopes.Acquired(Calls.Copied(shape(solid.Geometry), static copy => copy.UserData.Purge()))
            from carried in AttachedData.Copy(solid.Geometry, made)
            from stored in _codec.Edit<GeometryBase>(_ => cut).Run(made)
            from placed in ObjectEdits.Replace(doc, solid.Id, made, ObjectModes.Ignored)
            from dressed in stated.Match(Some: step => ObjectEdits.Attributes(doc, new ObjectTarget.Ids([solid.Id]), _ => [step], ObjectModes.Ignored).Map(unit), None: static () => unitIO)
            select unit).Bracket();

    // --- [FOLLOWING]

    public IO<Unit> Follow(RhinoDoc doc) {
        HostEvent<(Seq<Guid> Solids, bool Reverted)> touched = DocumentEvents.ObjectChanges(doc)
                .Choose(change => Optional(change.TheObject).Filter(static found => !found.IsInstanceDefinitionGeometry)
                    .Map(found => (Solids: Reached(found), Reverted: doc.UndoActive || doc.RedoActive)))
            + DocumentEvents.AttributesChanged.In(doc).Choose(change => Optional(change.RhinoObject).Filter(static found => !found.IsInstanceDefinitionGeometry)
                .Map(found => (Solids: Reached(found), Reverted: doc.UndoActive || doc.RedoActive || doc.GetRedoRecords().Length > 0)).Filter(static row => !row.Solids.IsEmpty));
        return from standing in ObjectTarget.All.InSpace(ActiveSpace.None, ObjectType.Brep | ObjectType.Extrusion).In(doc)
               from stale in atomIO(toHashSet(standing.Filter(IsCut).Map(static solid => solid.Id)))
               from reverted in touched.Subscribe(row => ignore(Conversions.Present(row.Reverted, row.Solids).Iter(solids => stale.Swap(held => held.TryAddRange(solids)))))
               from followed in Commits.Follow(doc, Title,
                   touched.Choose(row => Conversions.Present(!row.Reverted && !(row.Solids.IsEmpty && stale.Value.IsEmpty), row.Solids)),
                   rows => stale.ValueIO.Bind(held => stale.SwapIO(static _ => []).Map(unit) >> Settled(doc, (rows.Flatten() + toSeq(held)).Distinct().Strict())))
               select unit;

        Seq<Guid> Reached(RhinoObject found)
            => !found.Geometry.HasUserData ? []
                : cutters.Codec.Read(found.Geometry).ToOption().Flatten().Map(state => Solids.Get(state)).IfNone([]) + Conversions.Present(IsCut(found), found.Id).ToSeq();
    }

    private IO<Unit> Settled(RhinoDoc doc, Seq<Guid> solids)
        => Update(doc, solids) | @catch(RhinoResults.Refused, error => solids is [_]
            ? Told(new CutNotice.CutRefused(error)) : solids.IterM(solid => Settled(doc, [solid])));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

file static class CutSolid {
    internal static Fin<GeometryBase> Under(GeometryBase shape, Transform motion) {
        return (Moving(shape.Duplicate()) || Moving((shape as Extrusion)?.ToBrep(splitKinkyFaces: true))).ToFin(Fault.Of(RhinoReason.Declined, motion));

        Option<GeometryBase> Moving(GeometryBase? copy) => Optional(copy).Bind(held => held.Transform(motion) ? Some(held) : Calls.Disposed(Seq(held)).Return(Option<GeometryBase>.None));
    }
}
