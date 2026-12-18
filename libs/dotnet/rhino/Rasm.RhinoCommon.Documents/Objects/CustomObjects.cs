using System.Collections.Generic;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rhino;
using Rhino.Collections;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.DocObjects.Custom;
using Rhino.Input.Custom;

namespace Rasm.RhinoCommon.Documents.Objects;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record CustomObjectDefinition<T>(
    DictionaryCodec<T> Codec, Func<Conditions, T, IO<GeometryBase>> Build, Func<T, Transform, Fin<T>> Transformed) where T : notnull {

    // --- [DEFINITION]

    public required Func<GeometryBase, Fin<RhinoObject>> Shell { get; init; }

    public Option<Func<Conditions, T, Fin<T>>> Accept { get; init; }

    public Option<Func<Conditions, T, IO<Seq<GeometryBase>>>> Parts { get; init; }

    public Option<Func<T, SpaceMorph, Fin<T>>> Morphed { get; init; }

    public required (string Singular, string Plural) Description { get; init; }

    public Option<Func<T, DrawEventArgs, IO<Unit>>> Drawn { get; init; }

    public Option<Func<T, PickContext, IO<Seq<ObjRef>>>> Picked { get; init; }

    // --- [STATE]

    private const string GeometryStamp = nameof(GeometryStamp);
    private const string PartCount = nameof(PartCount);
    private const string PartIndex = nameof(PartIndex);
    private const string Movement = nameof(Movement);
    private const string TransformRefusal = nameof(TransformRefusal);

    public bool HasState(RhinoObject owner) => Stored(owner.Geometry).Exists(static stored => Count(stored) > 0);

    public bool IsDetached(RhinoObject owner) => Stored(owner.Geometry).Exists(static stored => stored.ContainsKey(TransformRefusal));

    public Fin<T> State(RhinoObject owner) {
        GeometryBase geometry = owner.Geometry;
        return from stored in Stored(geometry).Filter(static stored => Count(stored) > 0).ToFin(Fault.Of(RhinoReason.Missing, Codec.Name))
               from editable in Fault.Unless(!stored.TryGetString(TransformRefusal, out string reason), RhinoReason.Unsupported, (owner.Id, reason))
               from current in Fault.Unless(Current(geometry, stored) && Intact(owner, stored), RhinoReason.Mismatched, owner.Id)
               from state in Decoded(stored)
               select state;
    }

    public Seq<Guid> ObjectIds(RhinoObject owner)
        => Stored(owner.Geometry).Exists(static stored => Count(stored) > 1) && owner.Document is { } doc
            ? owner.Id.Cons(Companions(Members(doc, owner.Id), owner.Id).Map(static part => part.Member.Id)).Strict() : Seq(owner.Id);

    public Option<RhinoObject> OwnerOf(RhinoObject member)
        => Stored(member.Geometry).Bind(stored => Count(stored) > 0 ? Some(member)
            : member.Document is { } doc ? toSeq(member.GetGroupList() ?? []).Choose(index => {
                string prefix = $"{Codec.Name} ";
                string? name = doc.Groups.FindIndex(index)?.Name;
                return name?.StartsWith(prefix, StringComparison.Ordinal) is true && Guid.TryParseExact(name.AsSpan(prefix.Length), "N", out Guid id)
                    ? Optional(doc.Objects.FindId(id)).Filter(HasState) : None;
            }).Head : None);

    public StateSource<T> Selected(RhinoDoc doc, Option<Guid> first = default) => Sourced(doc, first, static (_, state) => state, static held => held);

    public StateSource<(Guid Owner, T State)> Owned(RhinoDoc doc, Option<Guid> first = default)
        => Sourced(doc, first, static (owner, state) => (Owner: owner, State: state), static held => held.State);

    private StateSource<TRow> Sourced<TRow>(RhinoDoc doc, Option<Guid> first, Func<Guid, T, TRow> shown, Func<TRow, T> kept) where TRow : notnull {
        IO<Seq<(RhinoObject Owner, T State)>> selected = new ObjectTarget.Selected(GripTargets.Owners).In(doc)
            .Map(found => toSeq(found.Choose(OwnerOf).DistinctBy(static owner => owner.Id))
                .Choose(owner => State(owner).ToOption().Map(state => (Owner: owner, State: state))).Strict())
            .Map(owners => first.Match(
                Some: id => {
                    (Seq<(RhinoObject Owner, T State)> touched, Seq<(RhinoObject Owner, T State)> others) = owners.Partition(row => row.Owner.Id == id);
                    return touched + others;
                },
                None: () => owners)).OnMainThread;
        return new(
            selected.Map(owners => owners.Map(row => shown(row.Owner.Id, row.State)).Strict()),
            (DocumentEvents.SelectionChanged.In(doc).Signal() + DocumentEvents.ObjectReplaced.In(doc).Signal()).PerTurn().Signal().Feed,
            commit => Commits.Commit(doc, commit.Name,
                    EditTransaction.Run(edit => selected.Bind(owners => owners.MapM(row => Changed(doc, row.Owner, row.State,
                        state => commit.Change(shown(row.Owner.Id, state)).Map(kept), edit)))),
                    new Redraw.AllViews(Deferred: true))
                .Map(unit));
    }

    private Option<ArchivableDictionary> Stored(GeometryBase geometry)
        => Conversions.Present(geometry.AttachedDictionary.TryGetDictionary(Codec.Name, out ArchivableDictionary held), held);

    private static int Count(ArchivableDictionary stored) => stored.TryGetInteger(PartCount, out int value) ? value : 1;

    private static int Index(ArchivableDictionary stored) => stored.TryGetInteger(PartIndex, out int value) ? value : 0;

    private static Transform Track(ArchivableDictionary stored)
        => stored.TryGetValue(Movement, out object value) && value is Transform motion ? motion : Transform.Identity;

    private static int Stamp(GeometryBase geometry) => unchecked((int)geometry.DataCRC(0));

    private static bool Current(GeometryBase geometry, ArchivableDictionary stored)
        => !stored.ContainsKey(TransformRefusal) && (!stored.TryGetInteger(GeometryStamp, out int stamp) || stamp == Stamp(geometry));

    private string GroupName(Guid owner) => $"{Codec.Name} {owner:N}";

    private Seq<RhinoObject> Members(RhinoDoc doc, Guid owner)
        => doc.Groups.FindName(GroupName(owner)) is { } group ? toSeq(doc.Groups.GroupMembers(group.Index)).Strict() : [];

    private bool Intact(RhinoObject owner, ArchivableDictionary stored) {
        return (Count(stored), owner.Document) switch {
            (1, _) => true,
            ( > 1 and var count, { } doc) => Complete(Members(doc, owner.Id), count),
            _ => false,
        };

        bool Complete(Seq<RhinoObject> members, int count) {
            Seq<(RhinoObject Member, ArchivableDictionary Stored, int Index)> companions = Companions(members, owner.Id);
            Transform movement = Track(stored);
            return members.Count == count && members.Exists(member => member.Id == owner.Id) && companions.Count + 1 == count
                && companions.AsEnumerable().Index().All(pair => pair.Item.Index == pair.Index + 1
                    && Track(pair.Item.Stored) == movement && Current(pair.Item.Member.Geometry, pair.Item.Stored));
        }
    }

    private Seq<(RhinoObject Member, ArchivableDictionary Stored, int Index)> Companions(Seq<RhinoObject> members, Guid owner)
        => toSeq(members.Filter(member => member.Id != owner)
            .Choose(member => Stored(member.Geometry).Filter(static stored => Count(stored) is 0).Map(stored => (Member: member, Stored: stored, Index: Index(stored))))
            .OrderBy(static row => row.Index)).Strict();

    private Fin<T> Decoded(ArchivableDictionary stored) => Codec.FromDictionary(stored).Bind(record => record.Present.ToFin(Codec.Refusal(stored)));

    private Fin<Unit> Write(GeometryBase geometry, ArchivableDictionary encoded, int parts, int index, Transform movement)
        => Fault.Unless(encoded.Set(GeometryStamp, Stamp(geometry)) && encoded.Set(PartCount, parts) && encoded.Set(PartIndex, index) && encoded.Set(Movement, movement)
            && geometry.UserDictionary.Set(Codec.Name, encoded), RhinoReason.Unwritable, Codec.Name);

    // --- [DOCUMENTS]

    public IO<Guid> Add(RhinoDoc doc, T state, Option<ObjectAttributes> attributes = default, Option<HistoryRecord> history = default)
        => EditTransaction.Run(edit => Add(doc, state, edit, attributes, history));

    public IO<Guid> Add(RhinoDoc doc, T state, EditTransaction edit, Option<ObjectAttributes> attributes = default, Option<HistoryRecord> history = default)
        => (from made in Scopes.Acquired(ConstructParts(doc, state))
            from owner in Place(doc, made[0], edit, attributes, history)
            from parts in Grouped(doc, owner, made.Tail, edit)
            select owner).Bracket().OnMainThread;

    private IO<Guid> Place(RhinoDoc doc, RhinoObject made, EditTransaction edit, Option<ObjectAttributes> attributes, Option<HistoryRecord> history = default)
        => edit.Apply(
            from styled in IO.lift(() => attributes.Iter(held => made.Attributes = held))
            from added in made switch {
                CustomCurveObject curve => IO.lift(() => doc.Objects.AddRhinoObject(curve, history.ValueUnsafe())),
                CustomMeshObject mesh => IO.lift(() => doc.Objects.AddRhinoObject(mesh, history.ValueUnsafe())),
                CustomBrepObject brep => IO.lift(() => doc.Objects.AddRhinoObject(brep, history.ValueUnsafe())),
                CustomPointObject point => IO.lift(() => doc.Objects.AddRhinoObject(point, history.ValueUnsafe())),
                _ => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, made.ObjectType)),
            }
            from id in IO.lift(() => Conversions.Present(made.Id).Filter(id => doc.Objects.FindId(id) is not null).ToFin(Fault.Of(RhinoReason.Declined, Codec.Name)))
            select id, id => Calls.Accepted(() => doc.Objects.Delete(id, quiet: true)));

    private IO<Unit> Grouped(RhinoDoc doc, Guid owner, Seq<RhinoObject> parts, EditTransaction edit)
        => parts.IsEmpty ? unitIO :
            from attributes in Scopes.Acquired(Calls.Of(() => doc.Objects.FindId(owner)?.Attributes.Duplicate()))
            from independent in IO.lift(() => {
                attributes.ObjectId = Guid.Empty;
                attributes.RemoveFromAllGroups();
            })
            from ids in parts.MapM(part => Place(doc, part, edit, Some(attributes)))
            let name = GroupName(owner)
            from existing in IO.lift(() => Optional(doc.Groups.FindName(name)))
            from joined in existing.Match(
                Some: held => Calls.Accepted(() => doc.Groups.AddToGroup(held.Index, ids)),
                None: () => edit.Apply(IO.lift(() => Conversions.Present(doc.Groups.Add(name, owner.Cons(ids)))
                    .ToFin(Fault.Of(RhinoReason.Declined, owner))), _ => IO.lift(() => doc.Groups.FindName(name)).Bind(made =>
                        made is null ? unitIO : Calls.Accepted(() => doc.Groups.Delete(made.Index)))).Map(unit))
            from members in IO.lift(() => Members(doc, owner).Select(static member => member.Id).ToFrozenSet())
            from intact in IO.lift(() => Fault.Unless(members.Contains(owner) && ids.ForAll(members.Contains), RhinoReason.Mismatched, owner))
            select intact;

    public IO<Unit> Edit(RhinoDoc doc, RhinoObject owner, Func<T, Fin<T>> change) => EditTransaction.Run(edit => Edit(doc, owner, change, edit));

    public IO<Unit> Edit(RhinoDoc doc, RhinoObject owner, Func<T, Fin<T>> change, EditTransaction edit)
        => IO.lift(() => State(owner)).Bind(held => Changed(doc, owner, held, change, edit)).OnMainThread;

    private IO<Unit> Changed(RhinoDoc doc, RhinoObject owner, T prior, Func<T, Fin<T>> change, EditTransaction edit)
        => IO.lift(() => change(prior)).Bind(next => unless(EqualityComparer<T>.Default.Equals(prior, next), (
            from made in Scopes.Acquired(ConstructParts(doc, next))
            let id = owner.Id
            from current in IO.lift(() => Fault.Unless(doc.Objects.FindId(id)?.RuntimeSerialNumber == owner.RuntimeSerialNumber,
                RhinoReason.Taken, id))
            from previous in IO.lift(() => owner.Cons(Companions(Members(doc, id), id).Map(static part => part.Member)))
            from retired in previous.Skip(made.Count).MapM(part => Retire(doc, part, edit))
            from replaced in previous.Zip(made).MapM(pair => Replaced(doc, pair.First, pair.Second, edit))
            from grouped in Grouped(doc, id, made.Skip(previous.Count), edit)
            select grouped).Bracket()).As());

    private IO<Unit> Replaced(RhinoDoc doc, RhinoObject owner, RhinoObject next, EditTransaction edit)
        => from original in edit.Hold(Calls.Copied(owner.Geometry))
           let id = owner.Id
           from replaced in edit.Apply(Replace(doc, id, next), _ =>
               Scopes.Acquired(IO.lift(() => Shell(original))).Bind(restored => Replace(doc, id, restored)).Bracket())
           select replaced;

    private static IO<Unit> Retire(RhinoDoc doc, RhinoObject member, EditTransaction edit)
        => from shape in edit.Hold(Calls.Copied(member.Geometry))
           from attributes in edit.Hold(Calls.Of(member.Attributes.Duplicate))
           let serial = member.RuntimeSerialNumber
           let id = member.Id
           from removed in edit.Apply(Calls.Accepted(() => doc.Objects.Delete(id, quiet: true)), _ => Calls.Accepted(() =>
               doc.Objects.Undelete(serial) || doc.Objects.Add(shape, attributes) == id))
           select removed;

    private static IO<Unit> Replace(RhinoDoc doc, Guid id, RhinoObject made)
        => use(() => new ObjRef(doc, id)).Bind(target => Calls.Accepted(() => doc.Objects.Replace(target, made))).Bracket();

    public IO<RhinoObject> Construct(RhinoDoc doc, T state, Option<Fidelity> fidelity = default)
        => ConstructParts(doc, state, fidelity).Bind(built => IO.lift(() => Fault.Unless(built.Count is 1, RhinoReason.Mismatched, built.Count)
            .Map(_ => built[0]).MapFail(error => Calls.Disposed(built).Return(error))));

    private IO<Seq<RhinoObject>> ConstructParts(RhinoDoc doc, T state, Option<Fidelity> fidelity = default)
        => (from tolerances in Tolerances.Read(doc, Space.Model)
            let conditions = fidelity.Fold(new Conditions(tolerances), static (current, held) => current with { Fidelity = held })
            from accepted in IO.lift(() => Accept.Match<Fin<T>>(Some: accept => accept(conditions, state), None: () => state))
            from encoded in IO.lift(() => Codec.ToDictionary(accepted))
            from shapes in Scopes.Acquired(Parts.Match(Some: parts => parts(conditions, accepted), None: () => Build(conditions, accepted).Map(static shape => Seq(shape))))
            from present in IO.lift(Fault.Unless(!shapes.IsEmpty, RhinoReason.Missing, Codec.Name))
            from built in Scopes.Transfer(shapes.Map((geometry, index) => Scopes.Transfer(IO.lift(() => Shell(geometry)), owner =>
                IO.lift(() => Write(owner.Geometry, index is 0 ? encoded : new ArchivableDictionary(), index is 0 ? shapes.Count : 0, index, Transform.Identity))
                    .Map(_ => owner))))
            select built).Bracket();

    // --- [CALLBACKS]

    internal Unit Moved(RhinoObject owner, Either<Transform, SpaceMorph> change)
        => Stored(owner.Geometry).Filter(stored => !stored.ContainsKey(TransformRefusal) && (Count(stored) is 0 || stored.Version == Codec.Version)).Iter(stored => {
            Fin<ArchivableDictionary> next = change.Match(
                Left: transform => Count(stored) is 0 ? stored.Clone() : Decoded(stored).Bind(state => Transformed(state, transform)).Bind(Codec.ToDictionary),
                Right: morph => Morphed.Filter(_ => Count(stored) is 1).ToFin(Fault.Of(RhinoReason.Unsupported, morph))
                    .Bind(move => Decoded(stored).Bind(state => move(state, morph))).Bind(Codec.ToDictionary));
            Transform prior = Track(stored);
            Transform movement = change.Match(Left: transform => transform * prior, Right: _ => prior);
            ignore(next.Bind(encoded => Write(owner.Geometry, encoded, Count(stored), Index(stored), movement)).IfFail(error => {
                ArchivableDictionary detached = stored.Clone();
                ignore(Fault.Unless(detached.Set(TransformRefusal, error.Message) && owner.Geometry.UserDictionary.Set(Codec.Name, detached),
                    RhinoReason.Unwritable, owner.Id).IfFail(static failure => Session.Failed(failure)));
                return (Count(stored) > 0
                    ? ignore(IO.lift(() => RhinoApp.WriteLine(
                        $"The transform changed the {Description.Singular} beyond its editable definition. Undo the transform to restore parametric editing.")).RunSafe())
                    : unit).Return(Session.Failed(error));
            }));
        });

    internal string Named(bool plural) => plural ? Description.Plural : Description.Singular;

    internal Unit Draw(RhinoObject owner, DrawEventArgs args, Action drawn)
        => ignore(Session.Run(IO.lift(drawn).Bind(_ => Drawn.Traverse(draw => IO.lift(() => State(owner)).Bind(state => draw(state, args))).As())));

    internal IEnumerable<ObjRef> Pick(RhinoObject owner, PickContext context, Func<IEnumerable<ObjRef>> picked)
        => Picked.Bind(pick => Session.Run(IO.lift(() => State(owner)).Bind(state => pick(state, context))).ToOption())
            .Match(Some: static found => found.AsEnumerable(), None: picked);

    internal Unit Duplicated(RhinoObject owner, RhinoObject source) {
        GeometryBase geometry = source.Geometry;
        return Stored(geometry).Iter(stored => ignore(stored.ContainsKey(TransformRefusal) || Current(geometry, stored)
            ? owner.Geometry.UserDictionary.Set(Codec.Name, stored.Clone())
            : owner.Geometry.UserDictionary.Remove(Codec.Name)));
    }
}

public sealed record FrameChange(Plane Frame, Vector3d Scale) {
    public static Fin<FrameChange> Of(Plane frame, Transform motion) => (motion.IsValid, motion.IsAffine) switch {
        (true, true) => Moved(frame, motion * frame.Origin, axis => motion * axis),
        (true, false) => Fault.Of(RhinoReason.Unsupported, motion),
        _ => Fault.Of(RhinoReason.Invalid, motion),
    };

    public static Fin<FrameChange> Of(Plane frame, SpaceMorph morph, double tolerance)
        => Fault.Unless(tolerance is > 0d and < double.PositiveInfinity, RhinoReason.Invalid, tolerance)
            .Bind(_ => Moved(frame, morph.MorphPoint(frame.Origin),
                axis => (morph.MorphPoint(frame.Origin + axis * tolerance) - morph.MorphPoint(frame.Origin - axis * tolerance)) / (2d * tolerance)));

    private static Fin<FrameChange> Moved(Plane frame, Point3d origin, Func<Vector3d, Vector3d> move)
        => (move(frame.XAxis), move(frame.YAxis), move(frame.ZAxis)) switch {
            (var x, var y, var z) when x.IsValid && y.IsValid && z.IsValid && !(x.IsTiny() || y.IsTiny() || z.IsTiny()) &&
                new Plane(origin, x, y) is { IsValid: true } placed =>
                x.IsPerpendicularTo(y, RhinoMath.ZeroTolerance) && x.IsPerpendicularTo(z, RhinoMath.ZeroTolerance) && y.IsPerpendicularTo(z, RhinoMath.ZeroTolerance)
                    ? new FrameChange(placed, new Vector3d(x * placed.XAxis, y * placed.YAxis, z * placed.ZAxis))
                    : Fault.Of(RhinoReason.Unsupported, (frame, Axes: (x, y, z))),
            var axes => Fault.Of(RhinoReason.Invalid, (frame, Axes: axes)),
        };
}

// --- [SERVICES] ------------------------------------------------------------------------

public abstract class DefinedCurveObject<TSelf, T> : CustomCurveObject
    where TSelf : DefinedCurveObject<TSelf, T>, IDefined<CustomObjectDefinition<T>>, new() where T : notnull {
    protected DefinedCurveObject() { }

    protected DefinedCurveObject(Curve curve) : base(curve) { }

    protected sealed override void OnTransform(Transform transform) => TSelf.Definition.Moved(this, transform);

    protected sealed override void OnSpaceMorph(SpaceMorph morph) => TSelf.Definition.Moved(this, morph);

    public sealed override string ShortDescription(bool plural) => TSelf.Definition.Named(plural);

    protected sealed override void OnDraw(DrawEventArgs e) => TSelf.Definition.Draw(this, e, () => base.OnDraw(e));

    protected sealed override IEnumerable<ObjRef> OnPick(PickContext context) => TSelf.Definition.Pick(this, context, () => base.OnPick(context));

    protected sealed override void OnDuplicate(RhinoObject source) => TSelf.Definition.Duplicated(this, source);
}

public abstract class DefinedMeshObject<TSelf, T> : CustomMeshObject
    where TSelf : DefinedMeshObject<TSelf, T>, IDefined<CustomObjectDefinition<T>>, new() where T : notnull {
    protected DefinedMeshObject() { }

    protected DefinedMeshObject(Mesh mesh) : base(mesh) { }

    protected sealed override void OnTransform(Transform transform) => TSelf.Definition.Moved(this, transform);

    protected sealed override void OnSpaceMorph(SpaceMorph morph) => TSelf.Definition.Moved(this, morph);

    public sealed override string ShortDescription(bool plural) => TSelf.Definition.Named(plural);

    protected sealed override void OnDraw(DrawEventArgs e) => TSelf.Definition.Draw(this, e, () => base.OnDraw(e));

    protected sealed override IEnumerable<ObjRef> OnPick(PickContext context) => TSelf.Definition.Pick(this, context, () => base.OnPick(context));

    protected sealed override void OnDuplicate(RhinoObject source) => TSelf.Definition.Duplicated(this, source);
}

public abstract class DefinedBrepObject<TSelf, T> : CustomBrepObject
    where TSelf : DefinedBrepObject<TSelf, T>, IDefined<CustomObjectDefinition<T>>, new() where T : notnull {
    protected DefinedBrepObject() { }

    protected DefinedBrepObject(Brep brep) : base(brep) { }

    protected sealed override void OnTransform(Transform transform) => TSelf.Definition.Moved(this, transform);

    protected sealed override void OnSpaceMorph(SpaceMorph morph) => TSelf.Definition.Moved(this, morph);

    public sealed override string ShortDescription(bool plural) => TSelf.Definition.Named(plural);

    protected sealed override void OnDraw(DrawEventArgs e) => TSelf.Definition.Draw(this, e, () => base.OnDraw(e));

    protected sealed override IEnumerable<ObjRef> OnPick(PickContext context) => TSelf.Definition.Pick(this, context, () => base.OnPick(context));

    protected sealed override void OnDuplicate(RhinoObject source) => TSelf.Definition.Duplicated(this, source);
}

public abstract class DefinedPointObject<TSelf, T> : CustomPointObject
    where TSelf : DefinedPointObject<TSelf, T>, IDefined<CustomObjectDefinition<T>>, new() where T : notnull {
    protected DefinedPointObject() { }

    protected DefinedPointObject(Point point) : base(point) { }

    protected sealed override void OnTransform(Transform transform) => TSelf.Definition.Moved(this, transform);

    protected sealed override void OnSpaceMorph(SpaceMorph morph) => TSelf.Definition.Moved(this, morph);

    public sealed override string ShortDescription(bool plural) => TSelf.Definition.Named(plural);

    protected sealed override void OnDraw(DrawEventArgs e) => TSelf.Definition.Draw(this, e, () => base.OnDraw(e));

    protected sealed override IEnumerable<ObjRef> OnPick(PickContext context) => TSelf.Definition.Pick(this, context, () => base.OnPick(context));

    protected sealed override void OnDuplicate(RhinoObject source) => TSelf.Definition.Duplicated(this, source);
}
