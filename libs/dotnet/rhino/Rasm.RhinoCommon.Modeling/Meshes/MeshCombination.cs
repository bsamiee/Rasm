using System.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino.Runtime.InteropWrappers;

namespace Rasm.RhinoCommon.Modeling.Meshes;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record MeshCombination : IOperation<Seq<Mesh>, Shapes<Mesh>> {
    public sealed record Joined : MeshCombination { public Option<Seq<Color>> MissingColors { get; init; } }

    public sealed record MatchedEdges(double Distance) : MeshCombination {
        public bool SimpleSplits { get; init; }
        public bool Ratchet { get; init; }
        public bool Average { get; init; }
        public bool Join { get; init; }
    }

    public sealed record Cleaned : MeshCombination;

    public sealed record Unwrapped(MeshUnwrapMethod Method) : MeshCombination { public Option<Plane> Symmetry { get; init; } }

    public IO<Shapes<Mesh>> Run(Conditions conditions, Seq<Mesh> meshes) => Operations.Abandonable(meshes, held => Combined(conditions, held));

    private unsafe IO<Shapes<Mesh>> Combined(Conditions conditions, Seq<Mesh> meshes) {
        Seq<int> indices = toSeq(Range(0, meshes.Count));
        Seq<IO<Mesh>> copies = meshes.Map(static mesh => Calls.Copied(mesh));

        return this switch {
            Joined { MissingColors: var missing } => IO.lift(() => missing.IsSome || Native.Available).Bind(native => native
                ? (from inputs in Pointed(meshes)
                   let colors = missing.IfNone([]).Map(Native.Argb).Strict()
                   from joined in IO.lift(() => Native.Geometry<Mesh>(nameof(Joined), made => {
                       fixed (rhino_color* first = colors.AsSpan())
                           return ModelingNative.rhino_mesh_join_create((void*)inputs.ConstPointer(), first, (nuint)colors.Count, (void**)made);
                   }, inputs, meshes))
                   select joined).Bracket()
                : Scopes.Transfer(static () => new Mesh(), joined => IO.lift(() => joined.Append(meshes)).Bind(_ => Calls.Of(() => joined))))
                .Map(joined => new Shapes<Mesh>(joined) { Sources = [indices] }),
            MatchedEdges match when !double.IsFinite(match.Distance) || match.Distance < 0d =>
                IO.fail<Shapes<Mesh>>(Fault.Of(RhinoReason.OutOfRange, match.Distance)),
            MatchedEdges match => Scopes.Acquired(Scopes.Transfer(copies))
                .Bind(held => Calls.Many(() => Mesh.MatchEdges(held, match.Distance, match.SimpleSplits, match.Ratchet, match.Average, match.Join)))
                .Bracket()
                .Map(matched => (match.Join, matched.Count) switch {
                    (true, 1) => new Shapes<Mesh>(matched) { Sources = [indices] },
                    (false, var count) when count == meshes.Count => Shapes<Mesh>.Corresponding(matched),
                    _ => new Shapes<Mesh>(matched),
                }),
            Cleaned =>
                (from results in Scopes.Captured(() => Mesh.CreateFromIterativeCleanup(meshes, conditions.Tolerances.Absolute) ?? new Mesh?[meshes.Count], static rows => rows)
                 from aligned in IO.lift(Fault.Unless(results.Length == meshes.Count, RhinoReason.Mismatched, (results.Length, meshes.Count)))
                 from made in Calls.Each(copies.Map((copy, index) => results[index] is { } cleaned ? Calls.Of(() => cleaned) : Scopes.Acquired(copy)))
                 select Shapes<Mesh>.Corresponding(made)).BracketFail(),
            Unwrapped unwrap =>
                (from method in IO.lift(Conversions.Known(unwrap.Method))
                 from valid in IO.lift(Fault.Unless(unwrap.Symmetry.ForAll(static plane => plane.IsValid), RhinoReason.Invalid, unwrap.Symmetry))
                 from held in Scopes.Acquired(Scopes.Transfer(copies))
                 from unwrapped in (from unwrapper in use(() => new MeshUnwrapper(held))
                                    from symmetric in IO.lift(() => unwrap.Symmetry.Iter(plane => unwrapper.SymmetryPlane = plane))
                                    from accepted in Calls.Accepted(() => unwrapper.Unwrap(method))
                                    select unit).Bracket()
                 select Shapes<Mesh>.Corresponding(held)).BracketFail(),
        };
    }

    internal static IO<SimpleArrayMeshPointer> Pointed(Seq<Mesh> meshes)
        => use(static () => new SimpleArrayMeshPointer()).Bind(array => IO.lift(() => meshes.Iter(mesh => array.Add(mesh, asConst: true)).Return(array)));
}
