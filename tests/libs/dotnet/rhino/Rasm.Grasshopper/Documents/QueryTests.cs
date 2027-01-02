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
using Rasm.Grasshopper.Files;
using Rasm.Grasshopper.Tests.Components;
using Rasm.RhinoCommon;
using Xunit;

namespace Rasm.Grasshopper.Tests.Documents;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class QueryTests {
    [Fact]
    public Task OnlyAnExplicitIdCanAddressTheLocalCopyOfAForeignObject()
        => RhinoHost.RunOnMainThreadAsync(
            from graph in RelayGraph.Of(1)
            from copy in DefinitionFiles.Snapshot(graph.Document)
            let local = graph[0]
            let foreign = Assert.IsType<Relay>(copy.Objects.Find(local.InstanceId))
            let callback = new ObjectQuery((_, _) => Seq<IDocumentObject>(foreign))
            let filtered = new ObjectQuery(foreign).Where(static _ => true)
            let ids = new ObjectQuery(Seq(foreign.InstanceId, Guid.Empty))
            let rename = fun((ObjectQuery target) => graph.Document.Edit(("Rename", nameof(Relay)), DocumentEdit.Rename(target, "changed")).Try().Run().As())
            from included in callback.Select(graph.Document, SelectionMode.Include).Try().Run().As()
            from renamed in rename(filtered)
            from selected in ids.Select(graph.Document, SelectionMode.Include)
            from stale in rename(ids & ObjectQuery.Everything)
            from promoted in (new ObjectQuery(local) - callback).Select(graph.Document, SelectionMode.Promote).Try().Run().As()
            from observed in IO.lift(() => {
                _ = Expect.FailedReason(included, RhinoReason.Invalid);
                _ = Expect.FailedReason(renamed, RhinoReason.Invalid);
                Assert.Equal(Guid.Empty, Expect.FailedReason(stale, RhinoReason.Missing).Subject);
                _ = Expect.FailedReason(promoted, RhinoReason.Invalid);
                Assert.Empty(filtered.Find(graph.Document));
                Assert.Same(local, Assert.Single(ids.Where(static _ => true).Find(graph.Document)));
                Assert.Empty(graph.Document.Undo.CentralUndoSequence);
                Assert.Equal(1, selected);
                Assert.True(local.Selected);
                Assert.False(foreign.Selected);
            })
            select unit);

    [Fact]
    public Task TraversalFromAPortStopsAtTheRequestedDepthAndCannotCrossAFilteredRelayOrReturnToItsOwner()
        => RhinoHost.RunOnMainThreadAsync(
            from graph in Definition.With<Subtraction>()
            let outlet = graph.Component.Parameters.Output(0)
            let gate = new Relay { UserName = "gate" }
            let behind = new Relay { UserName = "behind" }
            let bypass = new Relay { UserName = "bypass" }
            from wired in IO.lift(() => {
                Assert.All([gate, behind, bypass], relay => Assert.True(graph.Document.Objects.Add(relay)));
                Assert.All(Seq<(IParameter Source, IParameter Target)>((outlet, gate), (outlet, bypass), (gate, behind), (behind, graph.Component.Parameters.Input(0))),
                    static wire => Assert.True(Connections.Connect(wire.Source, wire.Target, ActionList.Empty)));
            })
            let start = new ObjectQuery(outlet)
            let found = fun((ObjectQuery query) => toSeq(query.Find(graph.Document).Map(static item => item.UserName).Order(StringComparer.Ordinal)).Strict())
            from observed in IO.lift(() => {
                Assert.Empty(found(start.Related(Relationship.Outputs, depth: 0)));
                Assert.Equal(["bypass", "gate"], found(start.Related(Relationship.Outputs, depth: 1)));
                Assert.Equal(["behind", "bypass", "gate"], found(start.Related(Relationship.Outputs)));
                Assert.Equal(["bypass"], found(start.Related(Relationship.Outputs, through: item => item != gate)));
                Assert.Equal(["behind"], found(start.Related(Relationship.Inputs, depth: 1)));
            })
            select unit);

    [Fact]
    public Task WhatFeedsAPanelIncludesAShoutThatNoWireLeadsTo()
        => RhinoHost.RunOnMainThreadAsync(
            from document in GrasshopperHost.Inert
            let origin = new Relay { UserName = "origin" }
            let shout = new Shout { UserName = "height" }
            let listen = new Listen { UserName = shout.InstanceId.ToString() }
            let sink = new Relay { UserName = "sink" }
            from wired in IO.lift(() => {
                Assert.All(Seq<IParameter>(origin, shout, listen, sink), item => Assert.True(document.Objects.Add(item)));
                Assert.All(Seq<(IParameter Source, IParameter Target)>((origin, shout), (listen, sink)), static wire => Assert.True(Connections.Connect(wire.Source, wire.Target, ActionList.Empty)));
            })
            from observed in IO.lift(() => {
                Assert.Equal<IDocumentObject>([listen, shout, origin], new ObjectQuery(sink).Related(Relationship.Inputs).Find(document));
                Assert.Equal<IDocumentObject>([shout, listen, sink], new ObjectQuery(origin).Related(Relationship.Outputs).Find(document));
            })
            select unit);

    [Theory]
    [InlineData(SelectionMode.Promote, 3, new[] { 1, 2, 5 })]
    [InlineData(SelectionMode.Include, 2, new[] { 0, 1, 2, 5 })]
    [InlineData(SelectionMode.Exclude, 1, new[] { 0 })]
    [InlineData(SelectionMode.Inverse, 3, new[] { 0, 2, 5 })]
    public Task SelectionCountsOnlyChangedObjectsEvenWhenBothQueriesFindTheSameMember(SelectionMode mode, int changes, int[] selected)
        => RhinoHost.RunOnMainThreadAsync(
            from graph in RelayGraph.Of(Seq("bay-10", "bay-1", "end", "bay-3", "bay-4", "bay-2").Map(static name => new Relay { UserName = name }).Strict())
            from prior in IO.lift(() => Assert.All([0, 1], at => graph[at].Selection = ObjectSelection.Selected))
            let matching = ObjectQuery.Matching("BAY-?") & ObjectQuery.Everything.Where(item => item != graph[4])
            let included = matching | new ObjectQuery(Seq(graph[1].InstanceId, Guid.Empty, graph[1].InstanceId, graph[2].InstanceId))
            from changed in (included - new ObjectQuery(graph[3])).Select(graph.Document, mode)
            from observed in IO.lift(() => {
                Assert.Equal(changes, changed);
                Assert.Equal(selected, Enumerable.Range(0, graph.Relays.Count).Where(at => graph[at].Selected));
            })
            select unit);

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task ReversingAWindowIncludesThePartlyCoveredObjectButNotItsNeighbour()
        => RhinoHost.RunOnMainThreadAsync(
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
                Assert.Empty(ObjectQuery.Within(new WindowSelection(start).Adapt(end)).Find(document));
                Assert.Same(relay, Assert.Single(ObjectQuery.Within(new WindowSelection(end).Adapt(start)).Find(document)));
            })
            select unit);
}
