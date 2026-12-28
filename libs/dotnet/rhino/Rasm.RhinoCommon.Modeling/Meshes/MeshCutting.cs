using System.Drawing;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Modeling.Analysis;
using Rasm.RhinoCommon.Units;
using Rhino.FileIO;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Meshes;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MeshCutting {
    public HostSetting SplitAtCoplanar { get; init; }

    public HostSetting CreateNgons { get; init; }

    public bool CompleteOpenCuts { get; init; }

    internal bool Unchanged => SplitAtCoplanar is HostSetting.Kept && CreateNgons is HostSetting.Kept && !CompleteOpenCuts;

    internal static Seq<Finding> Diagnostics(MeshSplitOptions options)
        => Diagnostics(Conversions.Rows(options.OpenCutEnds), Conversions.Present(options.TextLog.ToString()));

    internal static Seq<Finding> Diagnostics(Seq<Point3d> openCutEnds, Option<string> log)
        => log.Map(static Finding (text) => new Finding.Log(text)).ToSeq() + Finding.Locations((DefectKind.BadIntersections, openCutEnds));

    internal IO<T> Options<T>(Conditions conditions, Func<T> fresh) where T : MeshSplitOptions
        => from log in use(static () => new TextLog())
           from token in cancelToken
           let options = fresh()
           from chosen in IO.lift(() => (
                   SplitAtCoplanar.Apply(unit, enabled => ignore(options.SplitAtCoplanar = enabled)),
                   CreateNgons.Apply(unit, enabled => ignore(options.CreateNgons = enabled)))
               .Apply(static (_, _) => unit).As())
           from configured in IO.lift(() => {
               options.Tolerance = conditions.Tolerances.MeshIntersection;
               options.CancellationToken = token;
               options.TextLog = log;
               options.CompleteOpenCuts = CompleteOpenCuts;
               options.RequestOpenCutEnds = true;
               conditions.Progress.Iter(reporter => options.ProgressReporter = reporter);
           })
           select options;
}

public closed record MeshCombination : IOperation<Seq<Mesh>, Shapes<Mesh>> {
    public sealed record Joined : MeshCombination { public Option<Seq<Color>> MissingColors { get; init; } }

    public sealed record MatchedEdges(double Distance) : MeshCombination {
        public bool SimpleSplits { get; init; }
        public bool Ratchet { get; init; }
        public bool Average { get; init; }
        public bool Join { get; init; }
    }

    public static MeshCombination Cleaned { get; } = new Plain(nameof(Cleaned));

    private sealed record Plain(string Name) : MeshCombination { public override string ToString() => Name; }

    public sealed record Unwrapped(MeshUnwrapMethod Method) : MeshCombination { public Option<Plane> Symmetry { get; init; } }

    public IO<Shapes<Mesh>> Run(Conditions conditions, Seq<Mesh> meshes) => Operations.Abandonable(meshes, held => Combined(conditions, held));

    internal static IO<Mesh> Appended(Seq<Mesh> meshes)
        => Scopes.Transfer(static () => new Mesh(), whole => IO.lift(() => whole.Append(meshes)).Bind(_ => Calls.Of(() => whole)));

    private unsafe IO<Shapes<Mesh>> Combined(Conditions conditions, Seq<Mesh> meshes) {
        Seq<int> indices = toSeq(Range(0, meshes.Count));
        Seq<IO<Mesh>> copies = meshes.Map(static mesh => Calls.Copied(mesh));

        return this switch {
            Joined { MissingColors: var missing } => IO.lift(() => missing.IsSome || Native.Available).Bind(native => native
                ? IO.lift(() => Native.Geometry<Mesh>(nameof(Joined), made => {
                    nint[] inputs = [.. meshes.Map(static mesh => Interop.NativeGeometryConstPointer(mesh))];
                    rhino_color[] colors = [.. missing.IfNone([]).Map(Native.Argb)];
                    fixed (nint* first = inputs)
                    fixed (rhino_color* defaults = colors)
                        return ModelingNative.rhino_meshes_join((ON_Geometry**)first, (nuint)inputs.Length, defaults, (nuint)colors.Length, (ON_Geometry**)made);
                }, meshes))
                : Appended(meshes))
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
            Plain =>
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
}
