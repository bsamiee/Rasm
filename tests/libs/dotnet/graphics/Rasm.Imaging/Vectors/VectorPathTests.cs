using System.Drawing;
using System.Numerics;
using Rasm.Imaging.Vectors;
using Rasm.Testing;
using UnitsNet;
using Xunit;

namespace Rasm.Imaging.Tests.Vectors;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class VectorPathTests {
    private static VectorPath Read(string data) => VectorPath.From(data).ThrowIfFail();

    // --- [PATH_DATA]

    [Fact]
    public void RelativeCommandsReadAsTheirAbsoluteForms()
        => Assert.Equal(
            Read("M10 10 20 10H30V20C30 25 25 30 20 30S10 25 10 20Q10 15 15 15T20 10A5 5 0 0 1 25 15ZL12 14"),
            Read("m10,10,10,0h10v10c0 5-5 10-10 10s-10-5-10-10q0-5 5-5t5-5a5 5 0 015 5zl2 4"));

    [Theory]
    [InlineData("M0 0L2 0L2 2Z", true, 3)]
    [InlineData("M0 0L2 0L2 2L0 0Z", true, 3)]
    [InlineData("M0 0L2 0L2 2", false, 2)]
    public void ClosingReturnsToTheStartOnce(string data, bool closed, int curves) {
        VectorSubpath subpath = Assert.Single(Read(data).Subpaths);
        Assert.Equal((closed, curves), (subpath.Closed, subpath.Curves.Count));
        Assert.Equal(closed ? Vector2.Zero : new Vector2(2f), subpath.Curves[^1].End);
    }

    [Fact]
    public void WrittenDataReadsAsTheSamePath() {
        VectorPath path = Read("M.1 .2C1e-3 4 4.5.5 4 0ZM7 7A3 2 30 1 0 9 9");
        Assert.Equal(path, Read(path.To()));
    }

    [Theory]
    [InlineData("M0 0L5", "L5")]
    [InlineData("L1 1", "L1 1")]
    [InlineData("M0 0 L1 1 K2", "K2")]
    [InlineData("M0 0A1 1 0 2 0 3 3", "A1 1 0 2 0 3 3")]
    public void UnreadableDataNamesItsUnreadPart(string data, string unread)
        => Assert.Equal(Some(unread), Expect.FailedReason(VectorPath.From(data), ImagingReason.Malformed).SubjectAs<string>());

    // --- [CURVES]

    [Theory]
    [InlineData(false, true, 0f, 1)]
    [InlineData(false, false, 1f, 1)]
    [InlineData(true, true, 1f, 3)]
    [InlineData(true, false, 0f, 3)]
    public void ArcsFollowTheCircleTheirFlagsChoose(bool large, bool sweep, float center, int count) {
        Seq<VectorCurve> curves = VectorCurve.Arc(Vector2.UnitX, Vector2.UnitY, Vector2.One, Angle.Zero, large, sweep);
        Assert.Equal(count, curves.Count);
        Assert.Equal((Vector2.UnitX, Vector2.UnitY), (curves[0].Start, curves[^1].End));
        Assert.All(curves.Bind(static curve => Seq(curve.End, (curve.Start + 3f * (curve.StartControl + curve.EndControl) + curve.End) / 8f)),
            point => Assert.Equal(1f, Vector2.Distance(new Vector2(center), point), 3e-4f));
    }

    [Theory]
    [InlineData("M0 0C0 4 4 4 4 0", 0f, 0f, 4f, 3f)]
    [InlineData("M0 0Q2 4 4 0", 0f, 0f, 4f, 2f)]
    [InlineData("M0 0A1 1 0 0 1 4 0", 0f, -2f, 4f, 0f)]
    public void BoundsHoldTheCurveAndNotItsControlPoints(string data, float left, float top, float right, float bottom) {
        RectangleF bounds = Read(data).Bounds.IfNone(RectangleF.Empty);
        Expect.Close(new Vector4(left, top, right, bottom), new Vector4(bounds.Left, bounds.Top, bounds.Right, bounds.Bottom), 1e-5d);
    }

    [Fact]
    public void AnEmptyPathHasNoBounds() => Assert.True(Read("").Bounds.IsNone);
}
