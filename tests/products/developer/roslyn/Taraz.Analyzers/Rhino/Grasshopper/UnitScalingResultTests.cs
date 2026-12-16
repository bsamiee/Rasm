extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.Grasshopper;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class UnitScalingResultTests : CSharpAnalyzerVerifier<UnitScalingResultRule> {
    private const string Fixture = """
        using Grasshopper2.Components;
        using Grasshopper2.UI;
        using Rhino;

        internal abstract class Fixture : Component {
            protected Fixture() : base(Nomen.Empty) { }

            protected override void AddInputs(InputAdder inputs) { }

            protected override void AddOutputs(OutputAdder outputs) { }
        }

        """;

    [Fact]
    public Task ReportsAScalingResultBranchedOnDirectlyAndThroughALocal()
        => VerifyAnalyzerAsync(Fixture + """
        internal sealed class Scaled : Fixture {
            protected override void Process(IDataAccess access) {
                if (access.{|#0:GetUnitScaling(out double scale)|}) access.SetItem(0, scale);

                bool needed = access.{|#1:GetUnitScaling(UnitSystem.Meters, out double factor)|};
                if (!needed) return;

                access.SetItem(1, factor);
            }
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("GetUnitScaling"),
        Diagnostic().WithLocation(1).WithArguments("GetUnitScaling"));

    [Fact]
    public Task KeepsADroppedResultWithTheFactorApplied()
        => VerifyAnalyzerAsync(Fixture + """
        internal sealed class Scaled : Fixture {
            protected override void Process(IDataAccess access) {
                _ = access.GetUnitScaling(UnitSystem.Meters, out double scale);
                access.SetItem(0, 2.0 * scale);
            }
        }
        """);
}
