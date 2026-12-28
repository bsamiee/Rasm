using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Surfaces;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record SurfaceCombination : IOperation<(Surface First, Surface Second), Shapes<Surface>> {
    public static SurfaceCombination Compatible { get; } = new Plain(nameof(Compatible), static (one, other) => Shapes<Surface>.Accepted(
        () => (NurbsSurface.MakeCompatible(one, other, out NurbsSurface first, out NurbsSurface second), [first, second]), nameof(Compatible)));

    private sealed record Plain(string Name, Func<Surface, Surface, IO<Seq<Surface>>> Made) : SurfaceCombination {
        public override string ToString() => Name;
    }

    public sealed record Tween(int Count) : SurfaceCombination {
        public int Samples { get; init; } = 10;
    }

    public sealed record RollingBall([property: Range(double.Epsilon, double.MaxValue)] double Radius) : SurfaceCombination {
        public (bool First, bool Second) Flips { get; init; }

        public Option<(SurfaceAddress First, SurfaceAddress Second)> Near { get; init; }
    }

    public IO<Shapes<Surface>> Run(Conditions conditions, (Surface First, Surface Second) subject)
        => Calls.OnGeometry([subject.First, subject.Second], this switch {
            Tween tween when tween.Count <= 0 || tween.Samples <= 0 => IO.fail<Seq<Surface>>(Fault.Of(RhinoReason.OutOfRange, tween)),
            Tween { Count: var count, Samples: var samples } => Calls.Many(() =>
                Surface.CreateTweenSurfacesWithSampling(subject.First, subject.Second, count, samples, conditions.Tolerances.Absolute)),
            Plain plain => plain.Made(subject.First, subject.Second),
            RollingBall { Radius: not (> 0d and < double.PositiveInfinity) } ball =>
                IO.fail<Seq<Surface>>(Fault.Of(RhinoReason.OutOfRange, ball.Radius)),
            RollingBall { Near.IsSome: true, Flips: not (false, false) } ball => IO.fail<Seq<Surface>>(Fault.Of(RhinoReason.Unsupported, ball)),
            RollingBall { Radius: var radius, Flips: var flips, Near: var near } => near.Match(
                Some: seeds => IO.lift(() => (subject.First.Parameter(seeds.First, 0), subject.Second.Parameter(seeds.Second, 1)).Apply(static (first, second) => (First: first, Second: second)).As())
                    .Bind(at => Calls.Many(() => Surface.CreateRollingBallFillet(subject.First, at.First, subject.Second, at.Second, radius, conditions.Tolerances.Absolute))),
                None: () => Calls.Many(() => Surface.CreateRollingBallFillet(subject.First, flips.First, subject.Second, flips.Second, radius, conditions.Tolerances.Absolute))),
        }).Map(static made => new Shapes<Surface>(made));
}
