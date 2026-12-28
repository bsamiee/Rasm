using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Parameters;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Solutions;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Xunit;

namespace Rasm.Grasshopper.Tests.Components;

// --- [FIXTURES] ------------------------------------------------------------------------

internal sealed class SharedItem : IDefined<ObjectDefinition> {
    static ObjectDefinition IDefined<ObjectDefinition>.Definition { get; } = new ComponentDefinition(
        new(0x2995d932, 0xfd55, 0x462e, 0x88, 0x59, 0xb8, 0xbc, 0x51, 0xc0, 0xab, 0x31),
        static (Once<int> value) => value.Value);
}

internal sealed class SharedTwig : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x6f3c8a12, 0x4b7e, 0x4d91, 0x9a, 0x05, 0x3e, 0x62, 0xc1, 0x7d, 0x88, 0x4f),
        static (Once<Seq<int>> value) => value.Value);
}

internal sealed class VariableScale : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x8d28f3d6, 0x39e0, 0x4c68, 0xa8, 0x86, 0x36, 0xf3, 0x87, 0x5e, 0x8e, 0xd4),
        static (Once<Tree<int>> scale) => scale.Value) {
        Ports = static ports => ports.With<int>(Side.Input, ports.Inputs[0].Key, static port => port with { Variability = AccessVariability.ItemsAndTrees }),
    };
}

internal sealed class Stations : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0xa366669e, 0xf63a, 0x431d, 0xb1, 0x86, 0x9a, 0xb8, 0x22, 0x4c, 0xb0, 0xe2),
        static (int station, Once<Tree<int>> scale, Once<Tree<int>> offset) =>
            station * scale.Value.NonNullItems.Sum() + offset.Value.NonNullItems.Sum());
}

// --- [TESTS] ---------------------------------------------------------------------------

[Collection(typeof(Grasshopper2PlugIn))]
public sealed class IterationTests {
    public static TheoryData<Hosted, object> VaryingInputs
        => new() {
            { Hosting.Object<SharedItem>(), (new GrasshopperIO.Name("value"), Access.Item) },
            { Hosting.Object<SharedTwig>(), (new GrasshopperIO.Name("value"), Access.Twig) },
            { Hosting.Object<VariableScale>(), (Side.Input, new GrasshopperIO.Name("scale"), Access.Tree, Access.Tree, AccessVariability.ItemsAndTrees) },
        };

    [Theory]
    [MemberData(nameof(VaryingInputs), DisableDiscoveryEnumeration = true)]
    public Task ASharedInputRefusesTheAccessThatWouldVaryBetweenIterations(Hosted declaration, object subject)
        => RhinoHost.RunAsync(IO.lift(() => {
            Fault<RhinoReason> refusal = Assert.IsType<Hosted.Object>(declaration).Host().RequireFailure().Single<Fault<RhinoReason>>();
            Assert.Equal(Some(RhinoReason.Mismatched), refusal.Reason);
            Assert.Equal(subject, refusal.Subject);
        }));

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task SameTypedSharedInputsStayDistinctAcrossIterationsAndAreReadAgainOnTheNextSolution()
        => RhinoHost.RunAsync((
            from graph in Definition.With<Stations>(Garden.TreeFromList([2, -3, 5]), Garden.TreeFromArrays([[4], [3]]), Garden.TreeFromList([11]))
            from first in DocumentSolutions.Solve(graph.Document, SolutionMode.Headless)
            from observed in IO.lift(() => Assert.Equal([25, -10, 46], Definition.Output<int>(graph.Component).AllItems))
            from changed in DocumentEdit.Apply(graph.Document, ("Change", "Scale"),
                new DocumentEdit.Assign(graph.Component.Parameters.Input(1), Garden.TreeFromList([-2])))
            from second in DocumentSolutions.Solve(graph.Document, SolutionMode.Headless)
            from refreshed in IO.lift(() => Assert.Equal([7, 17, 1], Definition.Output<int>(graph.Component).AllItems))
            select unit).Bracket());

    [Fact]
    public async Task ParallelItemFailuresRetainTheirOriginalIndicesAndCausesEvenWhenValuesRepeat() {
        Error failures = await Solving.Each([4, 0, -2, 1, 0], static value => value switch {
            0 => IO.fail<int>(Fault.Of(RhinoReason.Missing, value)),
            < 0 => IO.fail<int>(Fault.Of(RhinoReason.OutOfRange, value)),
            _ => IO.pure(value),
        }).RequireFailureAsync();
        Assert.Equal([(1, RhinoReason.Missing), (2, RhinoReason.OutOfRange), (4, RhinoReason.Missing)],
            failures.Failures<Fault<RhinoReason>>().Map(static failure => {
                Assert.Equal(Some(RhinoReason.Failed), failure.Reason);
                Fault<RhinoReason> cause = Assert.IsType<Fault<RhinoReason>>(Assert.Single(failure.Inner.ToSeq()));
                return (Assert.Single(failure.Index.ToSeq()), Assert.Single(cause.Reason.ToSeq()));
            }));
    }
}
