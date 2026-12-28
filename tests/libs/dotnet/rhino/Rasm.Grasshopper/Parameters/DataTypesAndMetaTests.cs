using CsCheck;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Parameters;
using Grasshopper2.Types.Assistant;
using Grasshopper2.Types.Conversion;
using GrasshopperIO.DataBase;
using Rasm.Editing;
using Rasm.Grasshopper.Parameters;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rasm.Storage.Files;
using Xunit;

namespace Rasm.Grasshopper.Tests.Parameters;

// --- [FIXTURES] ------------------------------------------------------------------------

internal sealed class SequenceType : IDefined<TypeDefinition> {
    public static TypeDefinition Definition { get; } = new TypeDefinition<SequenceNumber>(new(0x127db764, 0xce60, 0x40a9, 0xb3, 0xb7, 0xb4, 0xc7, 0x01, 0x28, 0x26, 0xe3));
}

internal sealed class VersionType : IDefined<TypeDefinition> {
    public static TypeDefinition Definition { get; } = new TypeDefinition<OutputVersion>(new(0x042e9735, 0xba86, 0x4335, 0xb1, 0xb8, 0x67, 0x3e, 0xae, 0x3b, 0x4d, 0x8e));
}

// --- [TESTS] ---------------------------------------------------------------------------

[Collection(typeof(Grasshopper2PlugIn))]
public sealed class DataTypesAndMetaTests {
    private sealed record Sample(Guid Piece, float Weight, long Order, decimal Price);

    private sealed record Crack(double Width);

    private sealed record Fissure(double Width, double Depth);

    private static readonly StoredForm<double> s_first = StoredForm.Of<double>();
    private static readonly StoredForm<Crack> s_second = s_first.Then(static width => Fin.Succ(new Crack(width)));
    private static readonly StoredForm<Fissure> s_third = s_second.Then(static crack => Fin.Succ(new Fissure(crack.Width, crack.Width * 10)));

    private sealed record Cut([property: System.ComponentModel.DataAnnotations.Display(Name = "Piece.Mark")] string Mark, Option<int> Revision);

    // --- [DATA_TYPES]

    [Fact]
    public Task AnIntegerKeyRoundsAtHalfStepsAndRejectsBothEndsOutsideItsDomain()
        => RhinoHost.RunAsync(IO.lift(static () => {
            Gen.Int[0, int.MaxValue - 1].Sample(static lower => {
                double middle = lower + 0.5;
                Assert.True(ConversionServer.ConvertTQ(double.BitDecrement(middle), out SequenceNumber below));
                Assert.True(ConversionServer.ConvertTQ(middle, out SequenceNumber tie));
                Assert.Equal((lower, lower + 1), ((int)below, (int)tie));
            });
            Assert.False(ConversionServer.ConvertTQ<double, SequenceNumber>(-0.5, out _));
            Assert.False(ConversionServer.ConvertTQ<double, SequenceNumber>(int.MaxValue + 0.5, out _));
        }));

    [Fact]
    public Task AVersionKeyMustBeReadableByGrasshopperAndRejectAnInvalidStoredValue()
        => RhinoHost.RunAsync(IO.lift(static () => OutputVersion.From(37)).Bind(static saved => IO.lift(() => {
            ITypeAssistant<OutputVersion> assistant = Assert.IsType<ITypeAssistant<OutputVersion>>(TypeAssistantServer.Find<OutputVersion>(), exactMatch: false);
            Node archive = Node.Create(nameof(OutputVersion));
            Assert.True(assistant.Write(archive, "Saved", saved));
            archive.Integer32("External", 41);
            archive.Integer32("Invalid", 0);
            GrasshopperIO.IReader read = GrasshopperIO.IO.ReadNodeFromByteArray(GrasshopperIO.IO.WriteNodeToByteArray(archive, pathHint: null), pathHint: null);
            Assert.Equal(37, read.Integer32("Saved"));
            Assert.True(assistant.Read(read, "External", out OutputVersion restored));
            Assert.Equal(41, (int)restored);
            Assert.False(assistant.Read(read, "Invalid", out _));
            Assert.False(assistant.Read(read, "Missing", out _));
        })).OnMainThread);

    [Fact]
    public Task AMapArchiveRoundTripsDistinctKeysWithEqualValues()
        => RhinoHost.RunAsync(
            from archive in IO.lift(static () => Node.Create("Schedule"))
            let quantities = ImmutableDictionary<string, int>.Empty.Add("Upper", 7).Add("Lower", 7)
            let form = StoredForm.Of<ImmutableDictionary<string, int>>()
            from written in IO.lift(form.Write(archive, "Cuts", quantities))
            let reopened = GrasshopperIO.IO.ReadNodeFromByteArray(GrasshopperIO.IO.WriteNodeToByteArray(archive, pathHint: null), pathHint: null)
            from restored in IO.lift(form.Read(reopened, "Cuts"))
            from observed in IO.lift(() => {
                Assert.Equal(2, reopened.FindReader("Cuts")?.Integer32("Count"));
                Assert.Equal(quantities.OrderBy(static pair => pair.Key, StringComparer.Ordinal), restored.OrderBy(static pair => pair.Key, StringComparer.Ordinal));
            })
            select unit);

    [Fact]
    public Task ArchivedChoicesAndCasesUseTheirIdentifiersIndependentlyOfDisplayNames()
        => RhinoHost.RunAsync(
            from archive in IO.lift(static () => Node.Create("Options"))
            let access = StoredForm.Of<AccessVariability>()
            let extent = StoredForm.Of<BendExtent>()
            from choice in IO.lift(access.Write(archive, "Access", AccessVariability.ItemsAndTwigs))
            from angle in IO.lift(extent.Write(archive, "Extent", new BendExtent.Angle(0.25)))
            from external in IO.lift(() => archive.String("External", nameof(AccessVariability.TwigsAndTrees)))
            let read = GrasshopperIO.IO.ReadNodeFromByteArray(GrasshopperIO.IO.WriteNodeToByteArray(archive, pathHint: null), pathHint: null)
            from restoredAccess in IO.lift(access.Read(read, "External"))
            from restoredExtent in IO.lift(extent.Read(read, "Extent"))
            from observed in IO.lift(() => {
                Assert.Equal(nameof(AccessVariability.ItemsAndTwigs), read.String("Access"));
                Assert.Equal(AccessVariability.TwigsAndTrees, restoredAccess);
                Assert.Equal(nameof(BendExtent.Angle), read.FindReader("Extent")?.String("Case"));
                Assert.Equal(new BendExtent.Angle(0.25), restoredExtent);
            })
            select unit);

    [Fact]
    public Task ARecordStoresMembersGrasshopperHasNoAssistantToWrite()
        => RhinoHost.RunAsync(
            from archive in IO.lift(static () => Node.Create("Wall"))
            let sample = new Sample(new(0x2f6e4a10, 0x91c3, 0x4d57, 0x8a, 0x02, 0x7e, 0x5b, 0xc9, 0x34, 0xd6, 0xf8), 1.5f, long.MaxValue, 0.1m)
            from written in IO.lift(StoredForm.Of<Sample>().Write(archive, "Sample", sample))
            from restored in IO.lift(() => StoredForm.Of<Sample>().Read(Reopened(archive), "Sample"))
            from observed in IO.lift(() => Assert.Equal(sample, restored))
            select unit);

    private static GrasshopperIO.IReader Reopened(Node archive)
        => GrasshopperIO.IO.ReadNodeFromByteArray(GrasshopperIO.IO.WriteNodeToByteArray(archive, pathHint: null), pathHint: null);

    [Fact]
    public Task ValuesWrittenByEachEarlierVersionReadThroughEveryLaterStep()
        => RhinoHost.RunAsync(
            from archive in IO.lift(static () => Node.Create("Wall"))
            from first in IO.lift(s_first.Write(archive, "First", 2))
            from second in IO.lift(s_second.Write(archive, "Second", new Crack(3)))
            from third in IO.lift(s_third.Write(archive, "Third", new Fissure(4, 5)))
            let read = Reopened(archive)
            from widths in IO.lift(() => Seq("First", "Second", "Third").Traverse(name => s_third.Read(read, name)).As())
            from observed in IO.lift(() => {
                Assert.Equal(2, read.Number64("First"));
                Assert.Equal([new Fissure(2, 20), new Fissure(3, 30), new Fissure(4, 5)], widths);
            })
            select unit);

    [Fact]
    public Task AnOlderPlugInWritesBackEveryPartOfAValueFromANewerOne()
        => RhinoHost.RunAsync(
            from newer in IO.lift(static () => Node.Create("Wall"))
            from written in IO.lift(s_third.Write(newer, "Crack", new Fissure(4, 5)))
            from opened in IO.lift(() => s_second.Read(Reopened(newer), "Crack"))
            let older = Node.Create("Wall")
            from kept in IO.lift(s_second.Write(older, "Moved", opened))
            from restored in IO.lift(() => s_third.Read(Reopened(older), "Moved"))
            from observed in IO.lift(() => {
                Assert.Equal(new Crack(4), opened);
                Assert.Equal(new Fissure(4, 5), restored);
                Assert.Equal(3, Assert.IsType<Rasm.Storage.Documents.Envelope<Crack, StoredValue>.Newer>(s_second.Open(newer, "Crack").ThrowIfFail()).Raw.Version);
            })
            select unit);

    public static TheoryData<Action<GrasshopperIO.IWriter>, RhinoReason, object> BrokenSequences
        => new() {
            { static row => row.Integer32(new GrasshopperIO.Name("Item", 0), 37), RhinoReason.Missing, (new GrasshopperIO.Name("Count"), DataType.Integer32) },
            { static row => row.String("Count", "2"), RhinoReason.Unreadable, (new GrasshopperIO.Name("Count"), DataType.Integer32) },
            { static row => row.Integer32("Count", -1), RhinoReason.OutOfRange, (new GrasshopperIO.Name("Cuts"), -1) },
            { static row => {
                row.Integer32("Count", 2);
                row.Integer32(new GrasshopperIO.Name("Item", 1), 37);
            }, RhinoReason.Missing, new GrasshopperIO.Name("Item", 0) },
        };

    [Theory]
    [MemberData(nameof(BrokenSequences), DisableDiscoveryEnumeration = true)]
    public Task AnInvalidCountOrAbsentChildCannotSilentlyShortenASequence(Action<GrasshopperIO.IWriter> write, RhinoReason reason, object subject)
        => RhinoHost.RunAsync(IO.lift(() => {
            GrasshopperIO.IWriter root = Node.Create("Schedule");
            write(root.CreateWriter("Cuts"));
            GrasshopperIO.IReader reopened = GrasshopperIO.IO.ReadNodeFromByteArray(GrasshopperIO.IO.WriteNodeToByteArray(root, pathHint: null), pathHint: null);
            Assert.Equal(subject, Expect.FailedReason(StoredForm.Of<Seq<int>>().Read(reopened, "Cuts"), reason).Subject);
        }));

    // --- [TREES]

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
