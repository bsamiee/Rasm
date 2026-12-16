extern alias rhino;

using rhino::Taraz.Analyzers.Rhino;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Rhino.RhinoCommon;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class VariantCastTests : CSharpAnalyzerVerifier<VariantCastRule> {
    [Fact]
    public Task ReportsAVariantParameterCastToAValueType() => VerifyAnalyzerAsync(
        """
        using Rhino.Render;

        internal static class Parameters {
            internal static double Strength(RenderContent content) => {|#0:(double)content.GetParameter("strength")|};
        }
        """,
        Diagnostic().WithLocation(0).WithArguments("RenderContent.GetParameter", """(double)content.GetParameter("strength")"""));

    [Fact]
    public Task KeepsAVariantParameterConvertedThroughItsConversion() => VerifyAnalyzerAsync(
        """
        using System;
        using System.Globalization;
        using Rhino.Render;

        internal static class Parameters {
            internal static double Strength(RenderContent content)
                => content.GetParameter("strength") is IConvertible held ? held.ToDouble(CultureInfo.InvariantCulture) : 0d;
        }
        """);
}
