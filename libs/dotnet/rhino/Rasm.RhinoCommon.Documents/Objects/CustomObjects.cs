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

    public Option<Func<T, SpaceMorph, Fin<T>>> Morphed { get; init; }

    public Option<(string Singular, string Plural)> Description { get; init; }

    public Option<Func<T, DrawEventArgs, IO<Unit>>> Drawn { get; init; }

    public Option<Func<T, PickContext, IO<Seq<ObjRef>>>> Picked { get; init; }

    // --- [STATE]

    public Fin<T> State(RhinoObject owner) => Stored(owner).ToFin(Fault.Of(RhinoReason.Missing, Codec.Name)).Bind(Decoded);

    public StateSource<T> Selected(RhinoDoc doc, Option<Guid> first = default)
        => new(
            Owners(doc, first).Bind(owners => IO.lift(() => owners.Map(static owner => owner.Stored).Traverse(Decoded).As())),
            (DocumentEvents.SelectionChanged.In(doc).Signal + DocumentEvents.ObjectReplaced.In(doc).Signal).PerTurn.Signal.Feed,
            commit => Commits.Commit(
                    doc, commit.Name, Owners(doc, first).Bind(owners => owners.MapM(held => Edit(doc, held.Owner, commit.Change))), Some<Redraw>(new Redraw.AllViews(Deferred: true)))
                .Map(static _ => unit));

    private IO<Seq<(RhinoObject Owner, ArchivableDictionary Stored)>> Owners(RhinoDoc doc, Option<Guid> first)
        => new ObjectTarget.Selected(Grips: true).In(doc).Map(found => toSeq(found.Choose(owner => Stored(owner).Map(stored => (Owner: owner, Stored: stored)))
            .OrderByDescending(held => first == Some(held.Owner.Id))).Strict());

    private Option<ArchivableDictionary> Stored(RhinoObject owner)
        => Conversions.Present(owner.Geometry.AttachedDictionary.TryGetDictionary(Codec.Name, out ArchivableDictionary held), held);

    private Fin<T> Decoded(ArchivableDictionary stored) => Codec.FromDictionary(stored).Bind(record => record.Present.ToFin(Codec.Refusal(stored)));

    private Fin<Unit> Write(GeometryBase geometry, T state)
        => Codec.ToDictionary(state).Bind(encoded => Fault.Unless(geometry.UserDictionary.Set(Codec.Name, encoded), RhinoReason.Unwritable, Codec.Name));

    // --- [DOCUMENTS]

    public IO<Guid> Add(RhinoDoc doc, T state, Option<ObjectAttributes> attributes = default, Option<HistoryRecord> history = default)
        => (from shell in Construct(doc, state)
            from made in use(() => shell)
            from added in made switch {
                CustomCurveObject curve => IO.lift(() => doc.Objects.AddRhinoObject(curve, history.ValueUnsafe())),
                CustomMeshObject mesh => IO.lift(() => doc.Objects.AddRhinoObject(mesh, history.ValueUnsafe())),
                CustomBrepObject brep => IO.lift(() => doc.Objects.AddRhinoObject(brep, history.ValueUnsafe())),
                CustomPointObject point => IO.lift(() => doc.Objects.AddRhinoObject(point, history.ValueUnsafe())),
                _ => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, made.ObjectType)),
            }
            from id in IO.lift(() => Conversions.Required(Conversions.Present(made.Id), subject: Codec.Name))
            from written in attributes.Traverse(held => Products.Accepted(() => doc.Objects.ModifyAttributes(id, held, quiet: true))).As()
            select id).Bracket().OnMainThread;

    public IO<Unit> Edit(RhinoDoc doc, RhinoObject owner, Func<T, Fin<T>> change)
        => (from held in IO.lift(() => State(owner))
            from changed in IO.lift(() => change(held))
            from replaced in unless(EqualityComparer<T>.Default.Equals(held, changed),
                (from shell in Construct(doc, changed)
                 from made in use(() => shell)
                 from target in use(() => new ObjRef(doc, owner.Id))
                 from accepted in Products.Accepted(() => doc.Objects.Replace(target, made))
                 select accepted).Bracket()).As()
            select unit).OnMainThread;

    public IO<RhinoObject> Construct(RhinoDoc doc, T state, Option<Fidelity> fidelity = default)
        => from tolerances in Tolerances.Read(doc, Space.Model)
           from built in Build(fidelity.Fold(new Conditions(tolerances), static (conditions, held) => conditions with { Fidelity = held }), state)
           from shell in use(() => built).Bind(IO<RhinoObject> (GeometryBase geometry) => IO.lift(Fin<RhinoObject> () => Write(geometry, state).Bind(Fin<RhinoObject> (Unit _) => Shell(geometry)))).Bracket()
           select shell;

    // --- [CALLBACKS]

    internal Unit Moved(RhinoObject owner, Either<Transform, SpaceMorph> change)
        => change.Match(
                Left: transform => Some(State(owner).Bind(state => Transformed(state, transform))),
                Right: morph => Morphed.Map(move => State(owner).Bind(state => move(state, morph))))
            .Iter(moved => ignore(moved.Bind(state => Write(owner.Geometry, state)).IfFail(static error => Session.Failed(error))));

    internal string Named(bool plural, Func<string> fallback) => Description.Match(Some: names => plural ? names.Plural : names.Singular, None: fallback);

    internal Unit Draw(RhinoObject owner, DrawEventArgs args, Action drawn)
        => ignore(Session.Run(IO.lift(drawn).Bind(_ => Drawn.Traverse(draw => IO.lift(() => State(owner)).Bind(state => draw(state, args))).As())));

    internal IEnumerable<ObjRef> Pick(RhinoObject owner, PickContext context, Func<IEnumerable<ObjRef>> picked)
        => Picked.Bind(pick => Session.Run(IO.lift(() => State(owner)).Bind(state => pick(state, context))).ToOption())
            .Match(Some: static found => found.AsEnumerable(), None: picked);

    internal Unit Duplicated(RhinoObject owner, RhinoObject source) => State(source).Bind(state => Write(owner.Geometry, state)).IfFail(static error => Session.Failed(error));
}

public sealed record FrameChange(Plane Frame, Vector3d Scale) {
    public static Fin<FrameChange> Of(Plane frame, Transform motion) => Moved(frame, motion * frame.Origin, axis => motion * axis);

    public static Fin<FrameChange> Of(Plane frame, SpaceMorph morph, double tolerance)
        => Moved(
            frame,
            morph.MorphPoint(frame.Origin),
            axis => (morph.MorphPoint(frame.Origin + axis * tolerance) - morph.MorphPoint(frame.Origin - axis * tolerance)) / (2d * tolerance));

    private static Fin<FrameChange> Moved(Plane frame, Point3d origin, Func<Vector3d, Vector3d> move)
        => Seq(frame.XAxis, frame.YAxis, frame.ZAxis).Map(move).Strict() switch {
            [var x, var y, var z] when !(x.IsTiny() || y.IsTiny() || z.IsTiny()) && new Plane(origin, x, y) is { IsValid: true } placed
                => new FrameChange(placed, new Vector3d(x * placed.XAxis, y * placed.YAxis, z * placed.ZAxis)),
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

    public sealed override string ShortDescription(bool plural) => TSelf.Definition.Named(plural, () => base.ShortDescription(plural));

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

    public sealed override string ShortDescription(bool plural) => TSelf.Definition.Named(plural, () => base.ShortDescription(plural));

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

    public sealed override string ShortDescription(bool plural) => TSelf.Definition.Named(plural, () => base.ShortDescription(plural));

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

    public sealed override string ShortDescription(bool plural) => TSelf.Definition.Named(plural, () => base.ShortDescription(plural));

    protected sealed override void OnDraw(DrawEventArgs e) => TSelf.Definition.Draw(this, e, () => base.OnDraw(e));

    protected sealed override IEnumerable<ObjRef> OnPick(PickContext context) => TSelf.Definition.Pick(this, context, () => base.OnPick(context));

    protected sealed override void OnDuplicate(RhinoObject source) => TSelf.Definition.Duplicated(this, source);
}
