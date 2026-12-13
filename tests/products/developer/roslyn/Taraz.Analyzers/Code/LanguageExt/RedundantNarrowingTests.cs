using Taraz.Analyzers.Code;
using Taraz.Analyzers.CodeFixes.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.LanguageExt;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class RedundantNarrowingTests : CSharpCodeFixVerifier<RedundantNarrowingAnalyzer, LanguageExtCodeFix> {
    [Fact]
    public Task DeletesAsUnaryPlusAndRightShiftLowerOnConcreteValuesAndKeepsTraitWidenedAndUserDefinedForms() => VerifyCodeFixAsync(
        """
        using LanguageExt;
        using LanguageExt.Traits;
        using static LanguageExt.Prelude;

        internal static class Sample {
            internal static Fin<int> NarrowedAs(Fin<int> value) => value.{|#0:As()|};
            internal static Option<int> NarrowedPlus(Option<int> value) => {|#1:+value|};
            internal static Seq<int> NarrowedLower(Seq<int> value) => {|#2:value >> lower|};
            internal static Option<int> TraitedAs(K<Option, int> value) => value.As();
            internal static Option<int> TraitedPlus(K<Option, int> value) => +value;
            internal static Option<int> TraitedLower(K<Option, int> value) => value >> lower;
            internal static Fin<int> Widened(Fin<int>.Succ value) => value.As();
        }

        namespace Custom {
            internal static class CustomNarrowing {
                internal static Fin<int> Preserve(Fin<int> value) => value.As();

                internal static Fin<int> As(this K<Fin, int> value) => ((Fin<int>)value).Map(static held => held + 99);
            }
        }
        """,
        [
            Diagnostic().WithLocation(0).WithArguments("value.As()", "Fin<int>", "value"),
            Diagnostic().WithLocation(1).WithArguments("+value", "Option<int>", "value"),
            Diagnostic().WithLocation(2).WithArguments("value >> lower", "Seq<int>", "value"),
        ],
        """
        using LanguageExt;
        using LanguageExt.Traits;
        using static LanguageExt.Prelude;

        internal static class Sample {
            internal static Fin<int> NarrowedAs(Fin<int> value) => value;
            internal static Option<int> NarrowedPlus(Option<int> value) => value;
            internal static Seq<int> NarrowedLower(Seq<int> value) => value;
            internal static Option<int> TraitedAs(K<Option, int> value) => value.As();
            internal static Option<int> TraitedPlus(K<Option, int> value) => +value;
            internal static Option<int> TraitedLower(K<Option, int> value) => value >> lower;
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
