using System.ComponentModel;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Eto.Drawing;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Grasshopper2.Types.Conversion;
using Grasshopper2.UI.Icon;
using GrasshopperIO.DataBase;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Parameters;
using Rasm.Grasshopper.Solutions;
using Rasm.Grasshopper.Tests.Components;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Storage.Files;
using Xunit;

namespace Rasm.Grasshopper.Tests.Parameters;

// --- [FIXTURES] ------------------------------------------------------------------------

internal closed record Wear {
    [Description("The same wear everywhere.")]
    public sealed record Even(double Share) : Wear;

    [Description("Wears beside the curve.")]
    public sealed record Beside(Curve Path, double Reach = 0.1) : Wear;

    [Description("Wears around all of the points.")]
    public sealed record Around(Seq<Point3d> Points) : Wear;

    [Description("Reads the picture in this file.")]
    public sealed record Pictured(FilePath Image) : Wear;

    [Description("Wears along the edges.")]
    public sealed record Edged(Brep Body) : Wear;

    public Interval Depth { get; init; } = new(0, 1);
}

internal sealed class WearType : IDefined<TypeDefinition> {
    internal static ParameterSetting<Wear, Interval> Depth { get; } = new(
        Port.Panel<Interval>(nameof(Wear.Depth), new(0, 1)), StandardIcons.LetterDisc(nameof(Wear.Depth)), static (wear, depth) => wear with { Depth = depth });

    public static TypeDefinition Definition { get; } = new TypeDefinition<Wear>(new(0x5e0b7f52, 0x3c1d, 0x4a6e, 0x9d, 0x27, 0x61, 0xb8, 0x0f, 0xc4, 0x93, 0x1a)) {
        Conversions = [
            new Conversion<Mesh, Wear>(Merit.Fair, "Wears where the vertices are painted dark.", static mesh => mesh.VertexColors.Count is 0
                ? Fault.Of(RhinoReason.Missing, nameof(Mesh.VertexColors)) : new Wear.Even(1 - mesh.VertexColors.Average(static color => (double)color.GetBrightness()))),
        ],
        Parameter = static parameter => parameter with { Settings = [Depth] },
    };
}

internal sealed class Weathering : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x0c4e8d61, 0x7f25, 0x4b93, 0xa8, 0x1e, 0x35, 0xd2, 0x96, 0x7b, 0x40, 0xef),
        static ([Description("Where the wall has worn.")] Wear wear) => (Low: wear.Depth.T0, High: wear.Depth.T1, Kind: wear.GetType().Name)) {
        Ports = static ports => ports.With<Wear>(Side.Input, "wear", static port => port with { Settings = [WearType.Depth.At(new Interval(0, 0.004))] }),
    };
}

internal sealed class FormerWeathering : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0xd17a35b8, 0x94c6, 0x4f02, 0x8b, 0x5d, 0xe9, 0x4c, 0x28, 0x71, 0xa6, 0x03),
        static (double wear) => (Low: 0d, High: wear, Kind: nameof(FormerWeathering)));
}

// --- [TESTS] ---------------------------------------------------------------------------

[Collection(typeof(Grasshopper2PlugIn))]
public sealed class ConversionTests {
    private static readonly Point3d s_corner = new(3, 0, 0);
    private static readonly Point3d s_top = new(3, 4, 0);

    private static IO<IParameter<Wear>> Socket
        => Definition.With<Weathering>().Map(static graph => Assert.IsType<IParameter<Wear>>(graph.Component.Parameters.Input(0), exactMatch: false));

    private static Wear Taken(IParameter<Wear> socket, ITree source) {
        socket.PersistentDataWeak = source;
        return Assert.Single(socket.PersistentData.NonNullItems);
    }

    [Fact]
    public Task OneSocketTurnsEachKindOfInputIntoTheCaseThatTakesIt()
        => RhinoHost.RunAsync(Socket.Bind(static socket => IO.lift(() => {
            FilePath image = FilePath.From(System.IO.Path.Join(System.IO.Path.GetTempPath(), "wear.png")).ThrowIfFail();
            Assert.Equal(new Wear.Even(0.25), Taken(socket, Garden.TreeFromList([0.25])));
            Assert.Equal(new Wear.Even(3), Taken(socket, Garden.TreeFromList([3])));
            Assert.Equal(5d, Assert.IsType<Wear.Beside>(Taken(socket, Garden.TreeFromList([new Line(Point3d.Origin, s_top)]))).Path.GetLength(), ModelGrid.Model.Absolute);
            Assert.Equal(12, Assert.IsType<Wear.Edged>(Taken(socket, Garden.TreeFromList([new Box(Plane.WorldXY, new(0, 1), new(0, 2), new(0, 3))]))).Body.Edges.Count);
            Assert.Equal(image, Assert.IsType<Wear.Pictured>(Taken(socket, Garden.TreeFromList([image.To()]))).Image);
        })).Bracket().OnMainThread);

    [Fact]
    public Task EachBranchOfPointsBecomesOneValueAndKeepsWhatItsPointsHaveInCommon()
        => RhinoHost.RunAsync(Socket.Bind(static socket => IO.lift(() => {
            socket.PersistentDataWeak = Garden.TreeFromArrays([[Point3d.Origin, s_corner, s_top], [s_top]],
                [[new(("Face", 2), ("Order", 0)), new(("Face", 2), ("Order", 1)), new(("Face", 2), ("Order", 2))], [MetaData.Empty]], [[false, true, false], [false]]);
            Assert.Equal([1, 1], socket.PersistentData.AllTwigs.Select(static twig => twig.LeafCount));
            Pear<Wear> first = socket.PersistentData.NonNullPears.First();
            Assert.Equal([Point3d.Origin, s_top], Assert.IsType<Wear.Around>(first.Item).Points);
            Assert.True(first.Meta.Get("Face", out int face));
            Assert.Equal(2, face);
            Assert.False(first.Meta.ContainsName("Order"));
        })).Bracket().OnMainThread);

    [Fact]
    public Task PointsBesideANumberInOneBranchStillBecomeOneValue()
        => RhinoHost.RunAsync(Socket.Bind(static socket => IO.lift(() => {
            socket.PersistentDataWeak = Garden.ITreeFromIPears([Garden.IPear(Point3d.Origin), Garden.IPear(0.5), Garden.IPear(s_corner)]);
            Assert.Equal([nameof(Wear.Around), nameof(Wear.Even)], socket.PersistentData.NonNullItems.Select(static wear => wear.GetType().Name));
            Assert.Equal([Point3d.Origin, s_corner], Assert.IsType<Wear.Around>(socket.PersistentData.NonNullItems.First()).Points);
        })).Bracket().OnMainThread);

    [Fact]
    public Task TheTooltipOfASocketSaysWhatHappensToEachKindOfInput()
        => RhinoHost.RunAsync(Socket.Bind(static socket => IO.lift(() => {
            string[] lines = socket.Nomen.Info.Split(Environment.NewLine);
            Assert.Equal("Where the wall has worn.", lines[0]);
            Assert.Equal(
                new[] {
                    "Wears where the vertices are painted dark.", "The same wear everywhere.", "Wears beside the curve.", "Wears around all of the points.",
                    "Reads the picture in this file.", "Wears along the edges.",
                }.Order(StringComparer.Ordinal),
                lines[1..].Select(static line => line[(line.IndexOf(": ", StringComparison.Ordinal) + 2)..]).Order(StringComparer.Ordinal));
        })).Bracket().OnMainThread);

    [Fact]
    public Task ASocketThatWasANumberKeepsItsWireValueAndLabelWhenTheComponentReopens()
        => RhinoHost.RunAsync((
            from former in Definition.With<FormerWeathering>(Garden.TreeFromList([0.25]))
            from current in Definition.With<Weathering>()
            from observed in IO.lift(() => {
                IParameter number = former.Component.Parameters.Input(0);
                Guid source = Guid.NewGuid();
                number.UserName = "Rain";
                _ = number.Inputs.Mimic([source]);
                Node archive = Node.Create();
                former.Component.Store(archive);
                Component reopened = Assert.IsType<Component>(Activator.CreateInstance(current.Component.GetType(), archive), exactMatch: false);
                IParameter<Wear> socket = Assert.IsType<IParameter<Wear>>(reopened.Parameters.Input(0), exactMatch: false);
                Assert.Equal((number.InstanceId, "Rain"), (socket.InstanceId, socket.UserName));
                Assert.Equal([source], socket.Inputs.ToArray());
                Assert.Equal(new Wear.Even(0.25), Assert.Single(socket.PersistentData.NonNullItems));
            })
            select unit).Bracket().OnMainThread);

    [Fact]
    public Task ValuesStoredUnderAnEarlierNameOfTheirTypeStillOpen()
        => RhinoHost.RunAsync(Socket.Bind(static socket => IO.lift(() => {
            _ = Taken(socket, Garden.TreeFromList([0.25]));
            Node archive = Node.Create();
            socket.Store(archive);
            archive.FindNode(nameof(IParameter<>.PersistentData)).ReplaceItem(new Item("τ", "Former.Rain, Former"));
            IParameter<Wear> reopened = Assert.IsType<IParameter<Wear>>(Activator.CreateInstance(socket.GetType(), archive), exactMatch: false);
            Assert.Equal(new Wear.Even(0.25), Assert.Single(reopened.PersistentData.NonNullItems));
        })).Bracket().OnMainThread);

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task ReplacingTheSourceOfASocketKeepsTheRangeItsUserSet()
        => RhinoHost.RunAsync((
            from graph in Definition.With<Weathering>()
            let socket = graph.Component.Parameters.Input(0)
            let number = new Grasshopper2.Parameters.Standard.NumberParameter { PersistentData = Garden.TreeFromList([0.5]) }
            let points = new Grasshopper2.Parameters.Standard.Point3Parameter { PersistentData = Garden.TreeFromList([Point3d.Origin, s_corner]) }
            from placed in graph.Document.Edit(("Connect", "Wear"),
                DocumentEdit.Place(number, new PointF(-200, 0)), DocumentEdit.Place(points, new PointF(-200, 100)), DocumentEdit.Connect(number, socket))
            from first in graph.Document.Solve(SolutionMode.Headless)
            let started = Read(graph.Component)
            from ranged in IO.lift(() => WearType.Depth.At(new Interval(0.001, 0.002))(socket)).OnMainThread
            from replaced in graph.Document.Edit(("Replace", "Wear"),
                DocumentEdit.Isolate(graph.Component, pins: false, inputs: true, outputs: false), DocumentEdit.Connect(points, socket))
            from second in graph.Document.Solve(SolutionMode.Headless)
            from observed in IO.lift(() => {
                Assert.Equal((0d, 0.004, nameof(Wear.Even)), started);
                Assert.Equal((0.001, 0.002, nameof(Wear.Around)), Read(graph.Component));
            })
            select unit).Bracket());

    private static (double Low, double High, string Kind) Read(Component component)
        => (Assert.Single(Definition.Output<double>(component).AllItems), Assert.Single(Definition.Output<double>(component, 1).AllItems),
            Assert.Single(Definition.Output<string>(component, 2).AllItems));
}
