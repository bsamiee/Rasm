using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Objects;
using Rasm.Grasshopper.Ports;
using Rasm.Grasshopper.Tests.Components;
using Rasm.Grasshopper.Types;
using Rasm.Grasshopper.Widgets;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Widgets;
using Xunit;

namespace Rasm.Grasshopper.Tests.Widgets;

internal sealed record WidgetState(double Value) : IDefined<TypeDefinition> {
    public static TypeDefinition Definition { get; } = new TypeDefinition<WidgetState>(new(0x5d0c8a4e, 0x3b71, 0x4f2a, 0x9e, 0x16, 0x7c, 0x4b, 0x2d, 0x8f, 0x1a, 0x63));
}

internal sealed record WidgetRead(WidgetState State);

internal sealed class WidgetProbe : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0xa3e7f2c9, 0x6d18, 0x4b05, 0x8f, 0x4e, 0x2c, 0x91, 0xd7, 0xb6, 0xe5, 0x08), static (WidgetRead read) => 2 * read.State.Value) {
        Ports = static ports => ports.With<WidgetState>(
            static (WidgetRead read) => read.State,
            static port => port with {
                Placement = new Placement.Viewport(new ViewportWidget<WidgetState>(new WidgetDefinition<WidgetState>(static _ => Widget.Empty), TimeProvider.System)),
            }),
    };
}

[Collection(typeof(Grasshopper2PlugIn))]
public sealed class WidgetTests {
    [Fact]
    public Task AReopenedWidgetClampsShortLinksAndFallsBackPerSiteForEmptyBranchesAndNulls()
        => RhinoHost.RunAsync((
            from paths in IO.lift(static () => Paths.CreateConsecutive(4, new Grasshopper2.Data.Path(8, 3), 1))
            from graph in Definition.With<WidgetProbe>(Garden.TreeFromArrays<WidgetState>(paths,
                [[new(2), new(3), new(5)], [new(7), new(11)], [new(17), new(19)], [new(23), new(29)]]))
            let link = Assert.Single(graph.Component.ModularInputs.OptionalParameters)
            from shown in DocumentEdit.Apply(graph.Document, ("Show", link.Nomen.Name), new DocumentEdit.Sides(graph.Component, new SideEdit.Show(link, Shown: true)))
            from assigned in DocumentEdit.Apply(graph.Document, ("Set", link.Nomen.Name),
                new DocumentEdit.Assign(link, Garden.TreeFromArrays<double>([[31, 37], [], [41, 0]], nulls: [[false, false], [], [false, true]])))
            let archive = GrasshopperIO.DataBase.Node.Create(nameof(Document))
            from stored in IO.lift(() => graph.Document.Store(archive, FileContents.Objects)).OnMainThread
            from stream in use(() => new MemoryStream(GrasshopperIO.IO.WriteNodeToByteArray(archive, pathHint: null)))
            from reopened in new GrasshopperSource.Content(stream).Open(new Opening())
            let restored = Assert.IsType<ModularComponent>(reopened.Objects.Find(graph.Component.InstanceId), exactMatch: false)
            from solved in Solutions.Solve(reopened, SolutionMode.Headless)
            from observed in IO.lift(() => {
                Tree<double> output = Definition.Output<double>(restored);
                Assert.Equal(paths, output.Paths);
                Assert.Equal([3, 2, 2, 2], output.AllTwigs.Select(static twig => twig.LeafCount));
                Assert.Equal([62d, 74d, 74d, 14d, 22d, 82d, 38d, 82d, 58d], output.AllItems);
            })
            select unit).Bracket());

    [Fact]
    public Task UndoingALinkAssignmentRestoresEachStoredValueAndRedoReappliesTheOverride()
        => RhinoHost.RunAsync((
            from graph in Definition.With<WidgetProbe>(Garden.TreeFromList<WidgetState>([new(2), new(7)]))
            let link = Assert.Single(graph.Component.ModularInputs.OptionalParameters)
            from shown in DocumentEdit.Apply(graph.Document, ("Show", link.Nomen.Name), new DocumentEdit.Sides(graph.Component, new SideEdit.Show(link, Shown: true)))
            from assigned in DocumentEdit.Apply(graph.Document, ("Set", link.Nomen.Name), new DocumentEdit.Assign(link, Garden.TreeFromList([17d])))
            from first in Solutions.Solve(graph.Document, SolutionMode.Headless)
            from undo in IO.lift(graph.Document.Undo.Undo).OnMainThread
            from original in Solutions.Solve(graph.Document, SolutionMode.Headless)
            from redo in IO.lift(() => {
                Assert.Equal([4d, 14d], Definition.Output<double>(graph.Component).AllItems);
                graph.Document.Undo.Redo();
            }).OnMainThread
            from overridden in Solutions.Solve(graph.Document, SolutionMode.Headless)
            from observed in IO.lift(() => Assert.Equal([34d, 34d], Definition.Output<double>(graph.Component).AllItems))
            select unit).Bracket());
}
