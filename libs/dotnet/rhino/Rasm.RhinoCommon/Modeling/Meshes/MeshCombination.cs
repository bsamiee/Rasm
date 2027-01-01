using System.Drawing;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Units;
using Rasm.Traversals;
using Rhino.Runtime;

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

    public sealed record Unwrapped(MeshUnwrapMethod Method) : MeshCombination { public Option<Plane> Symmetry { get; init; } }

    private sealed record Plain : MeshCombination { public override string ToString() => nameof(Cleaned); }

    public static MeshCombination Cleaned { get; } = new Plain();

    public IO<Shapes<Mesh>> Run(Conditions conditions, Seq<Mesh> meshes)
        => Operations.Abandonable(meshes, held => Combined(conditions, held, owned: false), held => Combined(conditions, held, owned: true));

    internal static IO<Mesh> Appended(Seq<Mesh> meshes)
        => Scopes.Transfer(static () => new Mesh(), whole => IO.lift(() => whole.Append(meshes)).Bind(_ => Calls.Of(() => whole)));

    private unsafe IO<Shapes<Mesh>> Combined(Conditions conditions, Seq<Mesh> meshes, bool owned) {
        Seq<int> indices = toSeq(Range(0, meshes.Count));
        IO<Mesh> Writable(Mesh mesh) => owned ? IO.pure(mesh) : Scopes.Acquired(Calls.Copied(mesh));

        return this switch {
            Joined { MissingColors: var missing } => IO.lift(() => missing.IsSome || Native.Available).Bind(native => native
                ? IO.lift(() => Native.Geometry<Mesh>(nameof(Joined), made => {
                    nint[] inputs = [.. meshes.Map(static mesh => Interop.NativeGeometryConstPointer(mesh))];
                    rhino_color[] colors = [.. missing.IfNone([]).Map(Native.Argb)];
                    fixed (nint* first = inputs)
                    fixed (rhino_color* defaults = colors)
                        return NativeMethods.rhino_meshes_join((ON_Geometry**)first, (nuint)inputs.Length, defaults, (nuint)colors.Length, (ON_Geometry**)made);
                }, meshes))
                : Appended(meshes))
                .Map(joined => new Shapes<Mesh>(joined) { Sources = [indices] }),
            MatchedEdges match when !double.IsFinite(match.Distance) || match.Distance < 0d =>
                IO.fail<Shapes<Mesh>>(Fault.Of(RhinoReason.OutOfRange, match.Distance)),
            MatchedEdges match => meshes.MapM(Writable)
                .Bind(held => Calls.Many(() => Mesh.MatchEdges(held, match.Distance, match.SimpleSplits, match.Ratchet, match.Average, match.Join)))
                .Bracket()
                .Map(matched => (match.Join, matched.Count) switch {
                    (true, 1) => new Shapes<Mesh>(matched) { Sources = [indices] },
                    (false, var count) when count == meshes.Count => Shapes<Mesh>.Corresponding(matched),
                    _ => new Shapes<Mesh>(matched),
                }),
            Plain =>
                (from results in Scopes.Captured(() => Mesh.CreateFromIterativeCleanup(meshes, conditions.Tolerances.Absolute) ?? new Mesh?[meshes.Count], static rows => rows)
                 from aligned in IO.lift(Fault.Unless(results.Length == meshes.Count, RhinoReason.Mismatched, (results.Length, meshes.Count)))
                 from made in Calls.Each(meshes.Map((mesh, index) => results[index] is { } cleaned
                     ? IO.lift(() => Calls.Validated<Mesh>(cleaned, nameof(Mesh.CreateFromIterativeCleanup), index))
                     : Writable(mesh)))
                 select Shapes<Mesh>.Corresponding(made)).BracketFail(),
            Unwrapped unwrap =>
                (from method in IO.lift(Conversions.Known(unwrap.Method))
                 from valid in IO.lift(Fault.Unless(unwrap.Symmetry.ForAll(static plane => plane.IsValid), RhinoReason.Invalid, unwrap.Symmetry))
                 from held in meshes.MapM(Writable)
                 from unwrapped in (from unwrapper in use(() => new MeshUnwrapper(held))
                                    from symmetric in IO.lift(() => unwrap.Symmetry.Iter(plane => unwrapper.SymmetryPlane = plane))
                                    from accepted in Calls.Accepted(() => unwrapper.Unwrap(method))
                                    select unit).Bracket()
                 select Shapes<Mesh>.Corresponding(held)).BracketFail(),
        };
    }
}
