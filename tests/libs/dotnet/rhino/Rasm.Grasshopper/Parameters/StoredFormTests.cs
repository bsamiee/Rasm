using Grasshopper2.Data;
using Grasshopper2.Parameters;
using Grasshopper2.Types.Assistant;
using Grasshopper2.UI;
using GrasshopperIO.DataBase;
using Rasm.Grasshopper.Parameters;
using Rasm.Grasshopper.Tests.Components;
using Rasm.RhinoCommon;
using Rasm.Storage.Files;
using Xunit;

namespace Rasm.Grasshopper.Tests.Parameters;

// --- [FIXTURES] ------------------------------------------------------------------------

internal sealed class VersionType : IDefined<TypeDefinition> {
    public static TypeDefinition Definition { get; } = new TypeDefinition<OutputVersion>(new(0x042e9735, 0xba86, 0x4335, 0xb1, 0xb8, 0x67, 0x3e, 0xae, 0x3b, 0x4d, 0x8e));
}

internal readonly record struct Joint(double Width);

internal sealed class JointType : IDefined<TypeDefinition> {
    public static TypeDefinition Definition { get; } = new TypeDefinition<Joint>(new(0x7b1f3e64, 0x2d85, 0x4c0a, 0x96, 0xe1, 0x58, 0xa3, 0x0d, 0xf7, 0x42, 0xb9));
}

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class StoredFormTests {
    private sealed record Sample(Guid Piece, float Weight, long Order, decimal Price);

    private sealed record Crack(double Width);

    private sealed record Fissure(double Width, double Depth);

    private readonly record struct DeepJoint(double Width, double Depth);

    private static GrasshopperIO.IReader Reopened(Node archive)
        => GrasshopperIO.IO.ReadNodeFromByteArray(GrasshopperIO.IO.WriteNodeToByteArray(archive, pathHint: null), pathHint: null);

    // --- [CONTENT]

    [Fact]
    public Task AVersionKeyMustBeReadableByGrasshopperAndRejectAnInvalidStoredValue()
        => RhinoHost.RunAsync(IO.lift(static () => {
            ITypeAssistant<OutputVersion> assistant = Assert.IsType<ITypeAssistant<OutputVersion>>(TypeAssistantServer.Find<OutputVersion>(), exactMatch: false);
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

    [Fact]
    public Task AMapArchiveRoundTripsDistinctKeysWithEqualValues()
        => RhinoHost.RunAsync(
            from archive in IO.lift(static () => Node.Create("Schedule"))
            let quantities = ImmutableDictionary<string, int>.Empty.Add("Upper", 7).Add("Lower", 7)
            let form = StoredForm.Of<ImmutableDictionary<string, int>>()
            from written in IO.lift(form.Write(archive, "Cuts", quantities))
            let reopened = Reopened(archive)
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
            let extent = StoredForm.Of<Swing>()
            from choice in IO.lift(access.Write(archive, "Access", AccessVariability.ItemsAndTwigs))
            from angle in IO.lift(extent.Write(archive, "Extent", new Swing.Angle(0.25)))
            from external in IO.lift(() => archive.String("External", nameof(AccessVariability.TwigsAndTrees)))
            let read = Reopened(archive)
            from restoredAccess in IO.lift(access.Read(read, "External"))
            from restoredExtent in IO.lift(extent.Read(read, "Extent"))
            from observed in IO.lift(() => {
                Assert.Equal((nameof(AccessVariability.ItemsAndTwigs), nameof(Swing.Angle)), (read.String("Access"), read.FindReader("Extent")?.String("Case")));
                Assert.Equal(AccessVariability.TwigsAndTrees, restoredAccess);
                Assert.Equal(new Swing.Angle(0.25), restoredExtent);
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

    [Fact]
    public Task AnOlderPlugInWritesBackEveryPartOfAValueFromANewerOne()
        => RhinoHost.RunAsync(
            from newer in IO.lift(static () => Node.Create("Wall"))
            let form = StoredForm.Of<Crack>()
            let next = form.Then(static crack => Fin.Succ(new Fissure(crack.Width, crack.Width * 10)))
            from written in IO.lift(next.Write(newer, "Crack", new Fissure(4, 5)))
            from opened in IO.lift(() => form.Read(Reopened(newer), "Crack"))
            let older = Node.Create("Wall")
            from kept in IO.lift(form.Write(older, "Moved", opened))
            from restored in IO.lift(() => next.Read(Reopened(older), "Moved"))
            from observed in IO.lift(() => Assert.Equal((new Crack(4), new Fissure(4, 5)), (opened, restored)))
            select unit);

    [Fact]
    public Task AParameterWritesBackStructsAndUnreadableValuesOfANewerPlugInBesideTheOneItsUserEdited()
        => RhinoHost.RunAsync(IO.lift(static () => {
            static Node Leaves(Node archive) => Assert.Single(Assert.IsType<Node>(archive.FindNode(nameof(IParameter<>.PersistentData))).Nodes, static node => node.Name.IsIndexed);

            StoredForm<DeepJoint> newer = StoredForm.Of<Joint>().Then(static joint => Fin.Succ(new DeepJoint(joint.Width, 0)));
            AbstractParameter parameter = Assert.Single(TypeDefinition.Assistant<Joint>().ToSeq()).Parameter(new Nomen(nameof(Joint), ""), Access.Item).ThrowIfFail();
            parameter.PersistentDataWeak = Garden.TreeFromList([new Joint(4), new Joint(4), new Joint(4)]);
            Node archive = Node.Create();
            parameter.Store(archive);
            Assert.All(Enumerable.Range(0, 3), index => {
                Node leaves = Leaves(archive);
                GrasshopperIO.Name leaf = new("ι", index);
                leaves.RemoveNode(leaf);
                _ = index < 2 ? newer.Write(leaves, leaf, new DeepJoint(4, 5 + index)).ThrowIfFail() : fun(() => leaves.String(leaf, "Dovetail"))();
            });

            IParameter<Joint> older = Assert.IsType<IParameter<Joint>>(Activator.CreateInstance(parameter.GetType(), archive), exactMatch: false);
            Assert.Equal([new Joint(4), new Joint(4)], older.PersistentData.NonNullItems);
            older.PersistentData = older.PersistentData.WithSite(new Site(Grasshopper2.Data.Path.Zero, 0), Garden.Pear(new Joint(9)));
            Node saved = Node.Create();
            older.Store(saved);
            Assert.Equal([new DeepJoint(9, 0), new DeepJoint(4, 6)], Seq(0, 1).Map(index => newer.Read(Leaves(saved), new("ι", index)).ThrowIfFail()));
            Assert.Equal("Dovetail", Leaves(saved).String(new("ι", 2)));
        }).OnMainThread);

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
