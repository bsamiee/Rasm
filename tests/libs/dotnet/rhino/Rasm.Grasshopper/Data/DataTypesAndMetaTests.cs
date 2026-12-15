using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Types.Assistant;
using Grasshopper2.Types.Conversion;
using GrasshopperIO.DataBase;
using Rasm.Data.Files;
using Rasm.Grasshopper.Data;
using Rasm.Grasshopper.Types;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Xunit;

namespace Rasm.Grasshopper.Tests.Data;

// --- [OPERATIONS] ----------------------------------------------------------------------

[Collection(typeof(Grasshopper2PlugIn))]
public sealed class DataTypesAndMetaTests {

    // --- [METADATA]

    [Fact]
    public async Task WritingOneMetaEntryReplacesOnlyThatEntryAndReadsOnlyTheRequestedType() {
        (Option<int> prior, Option<int> updatedCount, Option<string> updatedLabel, Option<string> wrongType) = await RhinoHost.RunAsync(IO.lift(static () => {
            MetaField<int> count = new("Count");
            MetaField<string> label = new("Label");
            MetaData initial = count.Write(new MetaData(), 7).Bind(one => label.Write(one, "joint")).ThrowIfFail();
            MetaData updated = count.Write(initial, 19).ThrowIfFail();
            return (count.Read(initial), count.Read(updated), label.Read(updated), new MetaField<string>("Count").Read(updated));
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
        await RhinoHost.RunAsync(SequenceType.Definition.Registered(typeof(SequenceType)));
        (Seq<(bool Converted, int Value)> rounded, bool overflow) = await RhinoHost.RunAsync(IO.lift(static () => (
            Seq(0.49, 0.5, 1.5, int.MaxValue - 0.49)
                .Map(static value => (ConversionServer.ConvertTQ(value, out SequenceNumber number), number is null ? -1 : (int)number)).Strict(),
            ConversionServer.ConvertTQ<double, SequenceNumber>(int.MaxValue + 0.5, out _))));
        Assert.Equal(Seq((true, 0), (true, 1), (true, 2), (true, int.MaxValue)), rounded);
        Assert.False(overflow);
    }

    // --- [PERSISTENCE]

    [Fact]
    public async Task VersionAssistantRestoresAnArchivedKeyAndRejectsZeroAndMissingKeys() => await RhinoHost.RunAsync((VersionType.Definition.Registered(typeof(VersionType)) >> IO.lift(static () => {
        ITypeAssistant<OutputVersion>? assistant = TypeAssistantServer.Find<OutputVersion>();
        Assert.NotNull(assistant);
        Node archive = Node.Create(nameof(OutputVersion));
        Assert.True(assistant.Write(archive, "Version", OutputVersion.From(37).ThrowIfFail()));
        archive.Integer32("Invalid", 0);
        GrasshopperIO.IReader read = GrasshopperIO.IO.ReadNodeFromByteArray(GrasshopperIO.IO.WriteNodeToByteArray(archive, pathHint: null), pathHint: null);
        Assert.Equal(37, read.Integer32("Version"));
        Assert.True(assistant.Read(read, "Version", out OutputVersion restored));
        Assert.Equal(37, (int)restored);
        Assert.False(assistant.Read(read, "Invalid", out _));
        Assert.False(assistant.Read(read, "Missing", out _));
    })).As().OnMainThread);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

file sealed class SequenceType : IDefined<TypeDefinition> {
    public static TypeDefinition Definition { get; } = new TypeDefinition<SequenceNumber>(new("127db764-ce60-40a9-b3b7-b4c7012826e3"));
}

file sealed class VersionType : IDefined<TypeDefinition> {
    public static TypeDefinition Definition { get; } = new TypeDefinition<OutputVersion>(new("042e9735-ba86-4335-b1b8-673eae3b4d8e"));
}
