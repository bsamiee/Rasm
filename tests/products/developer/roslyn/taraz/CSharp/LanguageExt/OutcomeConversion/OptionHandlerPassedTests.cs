using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp.LanguageExt;
using Xunit;

namespace Taraz.Tests.CSharp.LanguageExt.OutcomeConversion;

public sealed class OptionHandlerPassedTests : CodeFixVerifier<OptionHandlerRule, CSharpCodeFix, CSharpCodeFixTest<OptionHandlerRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task EliminatingAnIdentityHandlerPreservesWhenTheFallbackRuns()
        => VerifyCodeFixAsync(
            """
        using LanguageExt;
        using static LanguageExt.Prelude;

        internal static class PassedThrough {
            internal static System.Linq.Expressions.Expression<System.Func<Fin<int>, int>> Quoted() =>
                value => value.Match(Succ: held => held, Fail: _ => 0);

            internal static string OptionLambda(Option<string> value, System.Func<string> read) => {|TRZ1008:value.Match(None: () => read(), Some: static held => held)|};
            internal static string OptionIdentity(Option<string> value) => {|TRZ1008:value.Match(Some: identity, None: static () => "fallback")|};
            internal static string OptionValue(Option<string> value) => {|TRZ1008:value.Match(Some: static held => held, None: "fallback")|};
            internal static int Succeeded(Fin<int> value) => {|TRZ1008:value.Match(Succ: static held => held, Fail: static _ => 0)|};
            internal static int EitherRight(Either<string, int> value) => {|TRZ1008:value.Match(Right: static held => held, Left: static _ => 0)|};
            internal static string EitherLeft(Either<string, int> value) => {|TRZ1008:value.Match(Right: static _ => "ok", Left: static left => left)|};
            internal static int Validated(Validation<string, int> value) => {|TRZ1008:value.Match(Succ: static held => held, Fail: static _ => 0)|};
            internal static int Tried(Try<int> value) => {|TRZ1008:value.Match(Succ: static held => held, Fail: static _ => 0)|};

            internal static object Widened(Option<string> value) => value.Match<object>(Some: static held => held, None: static () => "fallback");
            internal static string? NullableFallback(Option<string> value, string? fallback) => value.Match(Some: static held => held, None: () => fallback);
            internal static string Transformed(Option<string> value) => value.Match(Some: static held => held.Trim(), None: static () => "fallback");
        }
        """,
            """
        using LanguageExt;
        using static LanguageExt.Prelude;

        internal static class PassedThrough {
            internal static System.Linq.Expressions.Expression<System.Func<Fin<int>, int>> Quoted() =>
                value => value.Match(Succ: held => held, Fail: _ => 0);

            internal static string OptionLambda(Option<string> value, System.Func<string> read) => value.IfNone(() => read());
            internal static string OptionIdentity(Option<string> value) => value.IfNone(static () => "fallback");
            internal static string OptionValue(Option<string> value) => value.IfNone("fallback");
            internal static int Succeeded(Fin<int> value) => value.IfFail(static _ => 0);
            internal static int EitherRight(Either<string, int> value) => value.IfLeft(static _ => 0);
            internal static string EitherLeft(Either<string, int> value) => value.IfRight(static _ => "ok");
            internal static int Validated(Validation<string, int> value) => value.IfFail(static _ => 0);
            internal static int Tried(Try<int> value) => value.IfFail(static _ => 0);

            internal static object Widened(Option<string> value) => value.Match<object>(Some: static held => held, None: static () => "fallback");
            internal static string? NullableFallback(Option<string> value, string? fallback) => value.Match(Some: static held => held, None: () => fallback);
            internal static string Transformed(Option<string> value) => value.Match(Some: static held => held.Trim(), None: static () => "fallback");
        }
        """);
}
