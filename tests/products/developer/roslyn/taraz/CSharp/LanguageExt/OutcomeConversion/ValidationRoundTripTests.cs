using Microsoft.CodeAnalysis;
using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp.LanguageExt;
using Xunit;

namespace Taraz.Tests.CSharp.LanguageExt.OutcomeConversion;

public sealed class ValidationRoundTripTests : CodeFixVerifier<ValidationRoundTripRule, CSharpCodeFix, CSharpCodeFixTest<ValidationRoundTripRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task NestedConversionsKeepTheChosenBranchAndEvaluateItOnce()
        => VerifyCodeFixAsync(
            """
        using LanguageExt;
        using LanguageExt.Common;

        internal static class ValidationRoundTrip {
            internal static Fin<int> Positive(int value) => value > 0 ? value : Error.New("negative");
            internal static Fin<int> Grouped(bool held, int value) => (held ? Positive(value) : Positive(-value)).ToValidation().{|TRZ1004:ToFin()|};
            internal static Fin<int> Repeated(int value) => Positive(value).ToValidation().{|TRZ1004:ToFin()|}.ToValidation().{|TRZ1004:ToFin()|};
            internal static Fin<int> Static(int value) => ValidationExtensions.{|TRZ1004:ToFin(Positive(value).ToValidation())|};
        }
        """,
            """
        using LanguageExt;
        using LanguageExt.Common;

        internal static class ValidationRoundTrip {
            internal static Fin<int> Positive(int value) => value > 0 ? value : Error.New("negative");
            internal static Fin<int> Grouped(bool held, int value) => held ? Positive(value) : Positive(-value);
            internal static Fin<int> Repeated(int value) => Positive(value);
            internal static Fin<int> Static(int value) => Positive(value);
        }
        """);

    [Fact]
    public Task DeletesARoundTripThroughApplyOrTraverseWithEveryInnerConversion()
        => VerifyCodeFixAsync(
            """
        using LanguageExt;
        using LanguageExt.Common;

        internal static class ValidationRoundTrip {
            internal static Fin<int> Positive(int value) => value > 0 ? value : Error.New("negative");
            internal static Fin<int> Sum(int left, int right) =>
                (Positive(left).ToValidation(), Positive(right).ToValidation()).Apply(static (first, second) => first + second).As().{|TRZ1004:ToFin()|};
            internal static Fin<Seq<int>> All(Seq<int> values) => values.Traverse(static value => Positive(value).ToValidation()).As().{|TRZ1004:ToFin()|};
            internal static Fin<int> Nested(Seq<int> values, int last) =>
                (values.Traverse(static value => Positive(value).ToValidation()).As(), Positive(last).ToValidation()).Apply(static (all, one) => all.Count + one).As()
                    .{|TRZ1004:ToFin()|};
            internal static Fin<Seq<int>> Queried(Seq<int> values) =>
                values.Traverse(value =>
                    (from first in Positive(value)
                     from second in Positive(first)
                     select second).ToValidation()).As().{|TRZ1004:ToFin()|};
        }
        """,
            """
        using LanguageExt;
        using LanguageExt.Common;

        internal static class ValidationRoundTrip {
            internal static Fin<int> Positive(int value) => value > 0 ? value : Error.New("negative");
            internal static Fin<int> Sum(int left, int right) =>
                (Positive(left), Positive(right)).Apply(static (first, second) => first + second).As();
            internal static Fin<Seq<int>> All(Seq<int> values) => values.Traverse(static value => Positive(value)).As();
            internal static Fin<int> Nested(Seq<int> values, int last) =>
                (values.Traverse(static value => Positive(value)).As(), Positive(last)).Apply(static (all, one) => all.Count + one).As();
            internal static Fin<Seq<int>> Queried(Seq<int> values) =>
                values.Traverse(value =>
                    from first in Positive(value)
                     from second in Positive(first)
                     select second).As();
        }
        """);

    [Fact]
    public Task ReportsWithoutAFixARoundTripAroundAComment()
        => new CSharpCodeFixTest<ValidationRoundTripRule, CSharpCodeFix> {
            TestCode = """
        using LanguageExt;

        internal static class ValidationRoundTrip {
            internal static Fin<int> Commented(Fin<int> value) => value.ToValidation(/* conversion */).{|TRZ1004:ToFin()|};
        }
        """,
            FixedState = { InheritanceMode = StateInheritanceMode.AutoInheritAll },
        }.RunAsync(TestContext.Current.CancellationToken);

    [Fact]
    public Task KeepsAValidationNotFromFinAndUserDefinedConversions()
        => VerifyAnalyzerAsync(
            """
        using System;
        using LanguageExt;
        using LanguageExt.Common;
        using LanguageExt.Traits;

        internal static class ValidationKept {
            internal static System.Linq.Expressions.Expression<Func<Fin<int>, Fin<int>>> Quoted() =>
                value => value.ToValidation().ToFin();

            internal static string Captured(Fin<int> value) => Describe(value.ToValidation().ToFin());
            private static string Describe(Fin<int> value, [System.Runtime.CompilerServices.CallerArgumentExpression(nameof(value))] string text = "") => text;

            internal static Fin<int> Positive(int value) => value > 0 ? value : Error.New("negative");
            internal static Validation<Error, int> Kept(int left, int right)
                => (Positive(left).ToValidation(), Positive(right).ToValidation()).Apply(static (first, second) => first + second).As();
            internal static Fin<int> Mixed(Validation<Error, int> held, int right)
                => (held, Positive(right).ToValidation()).Apply(static (first, second) => first + second).As().ToFin();
        }

        internal static class CustomConversions {
            internal static Fin<int> Preserved(Fin<int> value) => ToFin(ToValidation(value));
            internal static Validation<Error, int> ToValidation(Fin<int> value) => value.Map(static held => held + 1).ToValidation();
            internal static Fin<int> ToFin(Validation<Error, int> value) => value.ToFin().Map(static held => held * 2);
        }

        internal static class CustomComposition {
            internal static Fin<int> Paired(Fin<int> left, Fin<int> right) =>
                (left.ToValidation(), right.ToValidation()).Pretend(static (first, second) => first + second).As().ToFin();

            internal static K<Validation<Error>, int> Pretend(this (Validation<Error, int>, Validation<Error, int>) values, Func<int, int, int> apply) =>
                Validation.Success<Error, int>(apply(0, 0));
        }
        """);

    [Fact]
    public Task DeletesARoundTripInATopLevelStatement()
        => new CSharpCodeFixTest<ValidationRoundTripRule, CSharpCodeFix> {
            OutputKind = OutputKind.ConsoleApplication,
            TestCode = """
            LanguageExt.ValidationExtensions.{|TRZ1004:ToFin(LanguageExt.Fin.Succ(1).ToValidation())|};
            """,
            FixedCode = """
            LanguageExt.Fin.Succ(1);
            """,
        }.RunAsync(TestContext.Current.CancellationToken);
}
