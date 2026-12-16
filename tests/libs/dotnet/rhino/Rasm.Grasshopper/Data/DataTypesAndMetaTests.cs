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
        (Option<TypeDefinition> declared, Seq<(bool Converted, int Value)> rounded, bool overflow) = await RhinoHost.RunAsync(IO.lift(static () => (
            TypeDefinition.Declared(typeof(SequenceNumber)),
            Seq(0.49, 0.5, 1.5, int.MaxValue - 0.49)
                .Map(static value => (ConversionServer.ConvertTQ(value, out SequenceNumber number), number is null ? -1 : (int)number)).Strict(),
            ConversionServer.ConvertTQ<double, SequenceNumber>(int.MaxValue + 0.5, out _))));
        Assert.Equal(Some(SequenceType.Definition), declared);
        Assert.Equal(Seq((true, 0), (true, 1), (true, 2), (true, int.MaxValue)), rounded);
        Assert.False(overflow);
    }

    // --- [PERSISTENCE]

    [Fact]
    public async Task VersionAssistantRestoresAnArchivedKeyAndRejectsZeroAndMissingKeys()
        => await RhinoHost.RunAsync(IO.lift(static () => {
            Assert.Equal(Some(VersionType.Definition), TypeDefinition.Declared(typeof(OutputVersion)));
            ITypeAssistant<OutputVersion> assistant = Assert.IsType<ITypeAssistant<OutputVersion>>(TypeAssistantServer.Find<OutputVersion>(), exactMatch: false);
            Node archive = Node.Create(nameof(OutputVersion));
            Assert.True(assistant.Write(archive, "Version", OutputVersion.From(37).ThrowIfFail()));
            archive.Integer32("Invalid", 0);
            GrasshopperIO.IReader read = GrasshopperIO.IO.ReadNodeFromByteArray(GrasshopperIO.IO.WriteNodeToByteArray(archive, pathHint: null), pathHint: null);
            Assert.Equal(37, read.Integer32("Version"));
            Assert.True(assistant.Read(read, "Version", out OutputVersion restored));
            Assert.Equal(37, (int)restored);
            Assert.False(assistant.Read(read, "Invalid", out _));
            Assert.False(assistant.Read(read, "Missing", out _));
        }).OnMainThread);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal sealed class SequenceType : IDefined<TypeDefinition> {
    public static TypeDefinition Definition { get; } = new TypeDefinition<SequenceNumber>(new(0x127db764, 0xce60, 0x40a9, 0xb3, 0xb7, 0xb4, 0xc7, 0x01, 0x28, 0x26, 0xe3));
}

internal sealed class VersionType : IDefined<TypeDefinition> {
    public static TypeDefinition Definition { get; } = new TypeDefinition<OutputVersion>(new(0x042e9735, 0xba86, 0x4335, 0xb1, 0xb8, 0x67, 0x3e, 0xae, 0x3b, 0x4d, 0x8e));
}
