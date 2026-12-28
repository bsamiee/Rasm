using System.Diagnostics.CodeAnalysis;
using System.IO.Compression;
using CsCheck;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Compute;
using Rasm.Testing;
using Rhino.Geometry;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Pure.Tests.Compute;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class GrasshopperTreeTests {

    // --- [PATHS]

    [Fact]
    public void PathsReadBackFromTheirNotationAndSortIndexByIndex()
        => Gen.Int[0, 32].Array[1, 6].Select(Gen.Int[0, 32].Array[1, 6]).Sample(static (leftSegments, rightSegments) => {
            GrasshopperPath left = Path(leftSegments);

            Assert.Equal(left, GrasshopperPath.Parse(left.ToString()).ThrowIfFail());
            Assert.Equal(int.Sign(leftSegments.AsSpan().SequenceCompareTo(rightSegments)), int.Sign(left.CompareTo(Path(rightSegments))));
        });

    [Theory]
    [InlineData("{0;3}", new[] { 0, 3 })]
    [InlineData("{ 0 ; 3 ; }", new[] { 0, 3 })]
    [InlineData("0;1;2", new[] { 0, 1, 2 })]
    public void APathIsReadWithOrWithoutBracesAndALastSeparator(string input, int[] expected)
        => Assert.Equal(expected, GrasshopperPath.Parse(input).ThrowIfFail().Indices);

    [Theory]
    [InlineData("")]
    [InlineData("{}")]
    [InlineData("{0;;1}")]
    [InlineData("{;0}")]
    [InlineData("{-1}")]
    [InlineData("{0;abc}")]
    public void AMalformedOrNegativePathIsRefused(string input) => _ = Expect.FailedReason(GrasshopperPath.Parse(input), RhinoReason.Unqualified);

    [Fact]
    public void AShiftDropsIndicesFromItsOwnEndAndLeavesAtLeastOne() {
        GrasshopperPath path = Path(2, 5, 9);

        Assert.Equal((Path(5, 9), Path(2, 5)), (path.Shift(1).ThrowIfFail(), path.Shift(-1).ThrowIfFail()));
        _ = Expect.FailedReason(path.Shift(3), RhinoReason.OutOfRange);
        _ = Expect.FailedReason(path.Shift(-3), RhinoReason.OutOfRange);
    }

    // --- [TREES]

    [Fact]
    public void ARepeatedBranchIsRefused()
        => _ = Expect.FailedReason(GrasshopperTree.OfBranches([(Path(0, 1), [Some(1)]), (Path(0, 1), [Some(2)])]), RhinoReason.Repeated);

    [Fact]
    public void AGraftGivesEverySlotItsBranchAndKeepsAnEmptyOne()
        => Assert.Equal(
            GrasshopperTree.OfBranches<int>([(Path(0), []), (Path(1, 0), [None]), (Path(1, 1), [Some(5)])]).ThrowIfFail(),
            GrasshopperTree.OfBranches<int>([(Path(0), []), (Path(1), [None, Some(5)])]).ThrowIfFail().Graft().ThrowIfFail());

    [Fact]
    public void EveryUnreadableItemNamesItsBranchIndexAndType() {
        GrasshopperItem corrupt = new("Rhino.Geometry.Point3d", "not-json");

        Error failure = GrasshopperTree.OfBranches<GrasshopperItem>([(Path(0), [Some(corrupt)]), (Path(0, 1), [None, Some(corrupt)])]).ThrowIfFail().Read<Point3d>().RequireFailure();

        Assert.Equal(
            [(Path(0), 0, corrupt.Type, corrupt.Type), (Path(0, 1), 1, corrupt.Type, corrupt.Type)],
            failure.Failures<Fault<RhinoReason>>().Map(static fault => Assert.IsType<(GrasshopperPath, int, string, string)>(fault.Subject)));
    }

    // --- [ITEMS]

    [Fact]
    public void ValuesAreSentAndReadUnderTheNamesRhinoGivesTheirTypeAndParts() {
        Sent(value: true, "System.Boolean", "true");
        Sent(3.5d, "System.Double", "3.5");
        Sent("wall", "System.String", "\"wall\"");
        Sent(new Point3d(1.25d, -2.5d, 3.75d), "Rhino.Geometry.Point3d", """{"X":1.25,"Y":-2.5,"Z":3.75}""");
        Sent(new Line(new Point3d(0d, 0d, 0d), new Point3d(1d, 2d, 3d)), "Rhino.Geometry.Line", """{"From":{"X":0,"Y":0,"Z":0},"To":{"X":1,"Y":2,"Z":3}}""");
        Sent(new Interval(-5d, 10d), "Rhino.Geometry.Interval", """{"T0":-5,"T1":10}""");
        Sent(new MeshFace(0, 1, 2, 3), "Rhino.Geometry.MeshFace", """{"A":0,"B":1,"C":2,"D":3}""");
        Sent(Transform.Translation(2d, -3d, 4d), "Rhino.Geometry.Transform",
            """{"M00":1,"M01":0,"M02":0,"M03":2,"M10":0,"M11":1,"M12":0,"M13":-3,"M20":0,"M21":0,"M22":1,"M23":4,"M30":0,"M31":0,"M32":0,"M33":1}""");

        static void Sent<T>(T value, string type, [StringSyntax(StringSyntaxAttribute.Json)] string data) where T : notnull {
            Assert.Equal(new GrasshopperItem(type, data), GrasshopperItem.Of(value).ThrowIfFail());
            Assert.Equal(value, new GrasshopperItem(type, data).Read<T>().ThrowIfFail());
        }
    }

    [Fact]
    public void TextWithoutQuotesAndAPointAsAnArrayAreReadAsServersWriteThem() {
        Assert.Equal("unquoted-text", new GrasshopperItem("System.String", "unquoted-text").Read<string>().ThrowIfFail());
        Assert.Equal(new Point3d(1.25d, -2.5d, 3.75d), new GrasshopperItem("Rhino.Geometry.Point3d", "[1.25,-2.5,3.75]").Read<Point3d>().ThrowIfFail());
    }

    [Fact]
    public void ANumberOrPointThatIsNotFiniteIsNeverSent() {
        _ = Expect.FailedReason(GrasshopperItem.Of(double.NaN), RhinoReason.OutOfRange);
        _ = Expect.FailedReason(GrasshopperItem.Of(double.PositiveInfinity), RhinoReason.OutOfRange);
        _ = Expect.FailedReason(GrasshopperItem.Of(Point3d.Unset), RhinoReason.Invalid);
    }

    // --- [ARCHIVES]

    [Fact]
    public void AnArchiveInflatesFromGzipUpToItsLimitAndNoFurther() {
        byte[] text = [.. Enumerable.Repeat((byte)'A', 2048)];
        using MemoryStream compressed = new();
        using (GZipStream gzip = new(compressed, CompressionLevel.Optimal, leaveOpen: true))
            gzip.Write(text);
        GrasshopperArchive archive = GrasshopperArchive.FromBytes(compressed.ToArray()).ThrowIfFail();

        Assert.Equal(text, archive.Inflate(text.Length).ThrowIfFail().ToArray());
        _ = Expect.FailedReason(archive.Inflate(text.Length - 1), RhinoReason.OutOfRange);
        _ = Expect.FailedReason(GrasshopperArchive.FromBase64("!!!not-base64!!!"), RhinoReason.Unreadable);
    }

    // --- [FIXTURES]

    private static GrasshopperPath Path(params int[] indices) => GrasshopperPath.From(toSeq(indices)).ThrowIfFail();
}
