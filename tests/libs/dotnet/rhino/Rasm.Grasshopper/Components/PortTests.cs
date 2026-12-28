using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Eto.Drawing;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Parameters;
using Rasm.Grasshopper.Solutions;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling;
using Xunit;

namespace Rasm.Grasshopper.Tests.Components;

// --- [FIXTURES] ------------------------------------------------------------------------

internal sealed class MatchingText : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x02a45264, 0x97a1, 0x4641, 0x96, 0xaf, 0x39, 0x45, 0x1c, 0xdd, 0x3f, 0xe6),
        new Func<string, string, bool>(Equals));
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

internal sealed class Quantities : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x2c185115, 0x8037, 0x43ba, 0xa4, 0x18, 0xd8, 0x89, 0xaf, 0x5e, 0x0d, 0x7a),
        static (Tree<int> counts, CancellationToken token) => counts.ConvertItems(static count => count * 2, token: token)) {
        Ports = static ports => ports.With<int>(Side.Input, "counts", static port => port with {
            Variability = AccessVariability.ItemsAndTwigsAndTrees,
            Rules = [new Rule<int>.Rectify(static count => count >= 0, static count => -count, nameof(Quantities))],
        }),
    };
}

internal sealed class Capacity : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x7a855fe6, 0x421f, 0x4b17, 0xb1, 0x29, 0x3c, 0xb2, 0xe5, 0x1b, 0x35, 0x66),
        static (UnitsNet.Volume volume) => volume.Liters.ToDouble());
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

internal sealed record Digits(Seq<int> Places);

internal sealed record Dial(Digits Number);

internal sealed class Dialed : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x474317fe, 0x37a5, 0x4e57, 0xa6, 0xa3, 0x67, 0xa2, 0xdd, 0x51, 0x7b, 0x61),
        static (Dial dial) => dial.Number.Places.Fold(0, static (number, digit) => 10 * number + digit)) {
        Ports = static ports => ports.With<int>(static (Dial dial) => dial.Number.Places,
            static port => port with { Default = Some(5), Placement = new Placement.Repeated(Minimum: 2, Maximum: 3) }),
    };
}

internal readonly union Extent(double, Point3d);

internal sealed class Reach : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x29d37958, 0x15be, 0x44d8, 0xb4, 0x6b, 0x80, 0xac, 0x7b, 0x95, 0x20, 0x81),
        static Extent (Extent extent) => extent switch {
            Point3d end => end.DistanceTo(Point3d.Origin),
            double distance => new Point3d(0, 0, distance),
        });
}

internal sealed class Girth : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x5d0c1b7e, 0x93a4, 0x4f62, 0x8e, 0x17, 0x2b, 0xc9, 0x40, 0xd6, 0x7f, 0x35),
        static (GeometricPrimitive shape) => shape is Revolution { Primitive: TruncatedCone cone } turned
            ? cone.Height * (cone.BottomRadius - cone.TopRadius) * turned.Angles.Length : 0d);
}

internal closed record Swing {
    public static Swing Level { get; } = new Plain(nameof(Level));

    private sealed record Plain(string Name) : Swing { public override string ToString() => Name; }

    internal sealed record Angle(double Radians) : Swing;
}

internal sealed class Bend : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0xb01725c7, 0x5072, 0x4b50, 0xa1, 0x23, 0xf0, 0x03, 0x2d, 0xf4, 0x23, 0xbb),
        static (Swing swing) => swing is Swing.Angle angle ? 2d * angle.Radians : -1d);
}

internal sealed class Reciprocal : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x4a3e3d36, 0x8b90, 0x42a3, 0xad, 0x8a, 0x3f, 0x49, 0x78, 0x61, 0xa1, 0xed),
        static (Seq<double> values) => values.Map(static value => Fault.Unless(value != 0, RhinoReason.Invalid, value).Map(_ => 1d / value)));
}

internal sealed class Rods : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x5b1d0a7e, 0x3c42, 0x4f0e, 0x9a, 0x61, 0x7d, 0x28, 0xe4, 0x13, 0x5c, 0x90),
        static (Seq<double> lengths) => new Shapes<Curve>(
            lengths.Filter(static length => length > 0d).Map(static Curve (length) => new LineCurve(Point3d.Origin, new Point3d(length, 0, 0))).Strict()) {
            Refused = lengths.Map(static (length, at) => (Source: at, Length: length)).Filter(static row => row.Length <= 0d)
                .Map<(Seq<int> At, Error Error)>(static row => (Seq(row.Source), Fault.Of(RhinoReason.OutOfRange, row.Length))).Strict(),
        });
}

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
public sealed class PortTests {

    // --- [INPUTS]

    [Fact]
    public Task ADelegateRestrictsItsInputsToTextEvenWhereItsMethodAcceptsAnyObject()
        => RhinoHost.RunAsync((
            from solved in DocumentSolutions.Solve<MatchingText>([Garden.TreeFromList(["A", "B"]), Garden.TreeFromList(["A", "b"])])
            from matches in IO.lift(solved.Output<bool>())
            from observed in IO.lift(() => {
                Assert.All(solved.Component.Parameters.Inputs, static input => Assert.IsType<IParameter<string>>(input, exactMatch: false));
                Assert.Equal([true, false], matches.AllItems);
            })
            select unit).Bracket());

    [Fact]
    public Task ARuleOnOneRecordsCountStopsOnlyItsIterationAndLeavesAnotherRecordsCountAlone()
        => RhinoHost.RunAsync((
            from solved in DocumentSolutions.Solve<Spacing>([Garden.TreeFromList([3, 0, 4]), Garden.TreeFromList([-2, 19, -7])])
            from gaps in IO.lift(solved.Output<int>())
            from observed in IO.lift(() => {
                Assert.Equal([-5, -11], gaps.NonNullItems);
                Assert.Contains(nameof(Frame), Assert.Single(Definition.Messages(solved.Report, MessageLevel.Error)).Text, StringComparison.Ordinal);
            })
            select unit).Bracket());

    [Fact]
    public Task RepairingATreeItemWarnsAndPreservesTheHoleAndMetadataBesideIt()
        => RhinoHost.RunAsync((
            from source in IO.lift(static () => Garden.TreeFromArrays(Paths.CreateConsecutive(2, new Grasshopper2.Data.Path(4), 0),
                [[2], [0, -3]], [[MetaData.Empty], [MetaData.Empty, new(("Piece", 17))]], [[false], [true, false]]))
            from solved in DocumentSolutions.Solve<Quantities>([source])
            from output in IO.lift(solved.Output<int>())
            from observed in IO.lift(() => {
                Assert.Equal(source.Paths, output.Paths);
                Assert.Equal([4, 6], output.NonNullItems);
                Assert.True(output.Twigs[1].NullAt(0));
                Assert.True(output.Twigs[1][1].Meta.Get("Piece", out int piece));
                Assert.Equal(17, piece);
                Assert.Contains(nameof(Quantities), Assert.Single(Definition.Messages(solved.Report, MessageLevel.Warning)).Text, StringComparison.Ordinal);
            })
            select unit).Bracket());

    [Theory]
    [InlineData(Access.Item)]
    [InlineData(Access.Twig)]
    public Task ATreeInputAcceptsTheUsersNarrowerAccessWithoutLosingTheValueOrItsMetadata(Access access)
        => RhinoHost.RunAsync((
            from graph in Definition.With<Quantities>(Garden.TreeFromList([3], [new(("Piece", 17))]))
            from changed in IO.lift(() => Assert.IsType<AbstractParameter>(graph.Component.Parameters.Input(0), exactMatch: false).OverrideAccess(access)).OnMainThread
            from report in graph.Document.Solve(SolutionMode.Headless)
            from observed in IO.lift(() => {
                Pear<int> pear = Assert.Single(Definition.Output<int>(graph.Component).NonNullPears);
                Assert.True(pear.Meta.Get("Piece", out int piece));
                Assert.Equal((6, 17), (pear.Item, piece));
            })
            select unit).Bracket());

    [Fact]
    public Task AUnitPinScalesAVolumeByTheCubeOfItsLengthUnit()
        => RhinoHost.RunAsync((
            from graph in Definition.With<Capacity>(Garden.TreeFromList([2_500_000d]))
            let units = new Grasshopper2.Parameters.Standard.UnitSystemPin()
            from pinned in graph.Document.Edit(("Measure", "Capacity"),
                DocumentEdit.Place(units, PointF.Empty),
                DocumentEdit.SetData(units, Garden.TreeFromList([new Grasshopper2.Parameters.Standard.UnitSystem(Rhino.UnitSystem.Millimeters)])),
                DocumentEdit.Pin(units, graph.Component))
            from litres in Definition.Solved<double>(graph)
            from observed in IO.lift(() => Assert.Equal(2.5, Assert.Single(litres), precision: 9))
            select unit).Bracket());

    [Fact]
    public Task AnAttachedPinSuppliesTheAllowanceUntilTheAttachmentIsUndone()
        => RhinoHost.RunAsync((
            from graph in Definition.With<CutLength>(Garden.TreeFromList([23]))
            let pin = Definition.Create<Allowance, IParameter>()
            from placed in graph.Document.Edit(("Place", nameof(Allowance)), DocumentEdit.Place(pin, PointF.Empty))
            from attached in graph.Document.Edit(("Attach", nameof(Allowance)), DocumentEdit.Pin(Assert.IsType<IPin>(pin, exactMatch: false), graph.Component))
            from pinned in Definition.Solved<int>(graph)
            from undone in graph.Document.Undo()
            from plain in Definition.Solved<int>(graph)
            from observed in IO.lift(() => Assert.Equal((Seq(16), Seq(21)), (pinned, plain)))
            select unit).Bracket());

    [Fact]
    public Task ADigitInsertedInTheMiddleKeepsItsNeighborsBetweenBothLimitsUntilItIsUndone()
        => RhinoHost.RunAsync((
            from graph in Definition.With<Dialed>(Garden.TreeFromList([2]), Garden.TreeFromList([7]))
            let digits = graph.Component
            from below in graph.Document.Edit(("Remove", "Digit"), DocumentEdit.RemoveParameter(digits, digits.Parameters.Input(0))).Try().Run().As()
            from inserted in graph.Document.Edit(("Insert", "Digit"), DocumentEdit.CreateParameter(digits, Side.Input, 1))
            from above in graph.Document.Edit(("Append", "Digit"), DocumentEdit.CreateParameter(digits, Side.Input, 3)).Try().Run().As()
            from expanded in Definition.Solved<int>(graph)
            from undone in graph.Document.Undo()
            from original in Definition.Solved<int>(graph)
            from observed in IO.lift(() => {
                Assert.Equal((digits.InstanceId, Side.Input, 0), Expect.FailedReason(below, RhinoReason.Declined).Subject);
                Assert.Equal((digits.InstanceId, Side.Input, 3), Expect.FailedReason(above, RhinoReason.Declined).Subject);
                Assert.Equal((Seq(257), Seq(27)), (expanded, original));
            })
            select unit).Bracket());

    // --- [CASES]

    [Fact]
    public Task APointOnItsSocketOfAUnionAnswersOnTheSocketOfALengthAlone()
        => RhinoHost.RunAsync((
            from solved in DocumentSolutions.Solve<Reach>([Garden.ITreeEmpty(), Garden.TreeFromList([new Point3d(3, 4, 12)])])
            from length in IO.lift(solved.Output<double>())
            from observed in IO.lift(() => {
                Assert.Equal(13d, Assert.Single(length.AllItems), precision: 12);
                Assert.True(solved.Component.Parameters.Output(1).State.Data.Tree() is null or { ItemCount: 0 });
            })
            select unit).Bracket());

    [Fact]
    public Task SupplyingBothUnionAlternativesIsAnErrorInsteadOfChoosingTheFirst()
        => RhinoHost.RunAsync((
            from solved in DocumentSolutions.Solve<Reach>([Garden.TreeFromList([17d]), Garden.TreeFromList([new Point3d(3, 4, 0)])])
            from observed in IO.lift(() => Assert.Contains(
                RhinoReason.Repeated.Message, Assert.Single(Definition.Messages(solved.Report, MessageLevel.Error)).Text, StringComparison.Ordinal))
            select unit).Bracket());

    [Fact]
    public Task ARecordInsideARecordCaseIsBuiltFromASocketPerMemberAndTheRestKeepTheirDefaults()
        => RhinoHost.RunAsync((
            from graph in Definition.With<Girth>()
            from filled in graph.Document.Edit(("Fill", "Cone"),
                Filled(graph.Component, "Plane", Garden.TreeFromList([Plane.WorldXY])),
                Filled(graph.Component, "Height", Garden.TreeFromList([4d])),
                Filled(graph.Component, "BottomRadius", Garden.TreeFromList([3d])),
                Filled(graph.Component, "TopRadius", Garden.TreeFromList([1d])))
            from girths in Definition.Solved<double>(graph)
            from observed in IO.lift(() => Assert.Equal([8d * double.Tau], girths))
            select unit).Bracket());

    [Fact]
    public Task ChoosingACaseShowsItsSocketBeforeTheNextSolveAndOneUndoBringsTheFormerCaseBack()
        => RhinoHost.RunAsync((
            from graph in Definition.With<Bend>()
            let inputs = Assert.IsType<ModularComponent>(graph.Component, exactMatch: false).ModularInputs
            let chooser = Assert.Single(inputs.AllParameters.OfType<IParameter<int>>())
            let radians = Assert.Single(inputs.AllParameters.OfType<IParameter<double>>())
            let shown = fun(() => inputs.IsVisible(inputs.IndexOf(radians)))
            from angled in graph.Document.Edit(("Choose", nameof(Swing.Angle)),
                DocumentEdit.SetData(chooser, Garden.TreeFromList([chooser.Presets[nameof(Swing.Angle)].Value])),
                DocumentEdit.SetData(radians, Garden.TreeFromList([0.25])))
            let first = shown()
            from angle in Definition.Solved<double>(graph)
            from straightened in graph.Document.Edit(("Choose", nameof(Swing.Level)),
                DocumentEdit.SetData(chooser, Garden.TreeFromList([chooser.Presets[nameof(Swing.Level)].Value])))
            let second = shown()
            from spine in Definition.Solved<double>(graph)
            from undone in graph.Document.Undo()
            let third = shown()
            from again in Definition.Solved<double>(graph)
            from observed in IO.lift(() => Assert.Equal(((true, Seq(0.5)), (false, Seq(-1d)), (true, Seq(0.5))), ((first, angle), (second, spine), (third, again))))
            select unit).Bracket());

    // --- [OUTPUTS]

    [Fact]
    public Task FailedListItemsLeaveNullHolesAndWarningsAtTheirOriginalIndices()
        => RhinoHost.RunAsync((
            from solved in DocumentSolutions.Solve<Reciprocal>([Garden.TreeFromList([0d, 4d, 0d, -2d])])
            from valid in IO.lift(solved.Report.Valid())
            from output in IO.lift(solved.Output<double>())
            from observed in IO.lift(() => {
                Twig<double> reciprocals = Assert.Single(output.AllTwigs);
                Assert.Equal([true, false, true, false], Enumerable.Range(0, reciprocals.LeafCount).Select(reciprocals.NullAt));
                Assert.Equal([0.25, -0.5], reciprocals.NonNullItems);
                Assert.Equal(["0", "2"], Definition.Messages(solved.Report, MessageLevel.Warning).Map(static warning => warning.Info));
            })
            select unit).Bracket());

    [Fact]
    public Task APartialResultWritesWhatWasMadeAndWarnsAtEachRefusedInput()
        => RhinoHost.RunAsync((
            from solved in DocumentSolutions.Solve<Rods>([Garden.TreeFromList([0d, 4d, -1d, 2d])])
            from rods in IO.lift(solved.Output<GeometryBase>())
            from observed in IO.lift(() => {
                Assert.Equal([4d, 2d], rods.AllItems.Select(static rod => Assert.IsType<LineCurve>(rod).GetLength()));
                Assert.Equal(["0", "2"], Definition.Messages(solved.Report, MessageLevel.Warning).Map(static warning => warning.Info));
            })
            select unit).Bracket());

    // --- [SETUP]

    private static DocumentEdit Filled(Component component, string member, ITree data)
        => DocumentEdit.SetData(Assert.Single(component.Parameters.Inputs, input => Wire.Keyed(input) == $"shape_Revolution_Primitive_TruncatedCone_{member}"), data);
}
