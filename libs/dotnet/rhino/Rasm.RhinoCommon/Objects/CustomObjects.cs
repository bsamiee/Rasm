using System.Collections.Generic;
using Rasm.RhinoCommon.Document;
using Rasm.RhinoCommon.Document.Units;
using Rasm.RhinoCommon.Persistence;
using Rhino;
using Rhino.Collections;
using Rhino.DocObjects;
using Rhino.DocObjects.Custom;

namespace Rasm.RhinoCommon.Objects;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ObjectDefinition<T>(DictionaryCodec<T> Codec, Func<Tolerances, T, IO<GeometryBase>> Build, Func<T, Transform, Fin<T>> Transformed) where T : notnull {

    // --- [DEFINITION]

    public Option<Func<T, SpaceMorph, Fin<T>>> Morphed { get; init; }

    public required Func<GeometryBase, Fin<RhinoObject>> Shell { get; init; }

    public Option<(string Singular, string Plural)> Description { get; init; }

    // --- [STATE]

    public Fin<T> State(RhinoObject owner)
        => from stored in Conversions.Present(ArchivableDictionaries.Held(owner.Geometry).TryGetDictionary(Codec.Name, out ArchivableDictionary held), held).ToFin(Fault.Of(RhinoReason.Missing, Codec.Name))
           from record in Codec.FromDictionary(stored)
           from state in record.Present.ToFin(Codec.Refusal(stored))
           select state;

    // --- [DOCUMENTS]

    public IO<Guid> Add(RhinoDoc doc, T state, Option<ObjectAttributes> attributes, Option<HistoryRecord> history)
        => Commits.Joined(doc, Codec.Name,
            from shell in Construct(doc, state)
            from id in Inserted(doc, shell, history)
            from written in attributes.Traverse(held => Products.Accepted(() => doc.Objects.ModifyAttributes(id, held, quiet: true))).As()
                .Catch(error => RhinoObjects.Withdrawn<Option<Unit>>(doc, [id], error))
            select id);

    public IO<Unit> Edit(RhinoDoc doc, RhinoObject owner, Func<T, Fin<T>> change)
        => from held in IO.lift(() => State(owner))
           from changed in IO.lift(() => change(held))
           from replaced in unless(EqualityComparer<T>.Default.Equals(held, changed),
               Construct(doc, changed).Bind(shell => Replaced(doc, owner.Id, shell))).As()
           select unit;

    private static IO<Unit> Replaced(RhinoDoc doc, Guid id, RhinoObject shell)
        => (from made in use(() => shell)
            from target in use(() => new ObjRef(doc, id))
            from accepted in Products.Accepted(() => doc.Objects.Replace(target, made))
            select accepted).Bracket();

    public IO<RhinoObject> Construct(RhinoDoc doc, T state)
        => from tolerances in Tolerances.Read(doc, Space.Model)
           from built in Build(tolerances, state)
           from shell in use(() => built).Bind(geometry => IO.lift(Write(geometry, state).Bind(_ => Shell(geometry)))).Bracket()
           select shell;

    private static IO<Guid> Inserted(RhinoDoc doc, RhinoObject shell, Option<HistoryRecord> history)
        => (from made in use(() => shell)
            from inserted in Insert(doc, made, history.ValueUnsafe())
            from id in IO.lift(() => Conversions.Required(Conversions.Present(made.Id)))
            select id).Bracket();

    private static IO<Unit> Insert(RhinoDoc doc, RhinoObject shell, HistoryRecord? history)
        => shell switch {
            CustomCurveObject curve => IO.lift(() => doc.Objects.AddRhinoObject(curve, history)),
            CustomMeshObject mesh => IO.lift(() => doc.Objects.AddRhinoObject(mesh, history)),
            CustomBrepObject brep => IO.lift(() => doc.Objects.AddRhinoObject(brep, history)),
            CustomPointObject point => IO.lift(() => doc.Objects.AddRhinoObject(point, history)),
            _ => IO.fail<Unit>(Fault.Of(RhinoReason.Unsupported, shell.ObjectType)),
        };

    // --- [CALLBACKS]

    internal void Update(RhinoObject owner, Either<Transform, SpaceMorph> change)
        => change.Match(
                Left: transform => Some(State(owner).Bind(state => Transformed(state, transform))),
                Right: morph => Morphed.Map(move => State(owner).Bind(state => move(state, morph))))
            .Iter(moved => _ = moved.Bind(state => Write(owner.Geometry, state)).IfFail(static error => Session.Failed(error)));

    internal string Name(bool plural, Func<string> fallback) => Description.Match(Some: names => plural ? names.Plural : names.Singular, None: fallback);

    private Fin<Unit> Write(GeometryBase geometry, T state)
        => Codec.ToDictionary(state).Bind(encoded => Fault.Unless(geometry.UserDictionary.Set(Codec.Name, encoded), RhinoReason.Unwritable, Codec.Name));
}

// --- [SERVICES] ------------------------------------------------------------------------

public abstract class DefinedCurveObject<TSelf, T> : CustomCurveObject
    where TSelf : DefinedCurveObject<TSelf, T>, IDefined<ObjectDefinition<T>>, new() where T : notnull {
    protected DefinedCurveObject() { }

    protected DefinedCurveObject(Curve curve) : base(curve) { }

    protected sealed override void OnTransform(Transform transform) => TSelf.Definition.Update(this, transform);

    protected sealed override void OnSpaceMorph(SpaceMorph morph) => TSelf.Definition.Update(this, morph);

    public sealed override string ShortDescription(bool plural) => TSelf.Definition.Name(plural, () => base.ShortDescription(plural));
}

public abstract class DefinedMeshObject<TSelf, T> : CustomMeshObject
    where TSelf : DefinedMeshObject<TSelf, T>, IDefined<ObjectDefinition<T>>, new() where T : notnull {
    protected DefinedMeshObject() { }

    protected DefinedMeshObject(Mesh mesh) : base(mesh) { }

    protected sealed override void OnTransform(Transform transform) => TSelf.Definition.Update(this, transform);

    protected sealed override void OnSpaceMorph(SpaceMorph morph) => TSelf.Definition.Update(this, morph);

    public sealed override string ShortDescription(bool plural) => TSelf.Definition.Name(plural, () => base.ShortDescription(plural));
}

public abstract class DefinedBrepObject<TSelf, T> : CustomBrepObject
    where TSelf : DefinedBrepObject<TSelf, T>, IDefined<ObjectDefinition<T>>, new() where T : notnull {
    protected DefinedBrepObject() { }

    protected DefinedBrepObject(Brep brep) : base(brep) { }

    protected sealed override void OnTransform(Transform transform) => TSelf.Definition.Update(this, transform);

    protected sealed override void OnSpaceMorph(SpaceMorph morph) => TSelf.Definition.Update(this, morph);

    public sealed override string ShortDescription(bool plural) => TSelf.Definition.Name(plural, () => base.ShortDescription(plural));
}

public abstract class DefinedPointObject<TSelf, T> : CustomPointObject
    where TSelf : DefinedPointObject<TSelf, T>, IDefined<ObjectDefinition<T>>, new() where T : notnull {
    protected DefinedPointObject() { }

    protected DefinedPointObject(Point point) : base(point) { }

    protected sealed override void OnTransform(Transform transform) => TSelf.Definition.Update(this, transform);

    protected sealed override void OnSpaceMorph(SpaceMorph morph) => TSelf.Definition.Update(this, morph);

    public sealed override string ShortDescription(bool plural) => TSelf.Definition.Name(plural, () => base.ShortDescription(plural));
}
