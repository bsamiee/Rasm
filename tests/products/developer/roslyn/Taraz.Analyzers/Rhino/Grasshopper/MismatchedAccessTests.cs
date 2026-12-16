extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.Grasshopper;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class MismatchedAccessTests : CSharpAnalyzerVerifier<MismatchedAccessRule> {
    private const string Fixture = """
        using Grasshopper2.Components;
        using Grasshopper2.Data;
        using Grasshopper2.Parameters;
        using Grasshopper2.UI;

        internal abstract class Fixture : Component {
            protected Fixture() : base(Nomen.Empty) { }

            protected override void AddInputs(InputAdder inputs) {
                inputs.AddNumber("Value", "V", "Value to scale");
                inputs.AddNumber("Values", "Vs", "Values to sum", Access.Twig);
            }

            protected override void AddOutputs(OutputAdder outputs) { }
        }

        """;

    [Fact]
    public Task ReportsAnItemReadOfATwigInput()
        => VerifyAnalyzerAsync(Fixture + """
        internal sealed class Reading : Fixture {
            protected override void Process(IDataAccess access) => access.{|#0:GetItem(1, out double value)|};
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("GetItem", 1, "Twig", "GetTwig"));

    [Fact]
    public Task ReportsAnItemReadOfATwigInputAddedAfterAConditionalInput()
        => VerifyAnalyzerAsync("""
        using Grasshopper2.Components;
        using Grasshopper2.Data;
        using Grasshopper2.Parameters;
        using Grasshopper2.UI;

        internal sealed class Reading : Component {
            private static readonly bool s_scaled = System.Environment.ProcessorCount > 1;

            public Reading() : base(Nomen.Empty) { }

            protected override void AddInputs(InputAdder inputs) {
                if (s_scaled) inputs.AddNumber("Value", "V", "Value to scale");
                else inputs.AddNumber("Value", "V", "Value to keep", Access.Item);
                inputs.AddNumber("Values", "Vs", "Values to sum", Access.Twig);
            }

            protected override void AddOutputs(OutputAdder outputs) { }

            protected override void Process(IDataAccess access) => access.{|#0:GetItem(1, out double value)|};
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("GetItem", 1, "Twig", "GetTwig"));

    [Fact]
    public Task KeepsReadsMatchingTheDeclarationAndAComputedIndex()
        => VerifyAnalyzerAsync(Fixture + """
        internal sealed class Reading(int index) : Fixture {
            protected override void Process(IDataAccess access) {
                access.GetItem(0, out double value);
                access.GetTwig(1, out Twig<double> values);
                access.GetItem(index, out double chosen);
            }
        }
        """);
}
