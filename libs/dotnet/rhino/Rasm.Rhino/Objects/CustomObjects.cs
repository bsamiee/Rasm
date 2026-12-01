using Rasm.Rhino.Document.Units;
using Rasm.Rhino.Persistence;
using Rhino;
using Rhino.Collections;
using Rhino.DocObjects;
using Rhino.DocObjects.Custom;

namespace Rasm.Rhino.Objects;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ObjectDefinition<T>(DictionaryCodec<T> Codec, Func<Tolerances, T, IO<GeometryBase>> Build, Func<T, Transform, Fin<T>> Transformed) where T : notnull {

    // --- [DEFINITION]

    public Option<Func<T, SpaceMorph, Fin<T>>> Morphed { get; init; }

    public required Func<GeometryBase, Fin<RhinoObject>> Shell { get; init; }

    public Option<(string Singular, string Plural)> Description { get; init; }

    // --- [STATE]

    public Fin<T> State(RhinoObject owner) =>
        from stored in Conversions.Present(owner.Geometry.UserDictionary.TryGetDictionary(Codec.Name, out ArchivableDictionary held), held).ToFin(Fault.Of(RhinoReason.Missing, Codec.Name))
        from record in Codec.FromDictionary(stored)
        from state in record.Present.ToFin(Codec.Refusal(stored))
        select state;

    // --- [DOCUMENTS]

    public IO<Guid> Add(RhinoDoc doc, T state, Option<ObjectAttributes> attributes, Option<HistoryRecord> history) =>
        from shell in Construct(doc, state)
        from id in use(() => shell).Bind(made =>
            (from _ in IO.lift(() => Insert(doc, made, history.ValueUnsafe()))
             from placed in IO.lift(Conversions.Required(Conversions.Present(made.Id)))
             select placed).BracketFail()).Bracket()
        from written in attributes.Traverse(held => Products.Accepted(() => doc.Objects.ModifyAttributes(id, held, quiet: true))).As()
        select id;

    public IO<Unit> Edit(RhinoDoc doc, RhinoObject owner, Func<T, Fin<T>> change) =>
        from changed in IO.lift(() => State(owner).Bind(change))
        from shell in Construct(doc, changed)
        from replaced in use(() => shell).Bind(made => Products.Accepted(() => doc.Objects.Replace(new ObjRef(doc, owner.Id), made))).Bracket()
        select unit;

    public IO<RhinoObject> Construct(RhinoDoc doc, T state) =>
        from tolerances in Tolerances.Read(doc, Space.Model)
        from built in Build(tolerances, state)
        from shell in use(() => built).Bind(geometry => IO.lift(Stamp(geometry, state).Bind(_ => Shell(geometry)))).Bracket()
        select shell;

    private static Fin<Unit> Insert(RhinoDoc doc, RhinoObject shell, HistoryRecord? history) =>
        shell switch {
            CustomCurveObject curve => fun(() => doc.Objects.AddRhinoObject(curve, history))(),
            CustomMeshObject mesh => fun(() => doc.Objects.AddRhinoObject(mesh, history))(),
            CustomBrepObject brep => fun(() => doc.Objects.AddRhinoObject(brep, history))(),
            CustomPointObject point => fun(() => doc.Objects.AddRhinoObject(point, history))(),
            _ => Fault.Of(RhinoReason.Unsupported, shell.ObjectType),
        };

    // --- [CALLBACKS]

    internal void Restamp(RhinoObject owner, Func<T, Fin<T>> change) =>
        _ = (from state in State(owner)
             from moved in change(state)
             from stamped in Stamp(owner.Geometry, moved)
             select stamped).IfFail(static error => Session.Failed(error));

    internal string Name(bool plural, Func<string> fallback) => Description.Match(Some: names => plural ? names.Plural : names.Singular, None: fallback);

    private Fin<Unit> Stamp(GeometryBase geometry, T state) =>
        Codec.ToDictionary(state).Bind(encoded => Fault.Unless(geometry.UserDictionary.Set(Codec.Name, encoded), RhinoReason.Unwritable, Codec.Name));
}

// --- [SERVICES] ------------------------------------------------------------------------

public abstract class DefinedCurveObject<TSelf, T> : CustomCurveObject
    where TSelf : DefinedCurveObject<TSelf, T>, IDefined<ObjectDefinition<T>>, new() where T : notnull {
    protected DefinedCurveObject() { }

    protected DefinedCurveObject(Curve curve) : base(curve) { }

    public Fin<T> State => TSelf.Definition.State(this);

    protected sealed override void OnTransform(Transform transform) => TSelf.Definition.Restamp(this, state => TSelf.Definition.Transformed(state, transform));

    protected sealed override void OnSpaceMorph(SpaceMorph morph) => TSelf.Definition.Morphed.Iter(morphed => TSelf.Definition.Restamp(this, state => morphed(state, morph)));

    public sealed override string ShortDescription(bool plural) => TSelf.Definition.Name(plural, () => base.ShortDescription(plural));
}

public abstract class DefinedMeshObject<TSelf, T> : CustomMeshObject
    where TSelf : DefinedMeshObject<TSelf, T>, IDefined<ObjectDefinition<T>>, new() where T : notnull {
    protected DefinedMeshObject() { }

    protected DefinedMeshObject(Mesh mesh) : base(mesh) { }

    public Fin<T> State => TSelf.Definition.State(this);

    protected sealed override void OnTransform(Transform transform) => TSelf.Definition.Restamp(this, state => TSelf.Definition.Transformed(state, transform));

    protected sealed override void OnSpaceMorph(SpaceMorph morph) => TSelf.Definition.Morphed.Iter(morphed => TSelf.Definition.Restamp(this, state => morphed(state, morph)));

    public sealed override string ShortDescription(bool plural) => TSelf.Definition.Name(plural, () => base.ShortDescription(plural));
}

public abstract class DefinedBrepObject<TSelf, T> : CustomBrepObject
    where TSelf : DefinedBrepObject<TSelf, T>, IDefined<ObjectDefinition<T>>, new() where T : notnull {
    protected DefinedBrepObject() { }

    protected DefinedBrepObject(Brep brep) : base(brep) { }

    public Fin<T> State => TSelf.Definition.State(this);

    protected sealed override void OnTransform(Transform transform) => TSelf.Definition.Restamp(this, state => TSelf.Definition.Transformed(state, transform));

    protected sealed override void OnSpaceMorph(SpaceMorph morph) => TSelf.Definition.Morphed.Iter(morphed => TSelf.Definition.Restamp(this, state => morphed(state, morph)));

    public sealed override string ShortDescription(bool plural) => TSelf.Definition.Name(plural, () => base.ShortDescription(plural));
}

public abstract class DefinedPointObject<TSelf, T> : CustomPointObject
    where TSelf : DefinedPointObject<TSelf, T>, IDefined<ObjectDefinition<T>>, new() where T : notnull {
    protected DefinedPointObject() { }

    protected DefinedPointObject(Point point) : base(point) { }

    public Fin<T> State => TSelf.Definition.State(this);

    protected sealed override void OnTransform(Transform transform) => TSelf.Definition.Restamp(this, state => TSelf.Definition.Transformed(state, transform));

    protected sealed override void OnSpaceMorph(SpaceMorph morph) => TSelf.Definition.Morphed.Iter(morphed => TSelf.Definition.Restamp(this, state => morphed(state, morph)));

    public sealed override string ShortDescription(bool plural) => TSelf.Definition.Name(plural, () => base.ShortDescription(plural));
}
