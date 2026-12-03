using Microsoft.CodeAnalysis.Testing;
using Rasm.Analyzers.Tests.Verifiers;
using Xunit;

namespace Rasm.Analyzers.Tests.Names;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class QualifiedNameTests : CSharpCodeFixVerifier<QualifiedNameAnalyzer, EmptyCodeFixProvider> {
    [Fact]
    public Task ReportsAQualifiedNameWhoseImportClashesWithNothingAndIgnoresOneWhoseImportWouldClash() => VerifyAnalyzerAsync(
        """
        using System.Timers;

        internal sealed record Color(int Value);

        internal static class Qualified {
            internal static {|RASM3010:System.Collections.Immutable.ImmutableArray<int>|} Empty => [];
            internal static System.Drawing.Bitmap Blank => new(1, 1);
            internal static Timer Ticker => new();
            internal static System.Threading.Thread Current => System.Threading.Thread.CurrentThread;
        }
        """);

    [Fact]
    public Task ReportsAQualifiedNameAroundAShadowingParameterAndIgnoresOneAroundAMethodOfTheSameName() => VerifyAnalyzerAsync(
        """
        using LanguageExt;
        using static LanguageExt.Prelude;

        internal static class Painter {
            internal static int Bitmap(int size) => size;
            internal static System.Drawing.Bitmap Made(int size) => new(size, size);
            internal static Unit Run(int unit) => {|RASM3009:Prelude.unit|};
        }
        """);

    [Fact]
    public Task ReportsAnAliasRenamingItsTargetAndIgnoresOneKeepingItsNameOrATupleReadTwice() => VerifyAnalyzerAsync(
        """
        {|RASM3014:using Bits = System.Drawing.Bitmap;|}
        {|RASM3014:using Single = (int Left, int Right);|}
        using Pair = (int First, int Second);
        using Timer = System.Timers.Timer;

        internal static class Aliased {
            internal static Single Once(Bits bits) => (bits.Width, bits.Height);
            internal static Pair Swapped(Pair pair) => (pair.Second, pair.First);
            internal static Timer Ticking() => new();
        }
        """);
}
