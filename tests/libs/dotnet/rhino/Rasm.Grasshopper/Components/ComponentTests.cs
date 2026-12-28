using System.Linq.Expressions;
using Grasshopper2.Components;
using Grasshopper2.Data;
using Grasshopper2.Parameters;
using Rasm.Grasshopper.Components;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Xunit;

namespace Rasm.Grasshopper.Tests.Components;

// --- [FIXTURES] ------------------------------------------------------------------------

internal sealed class VaryingShares : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x2995d932, 0xfd55, 0x462e, 0x88, 0x59, 0xb8, 0xbc, 0x51, 0xc0, 0xab, 0x31),
        static (Once<int> item, Once<Seq<int>> branch, Once<Tree<int>> tree) => item.Value + branch.Value.Count + tree.Value.ItemCount) {
        Ports = static ports => ports.With<int>(Side.Input, "tree", static port => port with { Variability = AccessVariability.ItemsAndTrees }),
    };
}

internal sealed class StaleRule : IDefined<ObjectDefinition> {
    internal static Expression<Func<Frame, int>> Member { get; } = static frame => frame.Count;

    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x47110ee3, 0x7648, 0x4f95, 0x81, 0x7f, 0xb9, 0x21, 0x69, 0x68, 0x86, 0x80),
        static (Grid grid) => grid.Count) {
        Ports = static ports => ports.With(Member, static port => port with { Rules = [new Rule<int>.Verify(static count => count > 0, nameof(Frame))] }),
    };
}

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ComponentTests {
    public static TheoryData<Hosted, RhinoReason, Seq<object?>> Refused
        => new() {
            { Hosting.Object<VaryingShares>(), RhinoReason.Mismatched, [
                (new GrasshopperIO.Name("item"), Access.Item),
                (new GrasshopperIO.Name("branch"), Access.Twig),
                (Side.Input, new GrasshopperIO.Name("tree"), Access.Tree, Access.Tree, AccessVariability.ItemsAndTrees),
            ] },
            { Hosting.Object<StaleRule>(), RhinoReason.Missing, [StaleRule.Member] },
        };

    [Theory]
    [MemberData(nameof(Refused), DisableDiscoveryEnumeration = true)]
    public Task ADeclarationThatCannotSolveIsRefusedBeforeItLoadsWithEachOfItsFaults(Hosted declaration, RhinoReason reason, Seq<object?> subjects)
        => RhinoHost.RunAsync(IO.lift(() => {
            Seq<Fault<RhinoReason>> faults = declaration.Check().RequireFailure().Failures<Fault<RhinoReason>>();
            Assert.All(faults, fault => Assert.Equal(Some(reason), fault.Reason));
            Assert.Equal(subjects, faults.Map(static fault => fault.Subject));
        }).OnMainThread);
}
