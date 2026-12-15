using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.LanguageExt;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class OptionHandlerPassedTests : CSharpCodeFixVerifier<OptionHandlerRule> {
    [Fact]
    public Task RewritesAMatchPassingOneCaseThroughToTheOneHandlerMember() => VerifyCodeFixAsync(
        """
        using LanguageExt;
        using static LanguageExt.Prelude;

        internal static class PassedThrough {
            internal static string OptionLambda(Option<string> value) => {|#0:value.Match(Some: static held => held, None: static () => "fallback")|};
            internal static string OptionIdentity(Option<string> value) => {|#1:value.Match(Some: identity, None: static () => "fallback")|};
            internal static string OptionValue(Option<string> value) => {|#2:value.Match(Some: static held => held, None: "fallback")|};
            internal static int Succeeded(Fin<int> value) => {|#3:value.Match(Succ: static held => held, Fail: static _ => 0)|};
            internal static int EitherRight(Either<string, int> value) => {|#4:value.Match(Right: static held => held, Left: static _ => 0)|};
            internal static string EitherLeft(Either<string, int> value) => {|#5:value.Match(Right: static _ => "ok", Left: static left => left)|};
            internal static int Validated(Validation<string, int> value) => {|#6:value.Match(Succ: static held => held, Fail: static _ => 0)|};
            internal static int Tried(Try<int> value) => {|#7:value.Match(Succ: static held => held, Fail: static _ => 0)|};

            internal static object Widened(Option<string> value) => value.Match<object>(Some: static held => held, None: static () => "fallback");
            internal static string? NullableFallback(Option<string> value, string? fallback) => value.Match(Some: static held => held, None: () => fallback);
            internal static string Transformed(Option<string> value) => value.Match(Some: static held => held.Trim(), None: static () => "fallback");
        }
        """,
        [
            Diagnostic("TRZ1008").WithLocation(0).WithArguments("Match", "Some", """value.IfNone(static () => "fallback")"""),
            Diagnostic("TRZ1008").WithLocation(1).WithArguments("Match", "Some", """value.IfNone(static () => "fallback")"""),
            Diagnostic("TRZ1008").WithLocation(2).WithArguments("Match", "Some", """value.IfNone("fallback")"""),
            Diagnostic("TRZ1008").WithLocation(3).WithArguments("Match", "Succ", "value.IfFail(static _ => 0)"),
            Diagnostic("TRZ1008").WithLocation(4).WithArguments("Match", "Right", "value.IfLeft(static _ => 0)"),
            Diagnostic("TRZ1008").WithLocation(5).WithArguments("Match", "Left", """value.IfRight(static _ => "ok")"""),
            Diagnostic("TRZ1008").WithLocation(6).WithArguments("Match", "Succ", "value.IfFail(static _ => 0)"),
            Diagnostic("TRZ1008").WithLocation(7).WithArguments("Match", "Succ", "value.IfFail(static _ => 0)"),
        ],
        """
        using LanguageExt;
        using static LanguageExt.Prelude;

        internal static class PassedThrough {
            internal static string OptionLambda(Option<string> value) => value.IfNone(static () => "fallback");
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
