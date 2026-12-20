using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Surfaces;

// --- [MODELS] --------------------------------------------------------------------------

public readonly union RollingBallSide((bool FlipFirst, bool FlipSecond), (Point2d First, Point2d Second));

public closed record SurfaceCombination : IOperation<(Surface First, Surface Second), Shapes<Surface>> {

    // --- [CASES]

    public sealed record Tween(int Count) : SurfaceCombination {
        public int Samples { get; init; } = 10;
    }

    public sealed record Compatible : SurfaceCombination;

    public sealed record RollingBall([property: Range(double.Epsilon, double.MaxValue)] double Radius) : SurfaceCombination {
        public RollingBallSide Side { get; init; } = (false, false);
    }

    // --- [RUN]

    public IO<Shapes<Surface>> Run(Conditions conditions, (Surface First, Surface Second) subject)
        => Calls.OnGeometry([subject.First, subject.Second], this switch {
            Tween tween when tween.Count <= 0 || tween.Samples <= 0 => IO.fail<Seq<Surface>>(Fault.Of(RhinoReason.OutOfRange, tween)),
            Tween { Count: var count, Samples: var samples } => Calls.Many(() =>
                Surface.CreateTweenSurfacesWithSampling(subject.First, subject.Second, count, samples, conditions.Tolerances.Absolute)),
            Compatible => Shapes<Surface>.Accepted(() => (NurbsSurface.MakeCompatible(subject.First, subject.Second, out NurbsSurface first, out NurbsSurface second), [first, second]), this),
            RollingBall { Radius: not (> 0d and < double.PositiveInfinity) } ball =>
                IO.fail<Seq<Surface>>(Fault.Of(RhinoReason.OutOfRange, ball.Radius)),
            RollingBall { Radius: var radius, Side: ValueTuple<bool, bool>(var flipFirst, var flipSecond) } => Calls.Many(() =>
                Surface.CreateRollingBallFillet(subject.First, flipFirst, subject.Second, flipSecond, radius, conditions.Tolerances.Absolute)),
            RollingBall { Radius: var radius, Side: ValueTuple<Point2d, Point2d>(var first, var second) } => Calls.Many(() =>
                Surface.CreateRollingBallFillet(subject.First, first, subject.Second, second, radius, conditions.Tolerances.Absolute)),
            RollingBall { Side: null } => IO.fail<Seq<Surface>>(Fault.Of(RhinoReason.Missing, nameof(RollingBall.Side))),
        }).Map(static made => new Shapes<Surface>(made));
}
