using Rasm.Geometry.Curves;
using Xunit;

namespace Rasm.Geometry.Tests.Curves;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class InterlacingTests {
    private const double Tolerance = 1e-4d;

    private static ParametricCurve.Spline Closed(params Seq<Vector3D<double>> corners) => ParametricCurve.Spline.Polyline(corners.Add(corners[0])).ThrowIfFail();

    [Fact]
    public void AStrandPassesOverAndUnderInTurnAlongATrefoil() {
        ParametricCurve trefoil = ParametricCurve.Harmonic.Validated([(1, new(0d, 1d, 0d), new(1d, 0d, 0d)), (2, new(0d, -2d, 0d), new(2d, 0d, 0d))]).ThrowIfFail();

        Seq<(ParametricCurve Strand, bool Over)> strands = Interlacing.Interlaced([trefoil], Tolerance).ThrowIfFail();

        Assert.Equal<bool>([false, true, false, true, false, true], strands.Map(static strand => strand.Over));
        Assert.All(trefoil.Crossings(Tolerance).ThrowIfFail(), crossing => Assert.Equal<bool>([false, true], strands
            .Filter(strand => (strand.Strand.Closest(crossing.First.Position, Tolerance).ThrowIfFail().Position - crossing.First.Position).Norm <= 2d * Tolerance)
            .Map(static strand => strand.Over).Order()));
    }

    [Fact]
    public void StrandsOfCrossingSquaresKeepTheirCornersWhole() {
        ParametricCurve square = Closed(new(0d, 0d, 0d), new(4d, 0d, 0d), new(4d, 4d, 0d), new(0d, 4d, 0d));
        ParametricCurve shifted = Closed(new(2d, 2d, 0d), new(6d, 2d, 0d), new(6d, 6d, 0d), new(2d, 6d, 0d));

        Seq<(ParametricCurve Strand, bool Over)> strands = Interlacing.Interlaced([square, shifted], Tolerance).ThrowIfFail();

        Assert.Equal<int>([2, 2], strands.CountBy(static strand => strand.Over).Select(static count => count.Value));
        Assert.All(strands, static strand => Assert.False(IsCorner(strand.Strand.At(strand.Strand.Domain.Start)) || IsCorner(strand.Strand.At(strand.Strand.Domain.End))));

        static bool IsCorner(Vector3D<double> at) => (at.X, at.Y) is (0d or 4d, 0d or 4d) or (2d or 6d, 2d or 6d);
    }
}
