using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.Surfaces;

// --- [MODELS] --------------------------------------------------------------------------

public closed record RollingBallSide {
    public sealed record Normals : RollingBallSide {
        public bool FlipFirst { get; init; }
        public bool FlipSecond { get; init; }
    }

    public sealed record Near(Point2d First, Point2d Second) : RollingBallSide;
}

public closed record SurfaceCombination : IOperation<(Surface First, Surface Second), Shapes<Surface>> {

    // --- [CASES]

    public sealed record Tween(int Count) : SurfaceCombination {
        public int Samples { get; init; } = 10;
    }

    public sealed record Compatible : SurfaceCombination;

    public sealed record RollingBall([property: Range(double.Epsilon, double.MaxValue)] double Radius) : SurfaceCombination {
        public RollingBallSide Side { get; init; } = new RollingBallSide.Normals();
    }

    // --- [RUN]

    public IO<Shapes<Surface>> Run(Conditions conditions, (Surface First, Surface Second) subject)
        => Products.OnGeometry([subject.First, subject.Second], this switch {
            Tween tween when tween.Count <= 0 || tween.Samples <= 0 => IO.fail<Seq<Surface>>(Fault.Of(RhinoReason.OutOfRange, tween)),
            Tween { Count: var count, Samples: var samples } => Products.Many(() =>
                Surface.CreateTweenSurfacesWithSampling(subject.First, subject.Second, count, samples, conditions.Tolerances.Absolute)),
            Compatible =>
                Products.Accepted(() => (NurbsSurface.MakeCompatible(subject.First, subject.Second, out NurbsSurface first, out NurbsSurface second), (First: first, Second: second)))
                    .Bind(made => Products.Many<Surface>(() => [made.First, made.Second])),
            RollingBall ball when !Validator.TryValidateObject(ball, new(ball), validationResults: null, validateAllProperties: true) =>
                IO.fail<Seq<Surface>>(Fault.Of(RhinoReason.OutOfRange, ball.Radius)),
            RollingBall { Radius: var radius, Side: RollingBallSide.Normals { FlipFirst: var flipFirst, FlipSecond: var flipSecond } } => Products.Many(() =>
                Surface.CreateRollingBallFillet(subject.First, flipFirst, subject.Second, flipSecond, radius, conditions.Tolerances.Absolute)),
            RollingBall { Radius: var radius, Side: RollingBallSide.Near { First: var first, Second: var second } } => Products.Many(() =>
                Surface.CreateRollingBallFillet(subject.First, first, subject.Second, second, radius, conditions.Tolerances.Absolute)),
        }).Map(static made => new Shapes<Surface>(made));
}
