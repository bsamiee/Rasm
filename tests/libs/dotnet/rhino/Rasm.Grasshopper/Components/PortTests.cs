using System.Globalization;
using System.Linq.Expressions;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using CsCheck;
using Eto.Drawing;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Solutions;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling;
using Rasm.RhinoCommon.Modeling.Deformation;
using Xunit;

namespace Rasm.Grasshopper.Tests.Components;

// --- [FIXTURES] ------------------------------------------------------------------------

internal sealed class Reach : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x29d37958, 0x15be, 0x44d8, 0xb4, 0x6b, 0x80, 0xac, 0x7b, 0x95, 0x20, 0x81),
        static StretchReach (StretchReach extent) => extent switch {
            Point3d end => end.DistanceTo(Point3d.Origin),
            double distance => new Point3d(0, 0, distance),
        });
}

internal sealed class Girth : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x5d0c1b7e, 0x93a4, 0x4f62, 0x8e, 0x17, 0x2b, 0xc9, 0x40, 0xd6, 0x7f, 0x35),
        static (GeometricPrimitive shape) => shape switch {
            TruncatedCone cone => cone.Height * (cone.BottomRadius - cone.TopRadius),
            Revolution { Primitive: Sphere sphere } turned => sphere.Radius * turned.Angles.Length,
            Rectangle3d or Box or Sphere or Cylinder or Cone or Torus or Revolution => 0d,
        });

    internal static DocumentEdit Set(Component component, string path, ITree data)
        => DocumentEdit.SetData(Assert.Single(component.Parameters.Inputs, input => Wire.Keyed(input) == $"shape_{path}"), data);
}

internal sealed class Bend : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0xb01725c7, 0x5072, 0x4b50, 0xa1, 0x23, 0xf0, 0x03, 0x2d, 0xf4, 0x23, 0xbb),
        static (BendExtent extent) => extent switch {
            BendExtent.Angle angle => double.Cos(angle.Radians),
            BendExtent.Spine => -1d,
            BendExtent.ThroughPoint => 1d,
        });
}

internal sealed class Reciprocal : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x4a3e3d36, 0x8b90, 0x42a3, 0xad, 0x8a, 0x3f, 0x49, 0x78, 0x61, 0xa1, 0xed),
        static (Seq<double> values) => values.Map(static value => Fault.Unless(value != 0, RhinoReason.Invalid, value).Map(_ => 1d / value)));
}

internal sealed class Rods : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x5b1d0a7e, 0x3c42, 0x4f0e, 0x9a, 0x61, 0x7d, 0x28, 0xe4, 0x13, 0x5c, 0x90),
        static (Seq<double> lengths) => new Partial<Shapes<Curve>>(
            new Shapes<Curve>(lengths.Filter(static length => length > 0d).Map(static Curve (length) => new LineCurve(Point3d.Origin, new Point3d(length, 0, 0))).Strict()),
            lengths.Map(static (length, at) => (Source: at, Length: length)).Filter(static row => row.Length <= 0d)
                .Map<(int Source, Error Error)>(static row => (row.Source, Fault.Of(RhinoReason.OutOfRange, row.Length))).Strict()));
}

internal sealed class Offsets : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x3620913b, 0xe54a, 0x4388, 0xbb, 0xa3, 0x1c, 0x63, 0x14, 0x7f, 0x11, 0x0d),
        static (Seq<Iteration<int>> stations) => stations.Map(row => row.Input - stations[0].Input));
}

internal sealed class MatchingText : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x02a45264, 0x97a1, 0x4641, 0x96, 0xaf, 0x39, 0x45, 0x1c, 0xdd, 0x3f, 0xe6),
        new Func<string, string, bool>(Equals));
}

internal sealed class Capacity : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x7a855fe6, 0x421f, 0x4b17, 0xb1, 0x29, 0x3c, 0xb2, 0xe5, 0x1b, 0x35, 0x66),
        static (UnitsNet.Volume volume) => volume.Liters.ToDouble());
}

internal sealed class Quantities : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x2c185115, 0x8037, 0x43ba, 0xa4, 0x18, 0xd8, 0x89, 0xaf, 0x5e, 0x0d, 0x7a),
        static (Tree<int> counts, CancellationToken token) => counts.ConvertItems(static count => count * 2, token: token)) {
        Ports = static ports => ports.With<int>(Side.Input, ports.Inputs[0].Key, static port => port with {
            Variability = AccessVariability.ItemsAndTwigsAndTrees,
            Rules = [new Rule<int>.Rectify(static count => count >= 0, static count => -count, nameof(Quantities))],
        }),
    };
}

internal sealed class OrderedDigits : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x474317fe, 0x37a5, 0x4e57, 0xa6, 0xa3, 0x67, 0xa2, 0xdd, 0x51, 0x7b, 0x61),
        static (Seq<int> digits) => digits.Fold(0, static (number, digit) => 10 * number + digit)) {
        Ports = static ports => ports.With<int>(Side.Input, ports.Inputs[0].Key,
            static port => port with { Default = Some(5), Placement = new Placement.Repeated(Minimum: 2, Maximum: 3) }),
    };
}

internal sealed class SignedCount : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x47110ee3, 0x7648, 0x4f95, 0x81, 0x7f, 0xb9, 0x21, 0x69, 0x68, 0x86, 0x80),
        static (Grid value) => value) {
        Ports = static ports => ports.With<int>(static (Frame frame) => frame.Count,
            static port => port with { Rules = [new Rule<int>.Verify(static count => count > 0, nameof(Frame))] }),
    };
}

internal sealed record Bundle<T>(Seq<T> Items);

internal sealed class Stack : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x07674397, 0xfcf7, 0x42eb, 0x9f, 0x26, 0xe7, 0x84, 0x07, 0x39, 0xd1, 0x21),
        static (Bundle<int> stack) => stack.Items) {
        Ports = static ports => ports.With<int>(static (Bundle<int> stack) => stack.Items,
            static port => port with { Placement = new Placement.Repeated(Minimum: 2, Maximum: 3) }),
    };
}

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class PortTests {
    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task ADelegateRestrictsBothInputsToTextEvenWhenItsMethodAcceptsAnyObject()
        => RhinoHost.RunAsync((
            from graph in Definition.With<MatchingText>(Garden.TreeFromList(["A", "B"]), Garden.TreeFromList(["A", "b"]))
            from solved in DocumentSolutions.Solve(graph.Document, SolutionMode.Headless)
            from observed in IO.lift(() => {
                Assert.All(graph.Component.Parameters.Inputs, static input => Assert.IsType<IParameter<string>>(input, exactMatch: false));
                Assert.Equal([true, false], Definition.Output<bool>(graph.Component).AllItems);
            })
            select unit).Bracket());

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task AUnitPinScalesVolumeByTheCubeOfTheLengthConversion()
        => Gen.Int[1, 1000].Select(Gen.OneOf(
            (System: Rhino.UnitSystem.Millimeters, PerLitre: 1_000_000d),
            (System: Rhino.UnitSystem.Centimeters, PerLitre: 1_000d))).SampleAsync(static async (litres, scale) => {
                double measured = await RhinoHost.RunAsync((
                    from graph in Definition.With<Capacity>(Garden.TreeFromList([litres * scale.PerLitre]))
                    let units = new Grasshopper2.Parameters.Standard.UnitSystemPin()
                    from pinned in graph.Document.Edit(("Measure", "Capacity"),
                        DocumentEdit.Place(units, PointF.Empty),
                        DocumentEdit.SetData(units, Garden.TreeFromList([new Grasshopper2.Parameters.Standard.UnitSystem(scale.System)])),
                        DocumentEdit.Pin(units, graph.Component))
                    from solved in DocumentSolutions.Solve(graph.Document, SolutionMode.Headless)
                    select Assert.Single(Definition.Output<double>(graph.Component).AllItems)).Bracket());
                Assert.Equal(litres, measured, precision: 9);
            });

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task AWholeSolutionUsesOneOriginAcrossBranchesAndReturnsEachOffsetToItsOwnSite()
        => Gen.Int[-5000, 5000].Select(Gen.Int[1, 1000], Gen.Int[1, 1000]).SampleAsync(static async (origin, rise, fall) => {
            Tree<int> values = Garden.TreeFromArrays([[origin, origin + rise], [origin - fall]]);
            Tree<int> offsets = await RhinoHost.RunAsync((
                from graph in Definition.With<Offsets>(values)
                from solved in DocumentSolutions.Solve(graph.Document, SolutionMode.Headless)
                select Definition.Output<int>(graph.Component)).Bracket());
            Assert.Equal(values.Paths, offsets.Paths);
            Assert.Equal([0, rise], offsets.Twigs[0].NonNullItems);
            Assert.Equal(-fall, Assert.Single(offsets.Twigs[1].NonNullItems));
        });

    [Theory]
    [InlineData(Access.Item)]
    [InlineData(Access.Twig)]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task ATreeInputAcceptsTheUsersNarrowerAccessWithoutLosingTheValueOrItsMetadata(Access access)
        => RhinoHost.RunAsync((
            from graph in Definition.With<Quantities>(Garden.TreeFromList([3], [new(("Piece", 17))]))
            from changed in IO.lift(() => Assert.IsType<AbstractParameter>(graph.Component.Parameters.Input(0), exactMatch: false).OverrideAccess(access)).OnMainThread
            from report in DocumentSolutions.Solve(graph.Document, SolutionMode.Headless)
            from observed in IO.lift(() => {
                Pear<int> pear = Assert.Single(Definition.Output<int>(graph.Component).NonNullPears);
                Assert.True(pear.Meta.Get("Piece", out int piece));
                Assert.Equal((6, 17), (pear.Item, piece));
            })
            select unit).Bracket());

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task RepairingATreeItemWarnsAndPreservesTheHoleAndMetadataBesideIt()
        => RhinoHost.RunAsync((
            from source in IO.lift(static () => Garden.TreeFromArrays(Paths.CreateConsecutive(2, new Grasshopper2.Data.Path(4), 0),
                [[2], [0, -3]], [[MetaData.Empty], [MetaData.Empty, new(("Piece", 17))]], [[false], [true, false]]))
            from graph in Definition.With<Quantities>(source)
            from report in DocumentSolutions.Solve(graph.Document, SolutionMode.Headless)
            let output = Definition.Output<int>(graph.Component)
            from observed in IO.lift(() => {
                Assert.Equal(source.Paths, output.Paths);
                Assert.Equal([4, 6], output.NonNullItems);
                Assert.True(output.Twigs[1].NullAt(0));
                Assert.True(output.Twigs[1][1].Meta.Get("Piece", out int piece));
                Assert.Equal(17, piece);
                Assert.Contains(nameof(Quantities), Assert.Single(report.Messages, static row => row.Message.Level is MessageLevel.Warning).Message.Text, StringComparison.Ordinal);
            })
            select unit).Bracket());

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task APointPayloadProducesOnlyItsLengthOnTheOtherUnionPort()
        => ModelGrid.Point.SampleAsync(static async point => {
            double distance = await RhinoHost.RunAsync((
                from graph in Definition.With<Reach>()
                let target = Assert.Single(graph.Component.Parameters.Inputs.OfType<IParameter<Point3d>>())
                from assigned in graph.Document.Edit(("Set", "End"), DocumentEdit.SetData(target, Garden.TreeFromList([point])))
                from solved in DocumentSolutions.Solve(graph.Document, SolutionMode.Headless)
                let output = Assert.Single(graph.Component.Parameters.Outputs.OfType<IParameter<double>>())
                let unused = Assert.Single(graph.Component.Parameters.Outputs.OfType<IParameter<Point3d>>())
                from inspected in IO.lift(() => Assert.True(unused.State.Data.Tree() is null or { ItemCount: 0 }))
                select Assert.Single(Definition.Output<double>(graph.Component, graph.Component.Parameters.IndexOfOutput(output)).AllItems)).Bracket());
            double expected = double.Sqrt(point.X * point.X + point.Y * point.Y + point.Z * point.Z);
            Assert.Equal(expected, distance, tolerance: ModelGrid.Model.Absolute);
        });

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task SupplyingBothUnionAlternativesIsAnErrorInsteadOfChoosingTheFirst() {
        SolutionReport report = await RhinoHost.RunAsync((
            from graph in Definition.With<Reach>()
            let point = Assert.Single(graph.Component.Parameters.Inputs.OfType<IParameter<Point3d>>())
            let length = Assert.Single(graph.Component.Parameters.Inputs.OfType<IParameter<double>>())
            from assigned in graph.Document.Edit(("Set", "Extent"),
                DocumentEdit.SetData(point, Garden.TreeFromList([new Point3d(3, 4, 0)])),
                DocumentEdit.SetData(length, Garden.TreeFromList([17d])))
            from solved in DocumentSolutions.Solve(graph.Document, SolutionMode.Headless)
            select solved).Bracket());
        Assert.Contains(RhinoReason.Repeated.Message, Assert.Single(report.Messages, static row => row.Message.Level is MessageLevel.Error).Message.Text, StringComparison.Ordinal);
    }

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task ARecordCaseIsBuiltFromASocketForEachOfItsMembers()
        => RhinoHost.RunAsync((
            from graph in Definition.With<Girth>()
            from assigned in graph.Document.Edit(("Set", nameof(TruncatedCone)),
                Girth.Set(graph.Component, $"{nameof(TruncatedCone)}_{nameof(TruncatedCone.Plane)}", Garden.TreeFromList([Plane.WorldXY])),
                Girth.Set(graph.Component, $"{nameof(TruncatedCone)}_{nameof(TruncatedCone.Height)}", Garden.TreeFromList([4d])),
                Girth.Set(graph.Component, $"{nameof(TruncatedCone)}_{nameof(TruncatedCone.BottomRadius)}", Garden.TreeFromList([3d])),
                Girth.Set(graph.Component, $"{nameof(TruncatedCone)}_{nameof(TruncatedCone.TopRadius)}", Garden.TreeFromList([1d])))
            from solved in DocumentSolutions.Solve(graph.Document, SolutionMode.Headless)
            from observed in IO.lift(() => Assert.Equal(8d, Assert.Single(Definition.Output<double>(graph.Component).AllItems), precision: 12))
            select unit).Bracket());

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task ARecordCaseKeepsTheDefaultsOfMembersThatReceiveNothing()
        => RhinoHost.RunAsync((
            from graph in Definition.With<Girth>()
            from assigned in graph.Document.Edit(("Set", nameof(Revolution)),
                Girth.Set(graph.Component, $"{nameof(Revolution)}_{nameof(Revolution.Primitive)}_{nameof(Sphere)}", Garden.TreeFromList([new Sphere(Point3d.Origin, 2d)])))
            from solved in DocumentSolutions.Solve(graph.Document, SolutionMode.Headless)
            from observed in IO.lift(() => Assert.Equal(4d * double.Pi, Assert.Single(Definition.Output<double>(graph.Component).AllItems), precision: 12))
            select unit).Bracket());

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task ChoosingACaseUpdatesVisibilityBeforeSolvingAndOneUndoRestoresThePriorAngle()
        => RhinoHost.RunAsync((
            from graph in Definition.With<Bend>()
            let inputs = Assert.IsType<ModularComponent>(graph.Component, exactMatch: false).ModularInputs
            let chooser = Assert.Single(inputs.AllParameters.OfType<IParameter<int>>())
            let radians = Assert.Single(inputs.AllParameters.OfType<IParameter<double>>())
            let angle = chooser.Presets[nameof(BendExtent.Angle)].Value
            let spine = chooser.Presets[nameof(BendExtent.Spine)].Value
            from chosen in DocumentSolutions.Paused([], graph.Document.Edit(("Choose", nameof(BendExtent.Angle)),
                DocumentEdit.SetData(chooser, Garden.TreeFromList([angle])),
                DocumentEdit.SetData(radians, Garden.TreeFromList([double.Pi / 3]))))
            let visible = inputs.IsVisible(inputs.IndexOf(radians))
            from first in DocumentSolutions.Solve(graph.Document, SolutionMode.Headless)
            let cosine = Assert.Single(Definition.Output<double>(graph.Component).AllItems)
            from hidden in DocumentSolutions.Paused([], graph.Document.Edit(("Choose", nameof(BendExtent.Spine)),
                DocumentEdit.SetData(chooser, Garden.TreeFromList([spine]))))
            let concealed = !inputs.IsVisible(inputs.IndexOf(radians))
            from second in DocumentSolutions.Solve(graph.Document, SolutionMode.Headless)
            let straight = Assert.Single(Definition.Output<double>(graph.Component).AllItems)
            from reversed in IO.lift(graph.Document.Undo.Undo).OnMainThread
            from third in DocumentSolutions.Solve(graph.Document, SolutionMode.Headless)
            from observed in IO.lift(() => {
                Assert.True(visible);
                Assert.Equal(0.5, cosine, precision: 12);
                Assert.True(concealed);
                Assert.True(inputs.IsVisible(inputs.IndexOf(radians)));
                Assert.Equal(-1d, straight);
                Assert.Equal(0.5, Assert.Single(Definition.Output<double>(graph.Component).AllItems), precision: 12);
            })
            select unit).Bracket());

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task FailedListItemsLeaveNullHolesAndWarningsAtTheirOriginalIndices()
        => RhinoHost.RunAsync((
            from graph in Definition.With<Reciprocal>(Garden.TreeFromList([0d, 4d, 0d, -2d]))
            from report in DocumentSolutions.Solve(graph.Document, SolutionMode.Headless)
            let output = Assert.Single(Definition.Output<double>(graph.Component).AllTwigs)
            from observed in IO.lift(() => {
                Assert.Equal([true, false, true, false], Enumerable.Range(0, output.LeafCount).Select(output.NullAt));
                Assert.Equal([0.25, -0.5], output.NonNullItems);
                Assert.Equal([0, 2], report.Messages.Where(static row => row.Message.Level is MessageLevel.Warning)
                    .Select(static row => int.Parse(row.Message.Info, CultureInfo.InvariantCulture)));
            })
            from valid in IO.lift(report.Valid())
            select unit).Bracket());

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task APartialResultWritesWhatWasMadeAndWarnsAtEachRefusedInput()
        => RhinoHost.RunAsync((
            from graph in Definition.With<Rods>(Garden.TreeFromList([0d, 4d, -1d, 2d]))
            from report in DocumentSolutions.Solve(graph.Document, SolutionMode.Headless)
            from observed in IO.lift(() => {
                Assert.Equal([4d, 2d], Definition.Output<GeometryBase>(graph.Component).AllItems.Select(static rod => Assert.IsType<LineCurve>(rod).GetLength()));
                Assert.Equal([0, 2], report.Messages.Where(static row => row.Message.Level is MessageLevel.Warning)
                    .Select(static row => int.Parse(row.Message.Info, CultureInfo.InvariantCulture)));
            })
            from valid in IO.lift(report.Valid())
            select unit).Bracket());

    [Fact]
    public Task AStaleMemberRuleCannotSilentlyBindToAnotherRecordsCount()
        => RhinoHost.RunAsync(IO.lift(static () => {
            Fault<RhinoReason> failure = Expect.FailedReason(Hosting.Object<SignedCount>().Check(), RhinoReason.Missing);
            Expression<Func<Frame, int>> member = Assert.IsType<Expression<Func<Frame, int>>>(failure.Subject, exactMatch: false);
            Assert.Equal(nameof(Frame.Count), Assert.IsType<MemberExpression>(member.Body, exactMatch: false).Member.Name);
        }).OnMainThread);

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task ASequenceMemberCanDeclareRepeatedInputsWithoutChangingItsElementType()
        => RhinoHost.RunAsync((
            from graph in Definition.With<Stack>(Garden.TreeFromList([13]), Garden.TreeFromList([-7]))
            from solved in DocumentSolutions.Solve(graph.Document, SolutionMode.Headless)
            from observed in IO.lift(() => {
                Assert.Equal([Access.Item, Access.Item], graph.Component.Parameters.Inputs.Select(static input => Assert.IsType<IParameter<int>>(input, exactMatch: false).Access));
                Assert.Equal([13, -7], Assert.Single(Definition.Output<int>(graph.Component).AllTwigs).Items);
            })
            select unit).Bracket());

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task InsertingAMiddleDigitPreservesItsNeighboursAndBothLimitsThroughUndoAndRedo()
        => RhinoHost.RunAsync((
            from graph in Definition.With<OrderedDigits>(Garden.TreeFromList([2]), Garden.TreeFromList([7]))
            let document = graph.Document
            let digits = graph.Component
            from below in document.Edit(("Remove", "Digit"),
                DocumentEdit.RemoveParameter(digits, digits.Parameters.Input(0))).Try().Run().As()
            from inserted in document.Edit(("Insert", "Digit"),
                DocumentEdit.CreateParameter(digits, Side.Input, 1))
            from above in document.Edit(("Append", "Digit"),
                DocumentEdit.CreateParameter(digits, Side.Input, 3)).Try().Run().As()
            from first in DocumentSolutions.Solve(document, SolutionMode.Headless)
            let expanded = Assert.Single(Definition.Output<int>(digits).AllItems)
            from undo in IO.lift(document.Undo.Undo).OnMainThread
            from second in DocumentSolutions.Solve(document, SolutionMode.Headless)
            let original = Assert.Single(Definition.Output<int>(digits).AllItems)
            from redo in IO.lift(document.Undo.Redo).OnMainThread
            from third in DocumentSolutions.Solve(document, SolutionMode.Headless)
            from observed in IO.lift(() => {
                Assert.Equal((digits.InstanceId, Side.Input, 0), Expect.FailedReason(below, RhinoReason.Declined).Subject);
                Assert.Equal((digits.InstanceId, Side.Input, 3), Expect.FailedReason(above, RhinoReason.Declined).Subject);
                Assert.Equal((257, 27, 257), (expanded, original, Assert.Single(Definition.Output<int>(digits).AllItems)));
            })
            select unit).Bracket());
}
