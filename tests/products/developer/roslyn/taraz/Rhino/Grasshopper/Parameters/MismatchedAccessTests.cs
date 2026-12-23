using Microsoft.CodeAnalysis.Testing;
using Taraz.Rhino;
using Taraz.Rhino.Grasshopper.Parameters;
using Xunit;

namespace Taraz.Tests.Rhino.Grasshopper.Parameters;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MismatchedAccessTests : CodeFixVerifier<MismatchedAccessRule, RhinoCodeFix, CSharpCodeFixTest<MismatchedAccessRule, RhinoCodeFix>, DefaultVerifier> {
    [Fact]
    public Task FluentConfigurationKeepsInheritedInputSlotsAtTheirDeclaredPositions()
        => VerifyAnalyzerAsync("""
        using Grasshopper2.Components;
        using Grasshopper2.Data;
        using Grasshopper2.Parameters;
        using Grasshopper2.UI;

        internal abstract class Numbers(bool metric) : Component(Nomen.Empty) {
            protected override void AddInputs(InputAdder inputs) {
                if (metric) inputs.AddNumber("Scale", "S", "Scale").Set(2d);
                else inputs.AddNumber("Factor", "F", "Factor", Access.Item).Presets.Add("Double", "Multiply by two", 2d);
                _ = inputs.AddNumber("Row", "R", "Row", Access.Twig).Set(3d, 5d);
                var grid = inputs.AddNumber("Grid", "G", "Grid", Access.Tree).Set(7d);
                grid.Presets.Add("Seed", "Initial value", 7d);
            }

            protected override void AddOutputs(OutputAdder outputs) { }
        }

        internal sealed class Reading(bool metric, IDataAccess other) : Numbers(metric) {
            protected override void Process(IDataAccess data) {
                IDataAccess alias = data;
                alias.{|#0:GetTree(0, out Tree<double> grid)|};
                alias.{|#1:GetItem(2 - 1, out double item)|};
                alias.{|#2:GetTwig(2, out Twig<double> row)|};
                data.GetItem(0, out double scale);
                data.GetTwig(1, out Twig<double> values);
                data.GetTree(2, out Tree<double> table);
                other.GetItem(1, out double external);
            }
        }
        """,
        Diagnostic("TRH0607").WithLocation(0).WithArguments("GetTree", 0, "Item", "GetItem"),
        Diagnostic("TRH0607").WithLocation(1).WithArguments("GetItem", 1, "Twig", "GetTwig"),
        Diagnostic("TRH0607").WithLocation(2).WithArguments("GetTwig", 2, "Tree", "GetTree"));

    [Fact]
    public Task AnUncertainSlotDoesNotHideTheNextDefiniteMismatch()
        => VerifyAnalyzerAsync("""
        using Grasshopper2.Components;
        using Grasshopper2.Parameters;
        using Grasshopper2.UI;

        internal sealed class Reading(bool many, int index) : Component(Nomen.Empty) {
            protected override void AddInputs(InputAdder inputs) {
                if (many) inputs.AddNumber("A", "A", "A", Access.Twig);
                else inputs.AddNumber("A", "A", "A", Access.Item);
                inputs.AddNumber("B", "B", "B", Access.Tree);
            }

            protected override void AddOutputs(OutputAdder outputs) { }

            protected override void Process(IDataAccess data) {
                data.GetItem(0, out double unknown);
                data.GetItem(index, out double dynamicIndex);
                data.{|TRH0607:GetItem(1, out double wrong)|};
            }
        }
        """);
}
