using System.IO.Compression;
using System.Text;
using System.Text.Json;
using CsCheck;
using Rasm.Data;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Testing;
using Rhino.Geometry;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Host;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class GrasshopperTreeTests {

    // --- [PATHS]

    [Fact]
    public void ValidPathsRoundTripThroughCanonicalNotationAndSortLexicographically()
        => Gen.Int[0, 32].Array[1, 6].Select(Gen.Int[0, 32].Array[1, 6]).Sample(static (leftSegments, rightSegments) => {
            GrasshopperPath left = GrasshopperPath.From(toSeq(leftSegments)).ThrowIfFail();
            GrasshopperPath right = GrasshopperPath.From(toSeq(rightSegments)).ThrowIfFail();

            GrasshopperPath reparsed = GrasshopperPath.Parse(left.ToString()).ThrowIfFail();
            Assert.Equal(left, reparsed);
            Assert.Equal(left.GetHashCode(), reparsed.GetHashCode());
            Assert.Equal(leftSegments.Length, left.Depth);

            int shared = int.Min(leftSegments.Length, rightSegments.Length);
            int expected = leftSegments.Length.CompareTo(rightSegments.Length);
            for (int i = 0; i < shared; i++) {
                int comparison = leftSegments[i].CompareTo(rightSegments[i]);
                if (comparison is not 0) {
                    expected = comparison;
                    break;
                }
            }

            Assert.Equal(int.Sign(expected), int.Sign(left.CompareTo(right)));
            Assert.Equal(expected == 0, left == right);
            Assert.Equal(expected < 0, left < right);
        });

    [Theory]
    [InlineData("{0;3}", new[] { 0, 3 })]
    [InlineData("{ 0 ; 3 ; }", new[] { 0, 3 })]
    [InlineData("0;1;2", new[] { 0, 1, 2 })]
    [InlineData("7", new[] { 7 })]
    public void PathParsingAcceptsBracedTrailingSemicolonAndBareForms(string input, int[] expected) {
        GrasshopperPath parsed = GrasshopperPath.Parse(input).ThrowIfFail();
        Assert.Equal(expected, parsed.Indices);
    }

    [Theory]
    [InlineData("")]
    [InlineData("{}")]
    [InlineData("{ }")]
    [InlineData("{0;;1}")]
    [InlineData("{-1}")]
    [InlineData("{0;abc}")]
    [InlineData("{;0}")]
    public void PathParsingRejectsMalformedAndNegativePaths(string input)
        => _ = Expect.FailedReason(GrasshopperPath.Parse(input), RhinoReason.Unqualified);

    [Fact]
    public void PathNavigationPreservesBoundsOnParentAppendAndShift() {
        GrasshopperPath path = GrasshopperPath.From(2, 5, 9).ThrowIfFail();

        Assert.Equal(GrasshopperPath.From(2, 5).ThrowIfFail(), path.Parent.IfNone(GrasshopperPath.Root));
        Assert.True(GrasshopperPath.Root.Parent.IsNone);
        Assert.Equal(GrasshopperPath.From(2, 5, 9, 0).ThrowIfFail(), path.Append(0).ThrowIfFail());
        _ = Expect.FailedReason(path.Append(-1), RhinoReason.OutOfRange);
        Assert.Equal(GrasshopperPath.From(5, 9).ThrowIfFail(), path.Shift(1).ThrowIfFail());
        Assert.Equal(GrasshopperPath.From(2, 5).ThrowIfFail(), path.Shift(-1).ThrowIfFail());
        Assert.Equal(path, path.Shift(0).ThrowIfFail());
        _ = Expect.FailedReason(path.Shift(3), RhinoReason.OutOfRange);
        _ = Expect.FailedReason(path.Shift(-3), RhinoReason.OutOfRange);
    }

    // --- [TREES]

    [Fact]
    public void TreesPreserveEmptyBranchesSparseNullSlotsAndAbsentBranchDistinction() {
        GrasshopperPath emptyBranch = GrasshopperPath.From(9, 0).ThrowIfFail();
        GrasshopperPath sparseBranch = GrasshopperPath.From(9, 1).ThrowIfFail();
        GrasshopperPath missingBranch = GrasshopperPath.From(9, 2).ThrowIfFail();

        GrasshopperTree<int> tree = GrasshopperTree<int>.OfBranches([
            (emptyBranch, []),
            (sparseBranch, [None, Some(4), None, Some(8)]),
        ]).ThrowIfFail();

        Assert.Equal(2, tree.BranchCount);
        Assert.Equal(4, tree.SlotCount);
        Assert.Equal(2, tree.ItemCount);
        Assert.Equal([4, 8], tree.Values);
        Assert.Equal([None, Some(4), None, Some(8)], tree.Flatten());
        Assert.True(tree.Branch(emptyBranch).Exists(static items => items.IsEmpty));
        Assert.True(tree.Branch(missingBranch).IsNone);
        Assert.True(tree.Item(sparseBranch, 0).IsNone);
        Assert.Equal(Some(4), tree.Item(sparseBranch, 1));
        Assert.True(tree.Item(sparseBranch, -1).IsNone);
        Assert.True(tree.Item(sparseBranch, 99).IsNone);
    }

    [Fact]
    public void TreeConstructionRejectsDuplicateBranchPaths() {
        GrasshopperPath branch = GrasshopperPath.From(0, 1).ThrowIfFail();

        _ = Expect.FailedReason(
            GrasshopperTree<int>.OfBranches([(branch, [Some(1)]), (branch, [Some(2)])]),
            RhinoReason.Repeated);
    }

    [Fact]
    public void TreeTraverseAccumulatesFailuresAcrossBranchesAndPreservesEmptyBranchesWhenGrafting() {
        GrasshopperPath p0 = GrasshopperPath.From(0).ThrowIfFail();
        GrasshopperPath p1 = GrasshopperPath.From(1).ThrowIfFail();
        GrasshopperTree<int> tree = GrasshopperTree<int>.OfBranches([
            (p0, []),
            (p1, [None, Some(-2), Some(5), Some(-7)]),
        ]).ThrowIfFail();

        Error failure = tree.Traverse(static Fin<int> (path, index, value)
            => value >= 0 ? value * 2 : Fault.Of(RhinoReason.OutOfRange, (path, index))).RequireFailure();

        Seq<Fault<RhinoReason>> faults = failure.Failures<Fault<RhinoReason>>();
        Assert.Equal(2, faults.Count);
        Assert.Equal((p1, 1), Assert.IsType<(GrasshopperPath, int)>(faults[0].Subject));
        Assert.Equal((p1, 3), Assert.IsType<(GrasshopperPath, int)>(faults[1].Subject));

        GrasshopperTree<int> grafted = tree.Graft().ThrowIfFail();
        Assert.True(grafted.Branch(p0).Exists(static items => items.IsEmpty));
        Assert.Equal([None], grafted.Branch(GrasshopperPath.From(1, 0).ThrowIfFail()).IfNone([]));
        Assert.Equal([Some(-2)], grafted.Branch(GrasshopperPath.From(1, 1).ThrowIfFail()).IfNone([]));
        Assert.Equal([Some(5)], grafted.Branch(GrasshopperPath.From(1, 2).ThrowIfFail()).IfNone([]));
    }

    // --- [CODECS]

    [Fact]
    public void PrimitiveAndGeometryCodecsRoundTripAndRejectInvalidValues() {
        Assert.True(GrasshopperCodecs.Boolean.Decode(GrasshopperCodecs.Boolean.Encode(true).ThrowIfFail()).ThrowIfFail());
        Assert.Equal(42, GrasshopperCodecs.Integer.Decode(GrasshopperCodecs.Integer.Encode(42).ThrowIfFail()).ThrowIfFail());
        Assert.Equal(3.5d, GrasshopperCodecs.Number.Decode(GrasshopperCodecs.Number.Encode(3.5d).ThrowIfFail()).ThrowIfFail());
        _ = Expect.FailedReason(GrasshopperCodecs.Number.Encode(double.NaN), RhinoReason.OutOfRange);
        _ = Expect.FailedReason(GrasshopperCodecs.Number.Encode(double.PositiveInfinity), RhinoReason.OutOfRange);

        Assert.Equal("hello \"world\"", GrasshopperCodecs.Text.Decode(GrasshopperCodecs.Text.Encode("hello \"world\"").ThrowIfFail()).ThrowIfFail());
        Assert.Equal("unquoted-text", GrasshopperCodecs.Text.Decode("unquoted-text").ThrowIfFail());

        Point3d point = new(1.25d, -2.5d, 3.75d);
        Assert.Equal(point, GrasshopperCodecs.Point.Decode(GrasshopperCodecs.Point.Encode(point).ThrowIfFail()).ThrowIfFail());
        Assert.Equal(point, GrasshopperCodecs.Point.Decode("[1.25,-2.5,3.75]").ThrowIfFail());
        _ = Expect.FailedReason(GrasshopperCodecs.Point.Encode(Point3d.Unset), RhinoReason.Invalid);

        Vector3d vector = new(0d, 1d, -2d);
        Assert.Equal(vector, GrasshopperCodecs.Vector.Decode(GrasshopperCodecs.Vector.Encode(vector).ThrowIfFail()).ThrowIfFail());

        Line line = new(new Point3d(0d, 0d, 0d), new Point3d(1d, 2d, 3d));
        Assert.Equal(line, GrasshopperCodecs.Line.Decode(GrasshopperCodecs.Line.Encode(line).ThrowIfFail()).ThrowIfFail());

        Plane plane = new(new Point3d(1d, 2d, 3d), Vector3d.XAxis, Vector3d.YAxis);
        Assert.Equal(plane, GrasshopperCodecs.Plane.Decode(GrasshopperCodecs.Plane.Encode(plane).ThrowIfFail()).ThrowIfFail());

        Circle circle = new(plane, 4.5d);
        Circle roundTrippedCircle = GrasshopperCodecs.Circle.Decode(GrasshopperCodecs.Circle.Encode(circle).ThrowIfFail()).ThrowIfFail();
        Assert.Equal(circle.Radius, roundTrippedCircle.Radius);
        Assert.Equal(circle.Plane, roundTrippedCircle.Plane);

        Arc arc = new(circle, new Interval(0.25d, 1.5d));
        Arc roundTrippedArc = GrasshopperCodecs.Arc.Decode(GrasshopperCodecs.Arc.Encode(arc).ThrowIfFail()).ThrowIfFail();
        Assert.Equal(arc.Radius, roundTrippedArc.Radius);
        Assert.Equal(arc.AngleDomain, roundTrippedArc.AngleDomain);

        Arc legacyAngleArc = GrasshopperCodecs.Arc.Decode(
            "{\"Plane\":{\"Origin\":{\"X\":0,\"Y\":0,\"Z\":0},\"XAxis\":{\"X\":1,\"Y\":0,\"Z\":0},\"YAxis\":{\"X\":0,\"Y\":1,\"Z\":0}},\"Radius\":2.0,\"Angle\":1.5}").ThrowIfFail();
        Assert.Equal(2d, legacyAngleArc.Radius);
        Assert.Equal(1.5d, legacyAngleArc.Angle, precision: 12);

        Rectangle3d rectangle = new(plane, new Interval(-1d, 2d), new Interval(-3d, 4d));
        Rectangle3d roundTrippedRect = GrasshopperCodecs.Rectangle.Decode(GrasshopperCodecs.Rectangle.Encode(rectangle).ThrowIfFail()).ThrowIfFail();
        Assert.Equal(rectangle.X, roundTrippedRect.X);
        Assert.Equal(rectangle.Y, roundTrippedRect.Y);

        Box box = new(plane, new Interval(0d, 2d), new Interval(0d, 3d), new Interval(0d, 4d));
        Box roundTrippedBox = GrasshopperCodecs.Box.Decode(GrasshopperCodecs.Box.Encode(box).ThrowIfFail()).ThrowIfFail();
        Assert.Equal(box.X, roundTrippedBox.X);
        Assert.Equal(box.Y, roundTrippedBox.Y);
        Assert.Equal(box.Z, roundTrippedBox.Z);

        Interval interval = new(-5d, 10d);
        Assert.Equal(interval, GrasshopperCodecs.Interval.Decode(GrasshopperCodecs.Interval.Encode(interval).ThrowIfFail()).ThrowIfFail());

        Transform transform = Transform.Translation(2d, -3d, 4d);
        Assert.Equal(transform, ComputeJson.Deserialize<Transform>(ComputeJson.Serialize(transform).ThrowIfFail()).ThrowIfFail());

        MeshFace face = new(0, 1, 2, 3);
        Assert.Equal(face, ComputeJson.Deserialize<MeshFace>(ComputeJson.Serialize(face).ThrowIfFail()).ThrowIfFail());

        JsonElement json = GrasshopperCodecs.Element.Decode("{\"a\":1}").ThrowIfFail();
        Assert.Equal(1, json.GetProperty("a").GetInt32());
    }

    [Fact]
    public void TreeEncodingAndDecodingPreserveSparseShapeAndTagFailuresWithBranchAndIndex() {
        GrasshopperPath p0 = GrasshopperPath.From(0, 0).ThrowIfFail();
        GrasshopperPath p1 = GrasshopperPath.From(0, 1).ThrowIfFail();
        GrasshopperTree<Point3d> source = GrasshopperTree<Point3d>.OfBranches([
            (p0, []),
            (p1, [None, Some(new Point3d(1d, 2d, 3d))]),
        ]).ThrowIfFail();

        GrasshopperTree<GrasshopperItem> encoded = GrasshopperCodecs.EncodeTree(source, GrasshopperCodecs.Point).ThrowIfFail();
        GrasshopperTree<Point3d> decoded = GrasshopperCodecs.DecodeTree(encoded, GrasshopperCodecs.Point).ThrowIfFail();
        Assert.Equal(source, decoded);

        GrasshopperTree<GrasshopperItem> corrupt = GrasshopperTree<GrasshopperItem>.OfBranches([
            (p1, [Some(new GrasshopperItem("Rhino.Geometry.Point3d", "not-json"))]),
        ]).ThrowIfFail();
        Fault<RhinoReason> fault = Expect.FailedReason(GrasshopperCodecs.DecodeTree(corrupt, GrasshopperCodecs.Point), RhinoReason.Mismatched);
        Assert.Equal((p1, 0, "Rhino.Geometry.Point3d", "Rhino.Geometry.Point3d"), Assert.IsType<(GrasshopperPath, int, string, string)>(fault.Subject));
    }

    // --- [ARCHIVES]

    [Fact]
    public void RhinoArchiveRoundTripsJsonWithValueEqualityAndDigest() {
        byte[] payload = [1, 2, 3, 4, 5, 6, 7, 8];
        RhinoArchive archive = RhinoArchive.From(80, 20260301u, payload).ThrowIfFail();
        RhinoArchive reparsed = GrasshopperCodecs.Archive.Decode(GrasshopperCodecs.Archive.Encode(archive).ThrowIfFail()).ThrowIfFail();

        Assert.Equal(archive, reparsed);
        Assert.Equal(archive.GetHashCode(), reparsed.GetHashCode());
        Assert.Equal(ContentDigest.Compute(DigestKind.Sha256, payload), reparsed.Digest);
        _ = Expect.FailedReason(RhinoArchive.From(0, 1u, payload), RhinoReason.OutOfRange);
        _ = Expect.FailedReason(RhinoArchive.From(80, 1u, []), RhinoReason.Invalid);
    }

    [Fact]
    public void GrasshopperArchiveInflatesRawDeflateAndGzipEnforcesLimitsAndComputesSemanticDigest() {
        byte[] semanticPayload = Encoding.UTF8.GetBytes(new string('A', 2048) + "GH_ARCHIVE_MARKER");
        byte[] fastestDeflate = Compress(semanticPayload, gzip: false, CompressionLevel.Fastest);
        byte[] smallestDeflate = Compress(semanticPayload, gzip: false, CompressionLevel.SmallestSize);
        byte[] gzipped = Compress(semanticPayload, gzip: true, CompressionLevel.Optimal);

        GrasshopperArchive fastest = GrasshopperArchive.FromBase64(Convert.ToBase64String(fastestDeflate)).ThrowIfFail();
        GrasshopperArchive smallest = GrasshopperArchive.FromBytes(smallestDeflate).ThrowIfFail();
        GrasshopperArchive gzip = GrasshopperArchive.FromBytes(gzipped).ThrowIfFail();

        Assert.Equal(semanticPayload, fastest.Inflate().ThrowIfFail().ToArray());
        Assert.Equal(semanticPayload, gzip.Inflate().ThrowIfFail().ToArray());
        Assert.Equal(fastest.InflatedDigest().ThrowIfFail(), smallest.InflatedDigest().ThrowIfFail());
        Assert.Equal(fastest.InflatedDigest().ThrowIfFail(), gzip.InflatedDigest().ThrowIfFail());

        _ = Expect.FailedReason(fastest.Inflate(maxBytes: Some(512)), RhinoReason.OutOfRange);
        _ = Expect.FailedReason(fastest.Inflate(maxBytes: Some(0)), RhinoReason.OutOfRange);
        _ = Expect.FailedReason(GrasshopperArchive.FromBase64("!!!not-base64!!!"), RhinoReason.Unreadable);
        _ = Expect.FailedReason(GrasshopperArchive.FromBytes([]), RhinoReason.Invalid);
    }

    private static byte[] Compress(byte[] payload, bool gzip, CompressionLevel level) {
        using MemoryStream output = new();
        using Stream stream = gzip
            ? new GZipStream(output, level, leaveOpen: true)
            : new DeflateStream(output, level, leaveOpen: true);
        stream.Write(payload.AsSpan());
        stream.Flush();
        return output.ToArray();
    }
}
