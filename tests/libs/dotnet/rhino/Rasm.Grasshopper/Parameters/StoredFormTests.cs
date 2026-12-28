using Grasshopper2.Parameters;
using Grasshopper2.Types.Assistant;
using GrasshopperIO.DataBase;
using Rasm.Grasshopper.Parameters;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling.Deformation;
using Rasm.Storage.Files;
using Xunit;

namespace Rasm.Grasshopper.Tests.Parameters;

// --- [FIXTURES] ------------------------------------------------------------------------

internal sealed class VersionType : IDefined<TypeDefinition> {
    public static TypeDefinition Definition { get; } = new TypeDefinition<OutputVersion>(new(0x042e9735, 0xba86, 0x4335, 0xb1, 0xb8, 0x67, 0x3e, 0xae, 0x3b, 0x4d, 0x8e));
}

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class StoredFormTests {
    private sealed record Sample(Guid Piece, float Weight, long Order, decimal Price, AccessVariability Access, BendExtent Extent);

    private sealed record Crack(double Width);

    private sealed record Fissure(double Width, double Depth);

    private static readonly StoredForm<double> s_first = StoredForm.Of<double>();
    private static readonly StoredForm<Crack> s_second = s_first.Then(static width => Fin.Succ(new Crack(width)));
    private static readonly StoredForm<Fissure> s_third = s_second.Then(static crack => Fin.Succ(new Fissure(crack.Width, crack.Width * 10)));

    private static GrasshopperIO.IReader Reopened(Node archive)
        => GrasshopperIO.IO.ReadNodeFromByteArray(GrasshopperIO.IO.WriteNodeToByteArray(archive, pathHint: null), pathHint: null);

    // --- [CONTENT]

    [Fact]
    public Task ARecordStoresEachMemberUnderItsNameAndEachChoiceByItsIdentifier()
        => RhinoHost.RunAsync(
            from archive in IO.lift(static () => Node.Create("Wall"))
            let sample = new Sample(new(0x2f6e4a10, 0x91c3, 0x4d57, 0x8a, 0x02, 0x7e, 0x5b, 0xc9, 0x34, 0xd6, 0xf8), 1.5f, long.MaxValue, 0.1m,
                AccessVariability.ItemsAndTwigs, new BendExtent.Angle(0.25))
            let cuts = ImmutableDictionary<string, int>.Empty.Add("Upper", 7).Add("Lower", 7)
            let schedule = StoredForm.Of<ImmutableDictionary<string, int>>()
            from written in IO.lift(StoredForm.Of<Sample>().Write(archive, "Sample", sample))
            from listed in IO.lift(schedule.Write(archive, "Cuts", cuts))
            let read = Reopened(archive)
            from restored in IO.lift(() => StoredForm.Of<Sample>().Read(read, "Sample"))
            from relisted in IO.lift(() => schedule.Read(read, "Cuts"))
            from observed in IO.lift(() => {
                Assert.Equal(sample, restored);
                Assert.Equal(cuts.OrderBy(static pair => pair.Key, StringComparer.Ordinal), relisted.OrderBy(static pair => pair.Key, StringComparer.Ordinal));
                GrasshopperIO.IReader? node = read.FindReader("Sample");
                Assert.Equal((nameof(AccessVariability.ItemsAndTwigs), nameof(BendExtent.Angle)), (node?.String("Access"), node?.FindReader("Extent")?.String("Case")));
            })
            select unit);

    [Fact]
    public Task AKeyedValueIsTheNumberGrasshopperStoresAndOneOutsideItsRangeIsRefused()
        => RhinoHost.RunAsync(IO.lift(static () => {
            ITypeAssistant<OutputVersion> assistant = TypeAssistantServer.Find<OutputVersion>();
            Node archive = Node.Create(nameof(OutputVersion));
            Assert.True(assistant.Write(archive, "Saved", OutputVersion.From(37).ThrowIfFail()));
            archive.Integer32("External", 41);
            archive.Integer32("Invalid", 0);
            GrasshopperIO.IReader read = Reopened(archive);
            Assert.Equal(37, read.Integer32("Saved"));
            Assert.True(assistant.Read(read, "External", out OutputVersion restored));
            Assert.Equal(41, (int)restored);
            Assert.All(["Invalid", "Missing"], name => Assert.False(assistant.Read(read, name, out _)));
        }).OnMainThread);

    // --- [VERSIONS]

    [Fact]
    public Task ValuesWrittenByEachEarlierVersionReadThroughEveryLaterStep()
        => RhinoHost.RunAsync(
            from archive in IO.lift(static () => Node.Create("Wall"))
            from first in IO.lift(s_first.Write(archive, "First", 2))
            from second in IO.lift(s_second.Write(archive, "Second", new Crack(3)))
            from third in IO.lift(s_third.Write(archive, "Third", new Fissure(4, 5)))
            let read = Reopened(archive)
            from cracks in IO.lift(() => Seq("First", "Second", "Third").Traverse(name => s_third.Read(read, name)).As())
            from observed in IO.lift(() => {
                Assert.Equal(2, read.Number64("First"));
                Assert.Equal([new Fissure(2, 20), new Fissure(3, 30), new Fissure(4, 5)], cracks);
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
            from observed in IO.lift(() => Assert.Equal((new Crack(4), new Fissure(4, 5)), (opened, restored)))
            select unit);

    // --- [DAMAGE]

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
            Node root = Node.Create("Schedule");
            write(((GrasshopperIO.IWriter)root).CreateWriter("Cuts"));
            Assert.Equal(subject, Expect.FailedReason(StoredForm.Of<Seq<int>>().Read(Reopened(root), "Cuts"), reason).Subject);
        }));
}
