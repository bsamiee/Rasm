using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Types.Assistant;
using Grasshopper2.Types.Conversion;
using GrasshopperIO.DataBase;
using Rasm.Grasshopper.Data;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Document.Files;
using Xunit;

namespace Rasm.Grasshopper.Tests.Data;

// --- [OPERATIONS] ----------------------------------------------------------------------

[Collection(typeof(Grasshopper2PlugIn))]
public sealed class DataTypesAndMetaTests {

    // --- [METADATA]

    [Fact]
    public async Task WritingOneMetaEntryReplacesOnlyThatEntryAndReadsOnlyTheRequestedType() {
        (Option<int> prior, Option<int> updatedCount, Option<string> updatedLabel, Option<string> wrongType) = await RhinoHost.RunAsync(IO.lift(static () => {
            MetaName countKey = MetaName.Create("Count");
            MetaName labelKey = MetaName.Create("Label");
            MetaData initial = countKey.Write(new MetaData(), 7).Bind(one => labelKey.Write(one, "joint")).ThrowIfFail();
            MetaData updated = countKey.Write(initial, 19).ThrowIfFail();
            return (countKey.Read<int>(initial), countKey.Read<int>(updated), labelKey.Read<string>(updated), countKey.Read<string>(updated));
        }));
        Assert.Equal(Some(7), prior);
        Assert.Equal(Some(19), updatedCount);
        Assert.Equal(Some("joint"), updatedLabel);
        Assert.True(wrongType.IsNone);
    }

    // --- [TREES]

    [Fact]
    public async Task MatchingTreeRetainsTheSelectedPathAndOnlyTheSelectedItem() {
        (int count, Seq<int> items, string path) = await RhinoHost.RunAsync(IO.lift(static () => {
            Tree<int> tree = Garden.TreeFromArrays([[3, 5, 7], [11, 13, 17], [19, 23, 29]]);
            Tree<int> matched = tree.Matching("{1}[2]").ThrowIfFail();
            return (matched.PathCount, toSeq(matched.AllItems).Strict(), matched.Paths.First.ToString());
        }));
        Assert.Equal(1, count);
        Assert.Equal(Seq(17), items);
        Assert.Equal("{1}", path);
    }

    [Fact]
    public async Task InvalidSiteRuleReportsUnreadableRatherThanReturningAnEmptyTree() {
        Fin<Tree<int>> result = await RhinoHost.RunAsync(IO.lift(static () => Fin.Succ(Garden.TreeFromList([2, 7, 11]).Matching("{[?"))));
        Fault<RhinoReason> error = result.RequireFailure().Single<Fault<RhinoReason>>();
        Assert.Equal(RhinoReason.Unreadable, error.Reason);
        Assert.Equal("{[?", error.Subject);
    }

    // --- [CONVERSIONS]

    [Fact]
    public async Task IntegerKeyConversionRoundsHalfAwayFromZeroAndRejectsOverflow() {
        await RhinoHost.RunAsync(DataTypes.Number<SequenceNumber, int, Fault<RhinoReason>>());
        (Seq<(bool Converted, int Value)> rounded, bool overflow) = await RhinoHost.RunAsync(IO.lift(static () => (
            Seq(0.49, 0.5, 1.5, int.MaxValue - 0.49)
                .Map(static value => (ConversionServer.ConvertTQ(value, out SequenceNumber number), number is null ? -1 : (int)number)).Strict(),
            ConversionServer.ConvertTQ<double, SequenceNumber>(int.MaxValue + 0.5, out _))));
        Assert.Equal(Seq((true, 0), (true, 1), (true, 2), (true, int.MaxValue)), rounded);
        Assert.False(overflow);
    }

    // --- [PERSISTENCE]

    [Fact]
    public async Task VersionAssistantRestoresAnArchivedKeyAndRejectsZeroAndMissingKeys() => await RhinoHost.RunAsync((DataTypes.Value<OutputVersion, int, Fault<RhinoReason>>() >> IO.lift(static () => {
        ITypeAssistant<OutputVersion>? assistant = TypeAssistantServer.Find<OutputVersion>();
        Assert.NotNull(assistant);
        Node archive = Node.Create(nameof(OutputVersion));
        Assert.True(assistant.Write(archive, "Version", OutputVersion.Validated(37).ThrowIfFail()));
        archive.Integer32("Invalid", 0);
        GrasshopperIO.IReader read = GrasshopperIO.IO.ReadNodeFromByteArray(GrasshopperIO.IO.WriteNodeToByteArray(archive, pathHint: null), pathHint: null);
        Assert.Equal(37, read.Integer32("Version"));
        Assert.True(assistant.Read(read, "Version", out OutputVersion restored));
        Assert.Equal(37, (int)restored);
        Assert.False(assistant.Read(read, "Invalid", out _));
        Assert.False(assistant.Read(read, "Missing", out _));
    })).OnUiThread());
}
