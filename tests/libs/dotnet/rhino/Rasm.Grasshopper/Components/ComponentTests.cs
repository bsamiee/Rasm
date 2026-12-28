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

internal sealed class KeptSolve : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0xc27e4f19, 0x5a83, 0x4d06, 0xb2, 0x6a, 0xe1, 0x9c, 0x74, 0x3b, 0x50, 0xf8),
        static (int panel, Solving at) => panel + at.Index) { KeepsIterations = true };
}

internal sealed class RefinedUnderSolveToken : IDefined<ObjectDefinition> {
    public static ObjectDefinition Definition { get; } = new ComponentDefinition(
        new(0x08b5d7a2, 0xe36f, 0x4812, 0x8c, 0xd9, 0x27, 0xf4, 0x1a, 0x85, 0x6e, 0xb0),
        static (int panel, CancellationToken token) => new Refined<int>(IO.pure(panel), held => IO.lift(() => token.IsCancellationRequested ? 0 : held)));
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
            { Hosting.Object<KeptSolve>(), RhinoReason.Unsupported, [(typeof(KeptSolve), nameof(ComponentDefinition.KeepsIterations))] },
            { Hosting.Object<RefinedUnderSolveToken>(), RhinoReason.Unsupported, [(typeof(RefinedUnderSolveToken), nameof(ComponentDefinition.KeepsIterations))] },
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
