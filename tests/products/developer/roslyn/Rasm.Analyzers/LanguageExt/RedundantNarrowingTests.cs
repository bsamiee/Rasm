using Rasm.Analyzers.CodeFixes;
using Rasm.Analyzers.Tests.Verifiers;
using Xunit;

namespace Rasm.Analyzers.Tests.LanguageExt;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class RedundantNarrowingTests : CSharpCodeFixVerifier<RedundantNarrowingAnalyzer, LanguageExtCodeFix> {
    [Fact]
    public Task DeletesAsOnAConcreteValueAndKeepsTraitAndUserDefinedAs() => VerifyCodeFixAsync(
        """
        using LanguageExt;
        using LanguageExt.Traits;

        internal static class Sample {
            internal static Fin<int> Narrow(Fin<int> value) => value.{|RASM1007:As()|};
            internal static Option<int> Traited(K<Option, int> value) => value.As();
            internal static Fin<int> Widened(Fin<int>.Succ value) => value.As();
        }

        namespace Custom {
            internal static class CustomNarrowing {
                internal static Fin<int> Preserve(Fin<int> value) => value.As();

                internal static Fin<int> As(this K<Fin, int> value) => ((Fin<int>)value).Map(static held => held + 99);
            }
        }
        """,
        """
        using LanguageExt;
        using LanguageExt.Traits;

        internal static class Sample {
            internal static Fin<int> Narrow(Fin<int> value) => value;
            internal static Option<int> Traited(K<Option, int> value) => value.As();
            internal static Fin<int> Widened(Fin<int>.Succ value) => value.As();
        }

        namespace Custom {
            internal static class CustomNarrowing {
                internal static Fin<int> Preserve(Fin<int> value) => value.As();

                internal static Fin<int> As(this K<Fin, int> value) => ((Fin<int>)value).Map(static held => held + 99);
            }
        }
        """);
}
