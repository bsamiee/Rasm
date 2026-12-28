using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Eto.Drawing;
using Grasshopper2.Doc;
using Grasshopper2.Extensions;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Special;
using Grasshopper2.UI.Flex;
using Grasshopper2.UI.Skinning;
using Grasshopper2.Undo;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Tests.Components;
using Rasm.Grasshopper.Tests.Components;
using Rasm.RhinoCommon.Documents.Host;
using Xunit;

namespace Rasm.Grasshopper.Tests.Documents;

// --- [TESTS] ---------------------------------------------------------------------------

[Collection(typeof(Grasshopper2PlugIn))]
public sealed class QueryTests {
    [Fact]
    public Task TraversalFromAPortStopsAtTheRequestedDepthAndCannotCrossAFilteredRelayOrReturnToItsOwner()
        => RhinoHost.RunAsync((
            from graph in Definition.With<Subtraction>()
            let outlet = graph.Component.Parameters.Output(0)
            let gate = new Relay()
            let behind = new Relay()
            let bypass = new Relay()
            from wired in IO.lift(() => {
                Assert.All([gate, behind, bypass], item => Assert.True(graph.Document.Objects.Add(item)));
                Assert.True(Connections.Connect(outlet, gate, ActionList.Empty));
                Assert.True(Connections.Connect(outlet, bypass, ActionList.Empty));
                Assert.True(Connections.Connect(gate, behind, ActionList.Empty));
                Assert.True(Connections.Connect(behind, graph.Component.Parameters.Input(0), ActionList.Empty));
            })
            let downstream = new ObjectQuery.Related(new ObjectQuery.Ids(outlet.InstanceId), Relationship.Outputs)
            from observed in IO.lift(() => {
                Assert.Empty((downstream with { Depth = 0 }).Find(graph.Document));
                Assert.Equal(new[] { gate.InstanceId, bypass.InstanceId }.Order(),
                    (downstream with { Depth = 1 }).Find(graph.Document).Select(static item => item.InstanceId).Order());
                Assert.Same(bypass, Assert.Single((downstream with { Through = item => item != gate }).Find(graph.Document)));
                Assert.Same(behind, Assert.Single((downstream with { By = Relationship.Inputs, Depth = 1 }).Find(graph.Document)));
                Assert.Equal(new[] { gate.InstanceId, bypass.InstanceId, behind.InstanceId }.Order(),
                    downstream.Find(graph.Document).Select(static item => item.InstanceId).Order());
            })
            select unit).Bracket().OnMainThread);

    public static TheoryData<SelectionMode, int, int[]> Transitions
        => new() {
            { SelectionMode.Promote, 3, [1, 2, 5] },
            { SelectionMode.Include, 2, [0, 1, 2, 5] },
            { SelectionMode.Exclude, 1, [0] },
            { SelectionMode.Inverse, 3, [0, 2, 5] },
        };

    [Theory]
    [MemberData(nameof(Transitions))]
    public Task SelectionCountsOnlyChangedObjectsEvenWhenBothQueriesFindTheSameMember(SelectionMode mode, int changes, int[] selected)
        => RhinoHost.RunAsync((
            from document in GrasshopperHost.Inert
            let rows = new[] {
                new Relay { UserName = "bay-10" }, new Relay { UserName = "bay-1" }, new Relay { UserName = "end" },
                new Relay { UserName = "bay-3" }, new Relay { UserName = "bay-4" }, new Relay { UserName = "bay-2" },
            }
            from placed in IO.lift(() => {
                Assert.All(rows, row => Assert.True(document.Objects.Add(row)));
                rows[0].Selection = ObjectSelection.Selected;
                rows[1].Selection = ObjectSelection.Selected;
            })
            let matching = new ObjectQuery.Both(new ObjectQuery.Matching("BAY-?"), new ObjectQuery.Where(item => item != rows[4]))
            let included = new ObjectQuery.Either(matching, new ObjectQuery.Ids(rows[1].InstanceId, rows[1].InstanceId, rows[2].InstanceId))
            from changed in new ObjectQuery.Except(included, new ObjectQuery.Ids(rows[3].InstanceId)).Select(document, mode)
            from observed in IO.lift(() => {
                Assert.Equal(changes, changed);
                Assert.Equal(selected, rows.Index().Where(static pair => pair.Item.Selected).Select(static pair => pair.Index));
            })
            select unit).Bracket().OnMainThread);

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task ReversingAWindowIncludesThePartlyCoveredObjectButNotItsNeighbour()
        => RhinoHost.RunAsync((
            from document in GrasshopperHost.Inert
            let relay = new Relay()
            let other = new Relay()
            from added in IO.lift(() => {
                Assert.True(document.Objects.Add(relay, new PointF(100, 100)));
                Assert.True(document.Objects.Add(other, new PointF(600, 600)));
                relay.Attributes.Layout(Shape.Default);
                other.Attributes.Layout(Shape.Default);
            })
            let box = relay.Attributes.Bounds
            let start = new PointF(box.Left - 1, box.Top - 1)
            let end = new PointF(box.Center.X, box.Bottom + 1)
            from observed in IO.lift(() => {
                Assert.Empty(new ObjectQuery.Region(new WindowSelection(start).Adapt(end)).Find(document));
                Assert.Same(relay, Assert.Single(new ObjectQuery.Region(new WindowSelection(end).Adapt(start)).Find(document)));
            })
            select unit).Bracket().OnMainThread);
}
