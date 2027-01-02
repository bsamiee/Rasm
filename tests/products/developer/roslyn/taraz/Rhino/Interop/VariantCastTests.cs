using Taraz.Rhino.Interop;
using Xunit;

namespace Taraz.Tests.Rhino.Interop;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class VariantCastTests : RhinoRuleTest<VariantCastRule> {
    [Fact]
    public Task ALocalStillHoldsABoxedVariantUntilTheValueIsConverted()
        => VerifyAnalyzerAsync("""
        using System;
        using System.Globalization;
        using Rhino.Render;

        internal abstract class Parameters : RenderMaterial {
            internal double Strength() {
                object value = base.GetParameter("strength");
                return {|#0:(double)value|};
            }

            internal double Converted() {
                object value = base.GetParameter("strength");
                return Convert.ToDouble(value, CultureInfo.InvariantCulture);
            }

            internal static double Custom(RenderContent content) => (double)content.GetParameter("strength");
            internal static double Unboxed(object value) => (double)value;
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("RenderContent.GetParameter", "(double)value"));

    [Fact]
    public Task NullableUnboxingCanSilentlyTurnAParameterIntoNull()
        => VerifyAnalyzerAsync("""
        using Rhino.Render;

        internal abstract class Parameters : RenderMaterial {
            internal double? Slot(string slot) {
                object value = base.GetChildSlotParameter(slot, "amount");
                return {|TRH0404:value as double?|};
            }

            internal static double? Local(RenderContent content, double fallback) {
                object value = content.GetParameter("amount");
                value = fallback;
                return value as double?;
            }
        }
        """);

    [Fact]
    public Task AnUnboxCanReadVariantsFromBothBranches()
        => VerifyAnalyzerAsync("""
        using Rhino.Render;

        internal abstract class Parameters : RenderMaterial {
            internal double Strength(bool textured) {
                object value;
                if (textured)
                    value = base.GetChildSlotParameter("texture", "strength");
                else
                    value = base.GetParameter("strength");
                return {|TRH0404:(double)value|};
            }
        }
        """);

    [Fact]
    public Task ExtraRequirementsCanForwardToACustomSlotReader()
        => VerifyAnalyzerAsync("""
        using Rhino.Render;

        internal abstract class Material : RenderMaterial {
            public override object GetChildSlotParameter(string parameter, string requirement) => 1;

            internal int Strength() => (int)GetExtraRequirementParameter("texture", "strength");
        }
        """);
}
