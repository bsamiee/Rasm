using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Grasshopper2.Animation;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Display;
using Grasshopper2.Doc;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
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
            Lit.SwapIO(held => held.Add(level)), _ => Lit.SwapIO(held => held.Filter(other => other != level)).Map(unit)).Map(unit))));
}

internal sealed class KeptLantern : IDefined<ObjectDefinition> {
    internal static Atom<Seq<int>> Lit { get; } = Atom(Seq<int>());

    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0xd49f1c58, 0x36b0, 0x47ea, 0x9d, 0x83, 0x6c, 0x25, 0xfa, 0x07, 0xb1, 0x4e),
        static (int level) => new Previewed<int>(level, new Func<RhinoDoc, IO<Unit>>(_ => Scopes.Acquired(
            Lit.SwapIO(held => held.Add(level)), _ => Lit.SwapIO(held => held.Filter(other => other != level)).Map(unit)).Map(unit)))) {
        KeepsIterations = true,
    };
}

// --- [TESTS] ---------------------------------------------------------------------------

[Collection(typeof(Grasshopper2PlugIn))]
public sealed class WidgetTests(Fixtures fixtures) {

    // --- [DISPLAY]

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task DisplayRulesHideAndRestoreAWidgetByItsOwnMetadataWhenAnotherInputComesFirst() {
        _ = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from graph in Definition.With<WidgetProbe>(Garden.TreeFromList([3]), Garden.TreeFromList<WidgetState>([new(7)], [new(("Hidden", true))]))
            let component = graph.Component
            let animation = Assert.IsType<IAnimatableObject>(component, exactMatch: false)
            let layout = HostEvent.Of<ObjectEventArgs>(handler => component.LayoutChanged += handler, handler => component.LayoutChanged -= handler)
            from source in use(static environment => CancellationTokenSource.CreateLinkedTokenSource(environment.Token))
            from shown in RhinoHost.Observed(layout, IO.liftAsync(() => graph.Document.Solution.Start(source, SolutionMode.Headless)).Map(unit))
            from filtered in RhinoHost.Observed(layout, IO.lift(environment => {
                Assert.True(animation.CanAnimate);
                component.UpdateDisplay(component.State.Data, DisplayRules.Parse("hide Hidden"), environment.Token);
                return unit;
            }))
            from restored in RhinoHost.Observed(layout, IO.lift(environment => {
                Assert.False(animation.CanAnimate);
                component.UpdateDisplay(component.State.Data, DisplayRules.Empty, environment.Token);
                return unit;
            }))
            from observed in IO.lift(() => Assert.True(animation.CanAnimate))
            select unit));
    }

    [Fact]
    public Task WireframeAndBoundingBoxStylesDropWidgetFacesWhileOtherStylesFollowTheDocument()
        => RhinoHost.RunAsync((
            from graph in Definition.With<WidgetProbe>(Garden.TreeFromList([2]), Garden.TreeFromList<WidgetState>([new(2)]))
            from observed in IO.lift(() => {
                graph.Document.Display.DrawMeshes = true;
                Assert.All(Enum.GetValues<ObjectDisplayStyle>(), style => {
                    graph.Component.DisplayStyle = style;
                    WidgetPreview preview = WidgetPreview.Of(graph.Component, graph.Document.Display, DisplayRules.Empty);
                    Assert.Equal(style is not (ObjectDisplayStyle.Wireframe or ObjectDisplayStyle.BoundingBox or ObjectDisplayStyle.BoundingBoxCorners), preview.Meshes);
                    Assert.Equal(graph.Document.Display.DrawWires, preview.Wires);
                    Assert.Equal(style, preview.Style);
                });
            }).OnMainThread
            select unit).Bracket());

    // --- [PREVIEWS]

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task APreviewStaysUntilTheNextResultShowsAndLeavesWithAHiddenComponent() {
        RhinoDoc model = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from graph in Definition.With<Lantern>(Garden.TreeFromList([1]))
            let lit = HostEvent.Of(Lantern.Lit)
            from seen in IO.lift(static () => Atom(Seq<Seq<int>>()))
            from watched in lit.Subscribe(levels => ignore(seen.Swap(held => held.Add(levels))))
            from activated in IO.lift(() => {
                graph.Document.Display.Enabled = true;
                graph.Document.Display.DrawMeshes = true;
                graph.Document.State = DocumentState.Active;
            })
            from first in RhinoHost.Observed(lit.Choose(static levels => Conversions.Present(levels == Seq(1), unit)),
                DocumentSolutions.Solve(graph.Document, model, SolutionMode.Headless).Map(unit))
            from second in RhinoHost.Observed(lit.Choose(static levels => Conversions.Present(levels == Seq(2), unit)),
                IO.lift(() => graph.Component.Parameters.Input(0).PersistentDataWeak = Garden.TreeFromList([2]))
                    >> DocumentSolutions.Solve(graph.Document, model, SolutionMode.Headless).Map(unit))
            from hidden in RhinoHost.Observed(lit.Choose(static levels => Conversions.Present(levels.IsEmpty, unit)),
                IO.lift(() => graph.Component.Display = ObjectDisplay.Hidden).Map(unit))
            from observed in IO.lift(() => {
                Assert.Equal<Seq<int>>([[1], [1, 2], [2], []], seen.Value);
                Assert.Empty(model.Objects.GetObjectList(ObjectType.AnyObject));
            })
            select unit));
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task AKeptPanelHoldsItsPreviewWhileItsNeighborIsReplaced() {
        RhinoDoc model = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from graph in Definition.With<KeptLantern>(Garden.TreeFromList([1, 2]))
            let lit = HostEvent.Of(KeptLantern.Lit)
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
            from observed in IO.lift(() => Assert.Equal<Seq<int>>([[1], [1, 2], [1, 2, 3], [1, 3]], seen.Value))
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
            let archive = GrasshopperIO.DataBase.Node.Create(nameof(Document))
            from stored in IO.lift(() => graph.Document.Store(archive, FileContents.Objects)).OnMainThread
            from stream in use(() => new MemoryStream(GrasshopperIO.IO.WriteNodeToByteArray(archive, pathHint: null)))
            from reopened in Document.Open(stream)
            let restored = Assert.IsType<ModularComponent>(reopened.Objects.Find(graph.Component.InstanceId), exactMatch: false)
            from solved in DocumentSolutions.Solve(reopened, SolutionMode.Headless)
            from observed in IO.lift(() => {
                Tree<double> output = Definition.Output<double>(restored);
                Assert.Equal(paths, output.Paths);
                Assert.Equal([3, 2, 2, 2], output.AllTwigs.Select(static twig => twig.LeafCount));
                Assert.Equal([62d, 74d, 10d, 14d, 22d, 82d, 38d, 46d, 58d], output.AllItems);
            })
            select unit).Bracket());

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task UndoingALinkAssignmentRestoresEachStoredValueAndRedoReappliesTheOverride()
        => RhinoHost.RunAsync((
            from graph in Definition.With<WidgetProbe>(Garden.TreeFromList([2]), Garden.TreeFromList<WidgetState>([new(2), new(7)]))
            let link = Assert.Single(Assert.IsType<ModularComponent>(graph.Component, exactMatch: false).ModularInputs.OptionalParameters)
            from shown in graph.Document.Edit(("Show", link.Nomen.Name), DocumentEdit.ShowParameter(graph.Component, link, shown: true))
            from assigned in graph.Document.Edit(("Set", link.Nomen.Name), DocumentEdit.SetData(link, Garden.TreeFromList([17d])))
            from first in DocumentSolutions.Solve(graph.Document, SolutionMode.Headless)
            from undo in IO.lift(() => {
                Assert.Equal([34d, 14d], Definition.Output<double>(graph.Component).AllItems);
                graph.Document.Undo.Undo();
            }).OnMainThread
            from original in DocumentSolutions.Solve(graph.Document, SolutionMode.Headless)
            from redo in IO.lift(() => {
                Assert.Equal([4d, 14d], Definition.Output<double>(graph.Component).AllItems);
                graph.Document.Undo.Redo();
            }).OnMainThread
            from overridden in DocumentSolutions.Solve(graph.Document, SolutionMode.Headless)
            from observed in IO.lift(() => Assert.Equal([34d, 14d], Definition.Output<double>(graph.Component).AllItems))
            select unit).Bracket());

    // --- [POSES]

    [Fact]
    public void AStoredPoseRestoresEachKnobByItsSite() {
        KnobAt at = new("Shape", "Value", "{8;3}", 1, 0);
        WidgetPose pose = WidgetPose.Of([new Knob(at, "Value", 2.5d, None)], static knob => knob.Value);
        WidgetPose restored = Conversions.Required(((GrasshopperIO.IReader)GrasshopperIO.DataBase.Node.Create(nameof(WidgetPose), pose)).FindReader(nameof(WidgetPose)))
            .Map(static reader => new WidgetPose(reader)).ThrowIfFail();
        Assert.Equal(pose.Values, restored.Values);
        Assert.Equal(pose.Text, restored.Text);
        Assert.Equal(Some(2.5d), restored.Values.Find(at));
    }

    [Fact]
    public void PeriodicPosesTurnTheShortWayAndKeepWholeTurns() {
        Scale turn = Scale.Free with { Curve = new ScaleCurve.Periodic(360d) };
        Assert.Equal(20d, PoseFrame.Delta(turn, 350d, 10d));
        Assert.Equal(360d, PoseFrame.Delta(turn, 0d, 360d));
        Assert.Equal(-340d, PoseFrame.Delta(Scale.Free, 350d, 10d));
        Assert.Equal(0d, PoseFrame.Measured(turn, 350d, 10d, 0.5d));
        Assert.Equal([0d, 0.5d, 1d, 1d, 0d], Seq(PoseFrame.At(0L, 5L), PoseFrame.At(2L, 5L), PoseFrame.At(4L, 5L), PoseFrame.At(9L, 5L), PoseFrame.At(3L, 1L)));
    }

    [Fact]
    public void MeasuredPosesBlendAlongTheScaleCurveAndSettleOnItsStep() {
        Assert.Equal(10d, PoseFrame.Measured(Scale.Free with { Curve = new ScaleCurve.Log() }, 1d, 100d, 0.5d), 9);
        Assert.Equal(1.5d, PoseFrame.Measured(Scale.Free, 0d, 3d, 0.5d));
        Assert.Equal(2d, PoseFrame.Measured(Scale.Count, 0d, 3d, 0.5d));
    }

    [Fact]
    public void EasedPoseProgressKeepsExactEndsAndShapesTheInterior() {
        ViewportWidget<WidgetState> eased = new(new WidgetDefinition<WidgetState>(static _ => Widget.Empty), TimeProvider.System) { Easing = Easing.EaseIn };
        Assert.Equal([0d, 0.3d, 1d], Seq(0d, 0.3d, 1d).Map((eased with { Easing = Easing.Linear }).Eased));
        Assert.Equal([0d, 1d], Seq(0d, 1d).Map(eased.Eased));
        Assert.True(eased.Eased(0.5d) < 0.5d);
    }
}
