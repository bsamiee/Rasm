using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Names;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class QualifiedNameTests : CSharpAnalyzerVerifier<QualifiedNameAnalyzer> {
    [Fact]
    public Task ReportsQualifiedNamesWithoutClashAndIgnoresClashingImportsNamespaceHeadersAndUsingDirectives() => VerifyAnalyzerAsync(
        """
        using System.Timers;

        namespace Sample.Outer.Inner {
            internal sealed record Color(int Value);

            internal static class Qualified {
                internal static {|#0:System.Collections.Immutable.ImmutableArray<int>|} Empty => [];
                internal static System.Drawing.Bitmap Blank => new(1, 1);
                internal static Timer Ticker => new();
                internal static System.Threading.Thread Current => System.Threading.Thread.CurrentThread;
            }
        }
        """,
        Diagnostic("TRZ3010").WithLocation(0).WithArguments("System.Collections.Immutable.ImmutableArray<int>", "System.Collections.Immutable", "ImmutableArray<int>"));

    [Fact]
    public Task ReportsQualifiedNameAroundShadowingParameterLocalOrTypeAndIgnoresUnrelatedSameNamedMethod() => VerifyAnalyzerAsync(
        """
        using LanguageExt;
        using static LanguageExt.Prelude;

        internal sealed class ImmutableArray;

        internal static class Painter {
            internal static int Bitmap(int size) => size;
            internal static System.Drawing.Bitmap Made(int size) => new(size, size);
            internal static Unit ParameterShadow(int unit) => {|#0:Prelude.unit|};
            internal static Unit LocalShadow() {
                int unit = 1;
                return unit > 0 ? {|#1:Prelude.unit|} : {|#2:Prelude.unit|};
            }
            internal static {|#3:System.Collections.Immutable.ImmutableArray<int>|} TypeShadow => [];
        }
        """,
        Diagnostic("TRZ3009").WithLocation(0).WithArguments("Prelude.unit", "int unit", "LanguageExt.Prelude"),
        Diagnostic("TRZ3009").WithLocation(1).WithArguments("Prelude.unit", "int unit", "LanguageExt.Prelude"),
        Diagnostic("TRZ3009").WithLocation(2).WithArguments("Prelude.unit", "int unit", "LanguageExt.Prelude"),
        Diagnostic("TRZ3009").WithLocation(3).WithArguments("System.Collections.Immutable.ImmutableArray<int>", "ImmutableArray", "System.Collections.Immutable"));

    [Fact]
    public Task ReportsRenamingAliasesWithTargetKindAndIgnoresSameNameAliases() => VerifyAnalyzerAsync(
        """
        {|#5:global using GlobalPair = (int A, int B);|}
        {|#0:global using GlobalBits = System.Drawing.Bitmap;|}
        {|#1:using Bits = System.Drawing.Bitmap;|}
        {|#2:using Files = System.IO;|}
        {|#3:using Act = System.Action;|}
        {|#4:using Single = (int Left, int Right);|}
        using IO = System.IO;
        {|#6:using Pair = (int First, int Second);|}
        using Timer = System.Timers.Timer;

        internal static class Aliased {
            internal static Single Once(Bits bits, GlobalBits globalBits, Files::Stream stream, IO::Stream sameName, Act act) =>
                stream is not null && sameName is not null && act is not null && globalBits.Width > 0 ? (bits.Width, bits.Height) : (0, 0);
            internal static GlobalPair GlobalOnce(GlobalPair pair) => pair;
            internal static Pair Swapped(Pair pair) => (pair.Second, pair.First);
            internal static Timer Ticking() => new();
        }
        """,
        Diagnostic("TRZ3014").WithLocation(0).WithArguments("GlobalBits", "type"),
        Diagnostic("TRZ3014").WithLocation(1).WithArguments("Bits", "type"),
        Diagnostic("TRZ3014").WithLocation(2).WithArguments("Files", "namespace"),
        Diagnostic("TRZ3014").WithLocation(3).WithArguments("Act", "delegate"),
        Diagnostic("TRZ3014").WithLocation(4).WithArguments("Single", "tuple"),
        Diagnostic("TRZ3014").WithLocation(5).WithArguments("GlobalPair", "tuple"),
        Diagnostic("TRZ3014").WithLocation(6).WithArguments("Pair", "tuple"));

    [Fact]
    public Task ReportsRedundantGlobalQualifiersAndSourceConflicts() => VerifyAnalyzerAsync(
        """
        namespace Open {
            internal static class Clock {
                internal static {|#0:global::System|}.DateTime Now => new();
            }
        }

        namespace Closed {
            internal sealed class System;

            internal static class Clock {
                internal static {|#1:global::System|}.DateTime Now => new();
            }
        }
        """,
        Diagnostic("TRZ3022").WithLocation(0).WithArguments("global::System"),
        Diagnostic("TRZ3022").WithLocation(1).WithArguments("global::System"));

    [Fact]
    public Task KeepsGlobalQualifierWhenTheHidingTypeBelongsToAReference() {
        CSharpAnalyzerTest<QualifiedNameAnalyzer> test = new() {
            TestCode = """
                namespace Vendor;
                internal static class Clock {
                    internal static global::System.DateTime UnixEpoch => new(1970, 1, 1);
                }
                """,
        };
        test.TestState.AdditionalProjects["Dependency"].Sources.Add("namespace Vendor; public sealed class System;");
        test.TestState.AdditionalProjectReferences.Add("Dependency");
        return VerifyAsync(test);
    }
}
