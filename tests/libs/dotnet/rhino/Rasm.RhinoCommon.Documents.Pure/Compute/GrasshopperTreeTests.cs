using System.IO.Compression;
using System.Text;
using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Compute;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.Testing;
using Rhino.Geometry;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Pure.Tests.Compute;

// --- [TESTS] ---------------------------------------------------------------------------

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

            int expected = leftSegments.AsSpan().SequenceCompareTo(rightSegments);
            Assert.Equal(int.Sign(expected), int.Sign(left.CompareTo(right)));
            Assert.Equal(expected is 0, left == right);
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

        GrasshopperTree<int> tree = GrasshopperTree.OfBranches([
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
            GrasshopperTree.OfBranches([(branch, [Some(1)]), (branch, [Some(2)])]),
            RhinoReason.Repeated);
    }

    [Fact]
    public void TreeTraverseAccumulatesFailuresAcrossBranchesAndPreservesEmptyBranchesWhenGrafting() {
        GrasshopperPath p0 = GrasshopperPath.From(0).ThrowIfFail();
        GrasshopperPath p1 = GrasshopperPath.From(1).ThrowIfFail();
        GrasshopperTree<int> tree = GrasshopperTree.OfBranches([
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

    // --- [ITEMS]

    [Fact]
    public void ValuesRoundTripThroughTheirItemAndInvalidOnesAreRefused() {
        Assert.True(RoundTripped(value: true));
        Assert.Equal(42, RoundTripped(42));
        Assert.Equal(3.5d, RoundTripped(3.5d));
        _ = Expect.FailedReason(GrasshopperItem.Of(double.NaN), RhinoReason.OutOfRange);
        _ = Expect.FailedReason(GrasshopperItem.Of(double.PositiveInfinity), RhinoReason.OutOfRange);

        Assert.Equal("hello \"world\"", RoundTripped("hello \"world\""));
        Assert.Equal("unquoted-text", new GrasshopperItem("System.String", "unquoted-text").Read<string>().ThrowIfFail());

        Point3d point = new(1.25d, -2.5d, 3.75d);
        Assert.Equal(point, RoundTripped(point));
        Assert.Equal(point, new GrasshopperItem("Rhino.Geometry.Point3d", "[1.25,-2.5,3.75]").Read<Point3d>().ThrowIfFail());
        _ = Expect.FailedReason(GrasshopperItem.Of(Point3d.Unset), RhinoReason.Invalid);

        Assert.Equal(new Vector3d(0d, 1d, -2d), RoundTripped(new Vector3d(0d, 1d, -2d)));
        Line line = new(new Point3d(0d, 0d, 0d), new Point3d(1d, 2d, 3d));
        Assert.Equal(line, RoundTripped(line));
        Assert.Equal(new Interval(-5d, 10d), RoundTripped(new Interval(-5d, 10d)));
        Transform transform = Transform.Translation(2d, -3d, 4d);
        Assert.Equal(transform, RoundTripped(transform));
        MeshFace face = new(0, 1, 2, 3);
        Assert.Equal(face, RoundTripped(face));

        static T RoundTripped<T>(T value) where T : notnull => GrasshopperItem.Of(value).Bind(static item => item.Read<T>()).ThrowIfFail();
    }

    [Fact]
    public void AnUnreadableItemNamesItsBranchIndexAndType() {
        GrasshopperPath branch = GrasshopperPath.From(0, 1).ThrowIfFail();
        GrasshopperTree<GrasshopperItem> corrupt = GrasshopperTree.OfBranches([
            (branch, [None, Some(new GrasshopperItem("Rhino.Geometry.Point3d", "not-json"))]),
        ]).ThrowIfFail();
        Fault<RhinoReason> fault = Expect.FailedReason(corrupt.Read<Point3d>(), RhinoReason.Mismatched);
        Assert.Equal((branch, 1, "Rhino.Geometry.Point3d", "Rhino.Geometry.Point3d"), Assert.IsType<(GrasshopperPath, int, string, string)>(fault.Subject));
    }

    // --- [ARCHIVES]

    [Fact]
    public void ARhinoArchiveRoundTripsJsonWithValueEquality() {
        byte[] payload = [1, 2, 3, 4, 5, 6, 7, 8];
        RhinoArchive archive = RhinoArchive.From(80, 20260301u, payload).ThrowIfFail();
        RhinoArchive reparsed = RhinoArchive.FromJson(archive.ToJson()).ThrowIfFail();

        Assert.Equal(archive, reparsed);
        Assert.Equal(archive.GetHashCode(), reparsed.GetHashCode());
        _ = Expect.FailedReason(RhinoArchive.From(0, 1u, payload), RhinoReason.OutOfRange);
        _ = Expect.FailedReason(RhinoArchive.From(80, 1u, []), RhinoReason.Invalid);
    }

    [Fact]
    public void AGrasshopperArchiveInflatesRawDeflateAndGzipWithinItsLimit() {
        byte[] semanticPayload = Encoding.UTF8.GetBytes(new string('A', 2048) + "GH_ARCHIVE_MARKER");
        byte[] fastestDeflate = Compress(semanticPayload, gzip: false, CompressionLevel.Fastest);
        byte[] smallestDeflate = Compress(semanticPayload, gzip: false, CompressionLevel.SmallestSize);
        byte[] gzipped = Compress(semanticPayload, gzip: true, CompressionLevel.Optimal);

        GrasshopperArchive fastest = GrasshopperArchive.FromBase64(Convert.ToBase64String(fastestDeflate)).ThrowIfFail();
        GrasshopperArchive smallest = GrasshopperArchive.FromBytes(smallestDeflate).ThrowIfFail();
        GrasshopperArchive gzip = GrasshopperArchive.FromBytes(gzipped).ThrowIfFail();

        Assert.Equal(semanticPayload, fastest.Inflate(semanticPayload.Length).ThrowIfFail().ToArray());
        Assert.Equal(semanticPayload, smallest.Inflate(semanticPayload.Length).ThrowIfFail().ToArray());
        Assert.Equal(semanticPayload, gzip.Inflate(semanticPayload.Length).ThrowIfFail().ToArray());

        _ = Expect.FailedReason(fastest.Inflate(semanticPayload.Length - 1), RhinoReason.OutOfRange);
        _ = Expect.FailedReason(fastest.Inflate(0), RhinoReason.OutOfRange);
        _ = Expect.FailedReason(GrasshopperArchive.FromBase64("!!!not-base64!!!"), RhinoReason.Unreadable);
        _ = Expect.FailedReason(GrasshopperArchive.FromBytes([]), RhinoReason.Invalid);
    }

    private static byte[] Compress(byte[] payload, bool gzip, CompressionLevel level) {
        using MemoryStream output = new();
        using (Stream stream = gzip
            ? new GZipStream(output, level, leaveOpen: true)
            : new DeflateStream(output, level, leaveOpen: true))
            stream.Write(payload.AsSpan());
        return output.ToArray();
    }
}
