using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Grasshopper2.Animation;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Display;
using Grasshopper2.Doc;
using Rasm.Editing.Quantities;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Files;
using Rasm.Grasshopper.Parameters;
using Rasm.Grasshopper.Solutions;
using Rasm.Grasshopper.Tests.Components;
using Rasm.Grasshopper.Widgets;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Widgets;
using Rhino;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.Grasshopper.Tests.Widgets;

// --- [FIXTURES] ------------------------------------------------------------------------

internal sealed record WidgetState(double Value) : IDefined<TypeDefinition> {
    public static TypeDefinition Definition { get; } = new TypeDefinition<WidgetState>(new(0x5d0c8a4e, 0x3b71, 0x4f2a, 0x9e, 0x16, 0x7c, 0x4b, 0x2d, 0x8f, 0x1a, 0x63));
}

internal sealed record WidgetRead(int Factor, WidgetState State);

internal sealed class WidgetProbe : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0xa3e7f2c9, 0x6d18, 0x4b05, 0x8f, 0x4e, 0x2c, 0x91, 0xd7, 0xb6, 0xe5, 0x08), static (WidgetRead read) => read.Factor * read.State.Value) {
        Ports = static ports => ports.With<WidgetState>(
            static (WidgetRead read) => read.State,
            static port => port with {
                Placement = new Placement.Viewport(new ViewportWidget<WidgetState>(new WidgetDefinition<WidgetState>(static _ => Widget.Empty), TimeProvider.System)),
            }),
    };
}

internal sealed class Lantern : IDefined<ObjectDefinition> {
    internal static Atom<Seq<int>> Lit { get; } = Atom(Seq<int>());

    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x6be1d0f4, 0x92a7, 0x4c3e, 0xa8, 0x5b, 0x1f, 0x70, 0xc6, 0x3d, 0x9e, 0x24),
        static (int level) => new Previewed<int>(level, new Func<RhinoDoc, IO<Unit>>(_ => Scopes.Acquired(
            Lit.SwapIO(held => held.Add(level)), _ => Lit.SwapIO(held => held.Filter(other => other != level)).Map(unit)).Map(unit)))) {
        KeepsIterations = true,
    };
}

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class WidgetTests(Fixtures fixtures) {

    // --- [DISPLAY]

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task DisplayRulesHideAndRestoreAWidgetByItsOwnMetadataWhenAnotherInputComesFirst() {
        _ = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from graph in Definition.With<WidgetProbe>(Garden.TreeFromList([3]), Garden.TreeFromList<WidgetState>([new(7)], [new(("Hidden", true))]))
            from source in use(static environment => CancellationTokenSource.CreateLinkedTokenSource(environment.Token))
            from solved in Animated(graph.Component, IO.liftAsync(() => graph.Document.Solution.Start(source, SolutionMode.Headless)).Map(unit))
            from hidden in Animated(graph.Component, Ruled(graph.Component, DisplayRules.Parse("hide Hidden")))
            from restored in Animated(graph.Component, Ruled(graph.Component, DisplayRules.Empty))
            from observed in IO.lift(() => Assert.Equal((true, false, true), (solved, hidden, restored)))
            select unit));
    }

    private static IO<bool> Animated(Component component, IO<Unit> trigger)
        => RhinoHost.Observed(HostEvent.Of<ObjectEventArgs>(handler => component.LayoutChanged += handler, handler => component.LayoutChanged -= handler), trigger)
            .Bind(_ => IO.lift(() => component is IAnimatableObject { CanAnimate: true }).OnMainThread);

    private static IO<Unit> Ruled(Component component, DisplayRules rules)
        => IO.lift(environment => {
            component.UpdateDisplay(component.State.Data, rules, environment.Token);
            return unit;
        });

    // --- [PREVIEWS]

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task AKeptPanelHoldsItsPreviewWhileItsNeighborIsReplacedAndBothLeaveWithAHiddenComponent() {
        RhinoDoc model = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from graph in Definition.With<Lantern>(Garden.TreeFromList([1, 2]))
            let lit = HostEvent.Of(Lantern.Lit)
            from seen in IO.lift(static () => Atom(Seq<Seq<int>>()))
            from watched in lit.Subscribe(levels => ignore(seen.Swap(held => held.Add(levels))))
            from activated in IO.lift(() => {
                graph.Document.Display.Enabled = true;
                graph.Document.Display.DrawMeshes = true;
                graph.Document.State = DocumentState.Active;
            })
            from first in RhinoHost.Observed(lit.Choose(static levels => Conversions.Present(levels == Seq(1, 2), unit)),
                DocumentSolutions.Solve(graph.Document, model, SolutionMode.Headless).Map(unit))
            from second in RhinoHost.Observed(lit.Choose(static levels => Conversions.Present(levels == Seq(1, 3), unit)),
                IO.lift(() => graph.Component.Parameters.Input(0).PersistentDataWeak = Garden.TreeFromList([1, 3]))
                    >> DocumentSolutions.Solve(graph.Document, model, SolutionMode.Headless).Map(unit))
            from hidden in RhinoHost.Observed(lit.Choose(static levels => Conversions.Present(levels.IsEmpty, unit)),
                IO.lift(() => graph.Component.Display = ObjectDisplay.Hidden).Map(unit))
            from observed in IO.lift(() => {
                Assert.Equal<Seq<int>>([[1], [1, 2], [1, 2, 3], [1, 3]], seen.Value.Take(4));
                Assert.Empty(model.Objects.GetObjectList(ObjectType.AnyObject));
            })
            select unit));
    }

    // --- [ASSIGNMENTS]

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task AReopenedWidgetMatchesNativePathsAndFallsBackAtMissingSites()
        => RhinoHost.RunAsync((
            from paths in IO.lift(static () => Paths.CreateConsecutive(4, new Grasshopper2.Data.Path(8, 3), 1))
            from graph in Definition.With<WidgetProbe>(Garden.TreeFromList([2]), Garden.TreeFromArrays<WidgetState>(paths,
                [[new(2), new(3), new(5)], [new(7), new(11)], [new(17), new(19)], [new(23), new(29)]]))
            let link = Assert.Single(Assert.IsType<ModularComponent>(graph.Component, exactMatch: false).ModularInputs.OptionalParameters)
            from shown in graph.Document.Edit(("Show", link.Nomen.Name), DocumentEdit.ShowParameter(graph.Component, link, shown: true))
            from assigned in graph.Document.Edit(("Set", link.Nomen.Name),
                DocumentEdit.SetData(link, Garden.TreeFromArrays<double>(new Paths([Grasshopper2.Data.Path.Zero, paths[0], paths[1], paths[2]]),
                    [[999], [31, 37], [], [41, 0]], nulls: [[false], [false, false], [], [false, true]])))
            from stream in use(static () => new MemoryStream())
            from stored in graph.Document.Write(stream, FileContents.Objects)
            from reopened in Document.Open(new DefinitionFragment(stream.ToArray()))
            let restored = Assert.IsType<ModularComponent>(reopened.Objects.Find(graph.Component.InstanceId), exactMatch: false)
            from values in Definition.Solved<double>((reopened, restored))
            from observed in IO.lift(() => {
                Tree<double> output = Definition.Output<double>(restored);
                Assert.Equal(paths, output.Paths);
                Assert.Equal([3, 2, 2, 2], output.AllTwigs.Select(static twig => twig.LeafCount));
                Assert.Equal([62d, 74d, 10d, 14d, 22d, 82d, 38d, 46d, 58d], values);
            })
            select unit).Bracket());

    // --- [POSES]

    [Fact]
    public void AStoredPoseRestoresEachKnobByItsSite() {
        WidgetPose pose = WidgetPose.Of([
            new Knob(new("Shape", "Value", "{8;3}", 2, 0), "Height", 2.5d, None),
            new Knob(new("Shape", "Value", "{8;3}", 1, 1), "Width", 7d, None),
        ], static knob => knob.Value);
        WidgetPose restored = new(((GrasshopperIO.IReader)GrasshopperIO.DataBase.Node.Create(nameof(WidgetPose), pose)).FindReader(nameof(WidgetPose)));
        Assert.Equal(pose, restored);
        Assert.Equal(Some(7d), restored.Values.Find(new KnobAt("Shape", "Value", "{8;3}", 1, 1)));
    }

    public static TheoryData<Scale, double, double, double> Midpoints
        => new() {
            { Scale.Free, 350d, 10d, 180d },
            { Scale.Free with { Curve = new ScaleCurve.Periodic(360d) }, 350d, 10d, 0d },
            { Scale.Free with { Curve = new ScaleCurve.Periodic(360d) }, 0d, 360d, 180d },
            { Scale.Free with { Curve = new ScaleCurve.Log() }, 1d, 100d, 10d },
            { Scale.Count, 0d, 3d, 2d },
        };

    [Theory]
    [MemberData(nameof(Midpoints), DisableDiscoveryEnumeration = true)]
    public void HalfwayBetweenTwoPosesFollowsTheScaleAndTurnsAPeriodTheShortWay(Scale scale, double start, double end, double middle)
        => Assert.Equal(middle, PoseFrame.Measured(scale, start, end, 0.5d), precision: 9);
}
