extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon;

public sealed class VariantCastTests : CSharpAnalyzerVerifier<VariantCastRule> {
    [Fact]
    public Task ALocalStillHoldsABoxedVariantUntilTheValueIsConverted()
        => VerifyAnalyzerAsync("""
        using System;
        using System.Globalization;
        using Rhino.Render;

        internal static class Parameters {
            internal static double Strength(RenderContent content) {
                object value = content.GetParameter("strength");
                return {|#0:(double)value|};
            }

            internal static double Converted(RenderContent content) {
                object value = content.GetParameter("strength");
                return Convert.ToDouble(value, CultureInfo.InvariantCulture);
            }

            internal static double Unboxed(object value) => (double)value;
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("RenderContent.GetParameter", "(double)value"));

    [Fact]
    public Task NullableUnboxingCanSilentlyTurnAParameterIntoNull()
        => VerifyAnalyzerAsync("""
        using Rhino.Render;

        internal static class Parameters {
            internal static double? Slot(RenderContent content, string slot) {
                object value = content.GetChildSlotParameter(slot, "amount");
                return {|TRZ2046:value as double?|};
            }

            internal static double? Local(RenderContent content, double fallback) {
                object value = content.GetParameter("amount");
                value = fallback;
                return value as double?;
            }
        }
        """);
}
