using CsCheck;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Rasm.Editing;
using Rasm.Grasshopper.Parameters;
using Rasm.RhinoCommon;
using Xunit;

namespace Rasm.Grasshopper.Tests.Parameters;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class TreeValuesTests {
    private sealed record Cut([property: System.ComponentModel.DataAnnotations.Display(Name = "Piece.Mark")] string Mark, Option<int> Revision);

    // --- [ITEMS]

    [Fact]
    public Task MappingASparseTreePreservesEmptyBranchesNullSitesAndPerItemMetadata()
        => Gen.Int[1, 1000].Select(Gen.Int[1, 1000]).SampleAsync(static async (a, b) => {
            Tree<int> source = Garden.TreeFromArrays(Paths.CreateConsecutive(3, new Grasshopper2.Data.Path(2, 5), 1), [[a, 0], [], [b]],
                [[new(("Piece", 3)), MetaData.Empty], [], [new(("Piece", 7))]], [[false, true], [], [false]]);
            Tree<double> result = await RhinoHost.RunAsync(source.Each(static value => IO.pure(1d / value)));
            Assert.Equal(source.Paths, result.Paths);
            Assert.Equal([2, 0, 1], result.AllTwigs.Select(static twig => twig.LeafCount));
            Assert.True(result.Twigs[0].NullAt(1));
            Assert.Equal(1d, result.NonNullItems.First() * a, precision: 12);
            Assert.Equal(1d, result.NonNullItems.Last() * b, precision: 12);
            Assert.Equal([3, 7], result.NonNullPears.Select(static pear => {
                Assert.True(pear.Meta.Get("Piece", out int piece));
                return piece;
            }));
        });

    [Fact]
    public async Task FailedTreeItemsAreAllReportedInBranchOrderIncludingRepeatedValues() {
        Tree<int> source = Garden.TreeFromArrays([[-9, 1, -3], [], [-5, -9]]);
        Error failure = await source.Each(static value => value > 0 ? IO.pure(value) : IO.fail<int>(Fault.Of(RhinoReason.Invalid, value))).RequireFailureAsync();
        Assert.Equal([-9, -3, -5, -9], failure.Failures<Fault<RhinoReason>>().Map(static fault => Assert.IsType<int>(fault.Subject)));
    }

    [Fact]
    public Task CancellationAtASparseSiteStopsMappingBeforeTheNextPieceAndAllowsARetry()
        => RhinoHost.RunAsync(IO.lift(static () => {
            using CancellationTokenSource stop = CancellationTokenSource.CreateLinkedTokenSource(TestContext.Current.CancellationToken);
            Paths paths = Paths.CreateConsecutive(3, new Grasshopper2.Data.Path(5, 7), 1);
            Tree<int> source = Garden.TreeFromArrays(paths, [[], [2, 0, 3, 5], [7]], nulls: [[], [false, true, false, false], [false]]);
            Site interrupted = new(paths[1], 2);
            Atom<Seq<Site>> visited = Atom(Seq<Site>());
            Fin<Tree<int>> cancelled = source.MapPears((site, pear) => {
                _ = visited.Swap(items => items.Add(site));
                _ = when(site.Equals(interrupted), IO.lift(stop.Cancel)).As().Run();
                return Fin.Succ(pear);
            }, stop.Token);
            Assert.True(cancelled.RequireFailure().Is(Errors.Cancelled));
            Assert.Equal([new Site(paths[1], 0), interrupted], visited.Value);
            Tree<int> retry = source.MapItems(static value => Fin.Succ(value * 2), TestContext.Current.CancellationToken).ThrowIfFail();
            Assert.Equal(paths, retry.Paths);
            Assert.Equal([0, 4, 1], retry.AllTwigs.Select(static twig => twig.LeafCount));
            Assert.True(retry.Twigs[1].NullAt(1));
            Assert.Equal([4, 6, 10, 14], retry.NonNullItems);
        }));

    [Fact]
    public Task InsertingPiecesOutOfOrderSortsTheirPathsAndKeepsHolesAndMarksAtTheirSites()
        => RhinoHost.RunAsync(IO.lift(static () => {
            Paths paths = Paths.CreateConsecutive(3, new Grasshopper2.Data.Path(2, 5), 1);
            MetaData mark = new(("Piece", 17));
            Tree<int> source = Garden.TreeFromList(paths[1], [7, 11], [mark, MetaData.Empty]);
            Site first = new(paths[0], 1);
            Site last = new(paths[2], 2);
            Site cleared = new(paths[1], 1);
            Assert.Equal(first, Expect.FailedReason(source.EditSites([(cleared, null), (first, Garden.Pear(5))]), RhinoReason.Missing).Subject);
            Tree<int> revised = source.UpsertSites([(last, Garden.Pear(13)), (cleared, null), (first, Garden.Pear(5))]).ThrowIfFail();
            Assert.Equal(paths, revised.Paths);
            Assert.Equal([2, 2, 3], revised.AllTwigs.Select(static twig => twig.LeafCount));
            Assert.Equal([true, false, false, true, true, true, false], revised.AllTwigs.SelectMany(static twig => twig.Pears.Select(static pear => pear is null)));
            Assert.Equal([5, 7, 13], revised.NonNullItems);
            Assert.Equal(mark, revised.Twigs[1].MetaAt(0));
            Assert.Equal([7, 11], source.AllItems);
        }));

    [Fact]
    public Task SelectingASiteUsesItsPathAndOriginalIndexAcrossNulls()
        => RhinoHost.RunAsync(
            from source in IO.lift(static () => Garden.TreeFromArrays(Paths.CreateConsecutive(3, new Grasshopper2.Data.Path(5), 0),
                [[3], [5, 0, 7], [11]], nulls: [[false], [false, true, false], [false]]))
            from selected in IO.lift(source.Matching("{6}[2]"))
            from observed in IO.lift(() => {
                Assert.Equal(source.Paths[1], Assert.Single(selected.Paths.Forwards));
                Assert.Equal(7, Assert.Single(selected.AllItems));
            })
            select unit);

    [Fact]
    public Task AnInvalidSiteExpressionReportsTheUnreadableInput()
        => RhinoHost.RunAsync(IO.lift(static () => {
            Fault<RhinoReason> fault = Expect.FailedReason(Garden.TreeFromList([2, 7]).Matching("{[?"), RhinoReason.Unreadable);
            Assert.Equal("{[?", fault.Subject);
        }));

    // --- [METADATA]

    [Fact]
    public Task AnAbsentOptionalTagIsEmptyWhileAnAbsentRequiredTagNamesTheMissingMember()
        => RhinoHost.RunAsync(IO.lift(static () => Tagged.Of<int, Cut>(Garden.Pear(5, new MetaData(("Piece.Mark", "B"))))).Bind(static read => IO.lift(() => {
            Assert.Equal(new Cut("B", None), read.Meta);
            Fault<EditingReason> error = Expect.FailedReason(Tagged.Of<int, Cut>(Garden.Pear(5, MetaData.Empty)), EditingReason.Missing);
            Assert.Equal(new Key.Named(nameof(Cut.Mark)), error.Subject);
        })));

    [Fact]
    public Task ClearingARevisionRemovesTheOldTagWithoutErasingAnUnrelatedShopField()
        => RhinoHost.RunAsync(
            from cut in IO.lift(static () => Tagged.Of<int, Cut>(Garden.Pear(19, new MetaData(("Shop", "West"), ("Piece.Mark", "A"), (nameof(Cut.Revision), 3)))))
            from revised in IO.lift((cut with { Meta = new Cut("B", None) }).ToPear())
            from observed in IO.lift(() => {
                Assert.Equal(Some(3), cut.Meta.Revision);
                Assert.False(revised.Meta.ContainsName(nameof(Cut.Revision)));
                Assert.False(revised.Meta.ContainsName(nameof(Cut.Mark)));
                Assert.True(revised.Meta.Get("Piece.Mark", out string mark));
                Assert.True(revised.Meta.Get("Shop", out string shop));
                Assert.Equal(("B", "West"), (mark, shop));
            })
            select unit);

    [Fact]
    public Task OverlappingMetadataWritesMatchIndependentLastValuesWithoutNumericWidening()
        => RhinoHost.RunAsync(IO.lift(static () =>
            Gen.Const(static () => (Atom(new MetaData()), Atom(ImmutableDictionary<string, int>.Empty)))
                .SampleModelBased(
                    Gen.OneOf("Count", "Part", "Grade").Select(Gen.Int)
                        .Operation<Atom<MetaData>, Atom<ImmutableDictionary<string, int>>>(
                            static (actual, row) => actual.Swap(meta => new MetaField<int>(row.Item1).Write(meta, row.Item2).ThrowIfFail()),
                            static (model, row) => model.Swap(data => data.SetItem(row.Item1, row.Item2))),
                    equal: static (actual, model) => model.Value.Count == actual.Value.Count
                        && model.Value.All(row => actual.Value.Get(row.Key, out int value) && value == row.Value
                            && new MetaField<double>(row.Key).Read(actual.Value).IsNone))));
}
