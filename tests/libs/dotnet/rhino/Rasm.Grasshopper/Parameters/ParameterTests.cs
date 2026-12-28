using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Eto.Drawing;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Grasshopper2.UI.Canvas;
using Grasshopper2.Undo.Actions;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Parameters;
using Rasm.Grasshopper.Solutions;
using Rasm.Grasshopper.Tests.Components;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Display;
using Xunit;

namespace Rasm.Grasshopper.Tests.Parameters;

// --- [FIXTURES] ------------------------------------------------------------------------

internal sealed class Doubled : IDefined<ObjectDefinition> {
    private enum Part { Value }

    internal static ConditionalWeakTable<IDocumentObject, Atom<Seq<bool>>> Lifetimes { get; } = [];

    public static ObjectDefinition Definition { get; } = new ParameterDefinition<double>(
        new(0xb1ca3072, 0x516f, 0x4ae4, 0xa4, 0x34, 0xa1, 0x3a, 0xeb, 0x0e, 0x56, 0xf7)) {
        Collected = static tree => IO.lift(environment => tree.ConvertItems(static value => value * 2, token: environment.Token)),
        Grip = new Grip<double, Part>(
            static value => [new GripPoint<Part>(Part.Value, new Point3d(value, 0, 0))],
            static (_, _, point) => point.X),
        Attached = static owner =>
            from events in IO.lift(() => Lifetimes.GetValue(owner, static _ => Atom(Seq<bool>())))
            from attached in IO.lift(() => events.Swap(static rows => rows.Add(true)))
            from release in Scopes.Released(() => events.Swap(static rows => rows.Add(false)))
            select unit,
    };
}

// --- [TESTS] ---------------------------------------------------------------------------

[Collection(typeof(Grasshopper2PlugIn))]
public sealed class ParameterTests(Fixtures fixtures) {
    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task OneDragMovesOnlyTheNearestVisibleSiteAcrossHolesAndUndoesBothMotionsTogether() {
        RhinoDoc rhino = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync(RhinoHost.Native(
            from view in RhinoHost.View(rhino, nameof(ParameterTests), DefinedViewportProjection.Top, new System.Drawing.Size(480, 320))
            from document in GrasshopperHost.Inert
            from observed in IO.lift(() => {
                IParameter<double> parameter = Definition.Create<Doubled, IParameter<double>>();
                Assert.True(document.Objects.Add(parameter));
                Paths paths = Paths.CreateConsecutive(3, new Grasshopper2.Data.Path(7, 4), 1);
                parameter.PersistentData = Garden.TreeFromArrays<double>(paths, [[9, 2], [], [0, 2]],
                    [[MetaData.Empty, new(("Hidden", true))], [], [MetaData.Empty, MetaData.Empty]], [[false, false], [], [true, false]]);
                IDragAware grip = Assert.IsType<IDragAware>(parameter, exactMatch: false);
                DragRay ray = new(view.ActiveViewport, new Line(new Point3d(2, 0, 10), new Point3d(2, 0, -10)), DragPickingMode.OneObject);
                Assert.True(grip.HitShape(ray, static meta => meta?.ContainsName("Hidden") is true, out DragHit? picked));
                DragHit hit = Assert.IsType<DragHit>(picked);
                Assert.Equal(new Site(paths[2], 1), hit.Site);
                Assert.NotNull(hit.Tag);
                parameter.AddUndoRecord(("Drag", "Shape"), new PersistentDataAction(parameter, Guid.Empty));
                Assert.True(grip.DragShape(Vector3d.XAxis, hit));
                Assert.True(grip.DragShape(5 * Vector3d.XAxis, hit));
                Assert.False(grip.DragShape(5 * Vector3d.XAxis, hit));
                Assert.Equal([9d, 2d, 7d], parameter.PersistentData.NonNullItems);
                Assert.True(parameter.PersistentData.Twigs[2].NullAt(0));
                document.Undo.Undo();
                Assert.Equal([9d, 2d, 2d], parameter.PersistentData.NonNullItems);
                document.Undo.Redo();
                Assert.Equal([9d, 2d, 7d], parameter.PersistentData.NonNullItems);
            })
            select unit));
    }

    [Fact]
    public Task MovingAParameterBetweenDefinitionsReleasesEachAttachmentExactlyOnce()
        => RhinoHost.RunAsync(RhinoHost.Bound(
            from left in GrasshopperHost.Inert
            from right in GrasshopperHost.Inert
            from observed in IO.lift(() => {
                IParameter<double> parameter = Definition.Create<Doubled, IParameter<double>>();
                Assert.True(left.Objects.Add(parameter));
                Assert.True(Doubled.Lifetimes.TryGetValue(parameter, out Atom<Seq<bool>>? events));
                Assert.Equal([true], events.Value);
                left.Objects.Remove(parameter);
                Assert.Equal([true, false], events.Value);
                Assert.True(right.Objects.Add(parameter));
                Assert.Equal([true, false, true], events.Value);
                right.Objects.Remove(parameter);
                Assert.Equal([true, false, true, false], events.Value);
            })
            select unit));

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task UndoingAParameterModifierRestoresBranchBoundariesWithoutCollectingTheValuesTwice()
        => RhinoHost.RunAsync((
            from graph in Definition.With<Subtraction>(Garden.TreeFromList([100d]), Garden.TreeFromList([3d]))
            let parameter = Definition.Create<Doubled, IParameter<double>>()
            from placed in DocumentEdit.Apply(graph.Document, ("Connect", "Stock"),
                new DocumentEdit.Place(new ObjectSource.Instance(parameter), new PointF(-200, 0)),
                new DocumentEdit.Assign(parameter, Garden.TreeFromArrays<double>([[5, 7], [11]])),
                new DocumentEdit.Wire(new WireEdit.Connect(parameter, graph.Component.Parameters.Input(0))))
            from flattened in DocumentEdit.Apply(graph.Document, ("Flatten", "Stock"),
                new DocumentEdit.Change(new ObjectQuery.Ids(parameter.InstanceId), new ObjectChange.Modified(static modifiers => modifiers.WithFlatten())))
            from solved in DocumentSolutions.Solve(graph.Document, SolutionMode.Headless)
            from undone in IO.lift(() => {
                Tree<double> single = Definition.Output<double>(graph.Component);
                Assert.Equal(1, single.PathCount);
                Assert.Equal([7d, 11d, 19d], single.AllItems);
                graph.Document.Undo.Undo();
            }).OnMainThread
            from again in DocumentSolutions.Solve(graph.Document, SolutionMode.Headless)
            from restored in IO.lift(() => {
                Tree<double> split = Definition.Output<double>(graph.Component);
                Assert.Equal([2, 1], split.AllTwigs.Select(static branch => branch.LeafCount));
                Assert.Equal([7d, 11d, 19d], split.AllItems);
                Assert.Equal([5d, 7d, 11d], parameter.PersistentData.NonNullItems);
            })
            select unit).Bracket());
}
