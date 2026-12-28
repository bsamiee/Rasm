using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Rasm.Editing;
using Rasm.Grasshopper.Parameters;
using Rasm.RhinoCommon.Documents;
using Xunit;

namespace Rasm.Grasshopper.Tests.Parameters;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class TreeValuesTests {
    private sealed record Cut([property: System.ComponentModel.DataAnnotations.Display(Name = "Piece.Mark")] string Mark, Option<int> Revision);

    // --- [ITEMS]

    [Fact]
    public async Task MappingASparseTreePreservesEmptyBranchesNullSitesAndPerItemMetadata() {
        Tree<int> source = Garden.TreeFromArrays(Paths.CreateConsecutive(3, new Grasshopper2.Data.Path(2, 5), 1), [[4, 0], [], [8]],
            [[new(("Piece", 3)), MetaData.Empty], [], [new(("Piece", 7))]], [[false, true], [], [false]]);
        Tree<double> result = await RhinoHost.RunAsync(source.Each(static value => IO.pure(1d / value)));
        Assert.Equal(source.Paths, result.Paths);
        Assert.Equal([2, 0, 1], result.AllTwigs.Select(static twig => twig.LeafCount));
        Assert.True(result.Twigs[0].NullAt(1));
        Assert.Equal([(0.25, 3), (0.125, 7)], result.NonNullPears.Select(static pear => (pear.Item, pear.Meta.Get("Piece", out int piece) ? piece : 0)));
    }

    [Fact]
    public async Task FailedTreeItemsAreAllReportedInBranchOrderIncludingRepeatedValues() {
        Tree<int> source = Garden.TreeFromArrays([[-9, 1, -3], [], [-5, -9]]);
        Error failure = await source.Each(static value => value > 0 ? IO.pure(value) : IO.fail<int>(Fault.Of(RhinoReason.Invalid, value))).RequireFailureAsync();
        Assert.Equal([-9, -3, -5, -9], failure.Failures<Fault<RhinoReason>>().Map(static fault => Assert.IsType<int>(fault.Subject)));
    }

    [Fact]
    public Task ASiteExpressionCountsNullsInItsBranchAndReportsTheTextItCannotRead()
        => RhinoHost.RunAsync(IO.lift(static () => {
            Tree<int> source = Garden.TreeFromArrays(Paths.CreateConsecutive(3, new Grasshopper2.Data.Path(5), 0),
                [[3], [5, 0, 7], [11]], nulls: [[false], [false, true, false], [false]]);
            Tree<int> selected = source.Matching("{6}[2]").ThrowIfFail();
            Assert.Equal(source.Paths[1], Assert.Single(selected.Paths.Forwards));
            Assert.Equal(7, Assert.Single(selected.AllItems));
            Assert.Equal("{[?", Expect.FailedReason(source.Matching("{[?"), RhinoReason.Unreadable).Subject);
        }));

    // --- [METADATA]

    [Fact]
    public Task TagsReadByNameKeepUnrelatedFieldsAndDropTheOneTheirAuthorClears()
        => RhinoHost.RunAsync(IO.lift(static () => {
            Tagged<int, Cut> cut = Tagged.Of<int, Cut>(Garden.Pear(19, new MetaData(("Shop", "West"), ("Piece.Mark", "A"), (nameof(Cut.Revision), 3)))).ThrowIfFail();
            Assert.Equal(new Cut("A", Some(3)), cut.Meta);
            MetaData revised = (cut with { Meta = new Cut("B", None) }).ToPear().ThrowIfFail().Meta;
            Assert.False(revised.ContainsName(nameof(Cut.Revision)));
            Assert.True(revised.Get("Piece.Mark", out string mark));
            Assert.True(revised.Get("Shop", out string shop));
            Assert.Equal(("B", "West"), (mark, shop));
        }));

    [Fact]
    public Task AnAbsentRequiredTagIsNamedAndANumberOfAnotherTypeIsNotConverted()
        => RhinoHost.RunAsync(IO.lift(static () => {
            Assert.Equal(new Key.Named(nameof(Cut.Mark)), Expect.FailedReason(Tagged.Of<int, Cut>(Garden.Pear(5, MetaData.Empty)), EditingReason.Missing).Subject);
            Assert.True(new MetaField<double>("Count").Read(new MetaData(("Count", 3))).IsNone);
        }));
}
