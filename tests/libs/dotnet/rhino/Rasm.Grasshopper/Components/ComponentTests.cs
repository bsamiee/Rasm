using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Objects;
using Rasm.Grasshopper.Parameters;
using Rasm.Grasshopper.Ports;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Xunit;

namespace Rasm.Grasshopper.Tests.Components;

internal sealed class Subtraction : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x6e32c3f3, 0x7f19, 0x578a, 0xbf, 0x3f, 0x12, 0xff, 0xb0, 0xed, 0x9c, 0x0b),
        static Fin<double> (double minuend, double subtrahend) => Fault.Unless(minuend >= subtrahend, RhinoReason.Invalid, subtrahend).Map(_ => minuend - subtrahend));
}

internal sealed record Frame(int Count);

internal sealed record Grid(int Count);

internal sealed class Spacing : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0xab7f8ddb, 0x781a, 0x4f33, 0x94, 0xb0, 0x14, 0x27, 0xd1, 0x6d, 0x63, 0x21),
        static (Frame frame, Grid grid) => grid.Count - frame.Count) {
        Ports = static ports => ports.With<int>(static (Frame frame) => frame.Count, static port => port with {
            Rules = [new Rule<int>.Verify(static count => count > 0, nameof(Frame))],
        }),
    };
}

internal sealed class Allowance : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new PinDefinition<int>(
        new(0x9b14a069, 0x3744, 0x45be, 0x91, 0xa1, 0x8d, 0xf7, 0x02, 0x5e, 0xf1, 0x34), 7);
}

internal sealed class CutLength : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x14eea814, 0x88c2, 0x449a, 0xb6, 0x55, 0x6d, 0x4c, 0x12, 0x08, 0xd5, 0x89),
        static (int length, Frame frame) => length - frame.Count) {
        Ports = static ports => ports.With<int>(static (Frame frame) => frame.Count,
            static port => port with { Placement = new Placement.Pinned(Allowance.Definition.Id), Default = Some(2) }),
    };
}

[Collection(typeof(Grasshopper2PlugIn))]
public sealed class ComponentTests {
    [Fact]
    public async Task ARejectedFrameStopsOnlyItsIterationAndLeavesSignedGridCountsAlone() {
        (SolutionReport report, int[] values) = await RhinoHost.RunAsync((
            from graph in Definition.With<Spacing>(Garden.TreeFromList([3, 0, 4]), Garden.TreeFromList([-2, 19, -7]))
            from solved in Solutions.Solve(graph.Document, SolutionMode.Headless)
            select (solved, Definition.Output<int>(graph.Component).NonNullItems.ToArray())).Bracket());
        Assert.Equal([-5, -11], values);
        Assert.Contains(nameof(Frame), Assert.Single(report.Messages, static row => row.Message.Level is MessageLevel.Error).Message.Text, StringComparison.Ordinal);
        _ = Expect.FailedReason(report.Valid, RhinoReason.Unfinished);
    }

    [Fact]
    public async Task AnAttachedPinSuppliesTheAllowanceUntilTheAttachmentIsUndone() {
        (int pinned, int unpinned, int reattached) = await RhinoHost.RunAsync((
            from graph in Definition.With<CutLength>(Garden.TreeFromList([23]))
            let pin = Assert.IsType<IParameter>(Activator.CreateInstance(GrasshopperIO.IO.ResolveType(Allowance.Definition.Id)), exactMatch: false)
            from added in DocumentEdit.Apply(graph.Document, ("Place", nameof(Allowance)), new DocumentEdit.Place(new ObjectSource.Instance(pin), Eto.Drawing.PointF.Empty))
            from attached in DocumentEdit.Apply(graph.Document, ("Attach", nameof(Allowance)),
                new DocumentEdit.Change(new ObjectQuery.Ids(graph.Component.InstanceId), new ObjectChange.Pinned(pin.InstanceId)))
            from solved in Solutions.Solve(graph.Document, SolutionMode.Headless)
            let cut = Assert.Single(Definition.Output<int>(graph.Component).AllItems)
            from undone in IO.lift(graph.Document.Undo.Undo).OnMainThread
            from restored in Solutions.Solve(graph.Document, SolutionMode.Headless)
            let plain = Assert.Single(Definition.Output<int>(graph.Component).AllItems)
            from redone in IO.lift(graph.Document.Undo.Redo).OnMainThread
            from again in Solutions.Solve(graph.Document, SolutionMode.Headless)
            select (cut, plain, Assert.Single(Definition.Output<int>(graph.Component).AllItems))).Bracket());
        Assert.Equal((16, 21, 16), (pinned, unpinned, reattached));
    }

    [Fact]
    public async Task ACompletedSolutionKeepsEachRefusalWithTheComponentThatProducedIt() {
        (SolutionReport report, Guid header, Guid sill, string first, string second) = await RhinoHost.RunAsync((
            from graph in Definition.With<Subtraction>(Garden.TreeFromList([3d]), Garden.TreeFromList([41d]))
            let other = Assert.IsType<Component>(Activator.CreateInstance(graph.Component.GetType()), exactMatch: false)
            from placed in DocumentEdit.Apply(graph.Document, ("Measure", "Offcuts"),
                new DocumentEdit.Place(new ObjectSource.Instance(other), new Eto.Drawing.PointF(0, 200)),
                new DocumentEdit.Change(new ObjectQuery.Ids(graph.Component.InstanceId), new ObjectChange.Named("Header")),
                new DocumentEdit.Change(new ObjectQuery.Ids(other.InstanceId), new ObjectChange.Named("Sill")),
                new DocumentEdit.Assign(other.Parameters.Input(0), Garden.TreeFromList([5d])),
                new DocumentEdit.Assign(other.Parameters.Input(1), Garden.TreeFromList([73d])))
            from solved in Solutions.Solve(graph.Document, SolutionMode.Headless)
            select (solved, graph.Component.InstanceId, other.InstanceId,
                Assert.Single(graph.Component.State.Data.Messages.Errors).Text, Assert.Single(other.State.Data.Messages.Errors).Text)).Bracket());
        Assert.Equal(new[] { header, sill }.Order(), report.Messages
            .Where(static row => row.Message.Level is MessageLevel.Error).Select(static row => row.Object.InstanceId).Order());
        Fault<RhinoReason> error = Expect.FailedReason(report.Valid, RhinoReason.Unfinished);
        Assert.Equal((report.Id, SolutionPhase.Completed), error.Subject);
        Seq<(string Owner, string Reason)> refusals = Assert.Single(error.Inner.ToSeq()).Failures<Fault<RhinoReason>>()
            .Map(static leaf => Assert.IsType<(string, string)>(leaf.Subject));
        Assert.NotEqual(first, second, StringComparer.Ordinal);
        Assert.Equal([("Header", first), ("Sill", second)],
            refusals.OrderBy(static refusal => refusal.Owner, StringComparer.Ordinal));
    }
}
