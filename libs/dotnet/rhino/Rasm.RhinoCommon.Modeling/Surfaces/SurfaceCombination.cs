using System.ComponentModel.DataAnnotations;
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
    public abstract IO<Shapes<Surface>> Run(Conditions conditions, (Surface First, Surface Second) subject);

    public sealed record Tween(int Count) : SurfaceCombination {
        public int Samples { get; init; } = 10;

        public override IO<Shapes<Surface>> Run(Conditions conditions, (Surface First, Surface Second) subject)
            => Products.Many(() => Surface.CreateTweenSurfacesWithSampling(subject.First, subject.Second, Count, Samples, conditions.Tolerances.Absolute))
                .Map(static tweens => new Shapes<Surface>(tweens));
    }

    public sealed record Compatible : SurfaceCombination {
        public override IO<Shapes<Surface>> Run(Conditions conditions, (Surface First, Surface Second) subject)
            => from made in Products.Accepted(() => (NurbsSurface.MakeCompatible(subject.First, subject.Second, out NurbsSurface first, out NurbsSurface second), (First: first, Second: second)))
               from pair in Products.Transfer(Seq(Products.Of<Surface>(() => made.First), Products.Of<Surface>(() => made.Second)))
               select new Shapes<Surface>(pair);
    }

    public sealed record RollingBall([property: Range(double.Epsilon, double.MaxValue)] double Radius) : SurfaceCombination {
        public RollingBallSide Side { get; init; } = new RollingBallSide.Normals();

        public override IO<Shapes<Surface>> Run(Conditions conditions, (Surface First, Surface Second) subject)
            => Products.Many(() => Side switch {
                RollingBallSide.Normals { FlipFirst: var flipFirst, FlipSecond: var flipSecond }
                    => Surface.CreateRollingBallFillet(subject.First, flipFirst, subject.Second, flipSecond, Radius, conditions.Tolerances.Absolute),
                RollingBallSide.Near { First: var first, Second: var second }
                    => Surface.CreateRollingBallFillet(subject.First, first, subject.Second, second, Radius, conditions.Tolerances.Absolute),
            })
                .Map(static fillets => new Shapes<Surface>(fillets));
    }
}
