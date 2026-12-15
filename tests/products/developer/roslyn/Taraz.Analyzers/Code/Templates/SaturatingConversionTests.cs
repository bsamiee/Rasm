using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Templates;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class SaturatingConversionTests : CSharpCodeFixVerifier<TemplateRule> {
    [Fact]
    public Task ReportsAClampToTheTargetBoundsBeforeACast() => VerifyCodeFixAsync(
        """
        using System;

        internal static class Narrowing {
            internal static int Count(long total) => {|TRZ3127:(int)Math.Clamp(total, int.MinValue, int.MaxValue)|};

            internal static byte Channel(int level) => {|TRZ3127:(byte)int.Clamp(level, byte.MinValue, byte.MaxValue)|};
        }
        """,
        """
        using System;

        internal static class Narrowing {
            internal static int Count(long total) => int.CreateSaturating(total);

            internal static byte Channel(int level) => byte.CreateSaturating(level);
        }
        """);

    [Fact]
    public Task KeepsAClampToNarrowerBounds() => VerifyAnalyzerAsync(
        """
        using System;

        internal static class Narrowing {
            internal static int Channel(long total) => (int)Math.Clamp(total, 0, 255);
        }
        """);
}
