using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp.LanguageExt;
using Xunit;

namespace Taraz.Tests.CSharp.LanguageExt.ErrorIdentity;

public sealed class ErrorMessageMatchTests : CodeFixVerifier<ErrorMessageMatchRule, CSharpCodeFix, CSharpCodeFixTest<ErrorMessageMatchRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task FollowsTheMessageReachingClassification()
        => VerifyAnalyzerAsync(
            """
        using System;
        using LanguageExt.Common;

        internal static class Failures {
            internal static bool Assigned(Exception error) {
                string text;
                text = error.Message;
                return {|#0:text.Trim() == "retry"|};
            }

            internal static bool Reassigned(Exception error) {
                string text = error.Message;
                text = "OK";
                return text == "OK";
            }

            internal static bool Branch(Error failure, bool fallback) {
                string text = "OK";
                if (fallback) text = $"error: {failure.Message}";
                return {|#1:text.EndsWith("retry", StringComparison.Ordinal)|};
            }

            internal static bool Appended(Exception error, string text, int repeats) {
                while (repeats-- > 0) text = $"{text}: {error.Message}";
                return {|TRZ1017:text.Contains("timeout", StringComparison.Ordinal)|};
            }

            internal static bool Equal(Error error, string input) => input.EndsWith("retry", StringComparison.Ordinal);
            internal static bool Unreachable(Exception error) => (true ? "OK" : error.Message) == "OK";
            internal static bool Blank(Exception error) => error.Message == "";
            internal static bool Empty(Error error) => error.Message.Equals("", StringComparison.Ordinal);

            internal static bool Dispatch(Error error) {
                {|#2:switch (error.Message) {
                    case "retry":
                        return true;
                    default:
                        return false;
                }|}
            }
        }
        """,
            Diagnostic("TRZ1017").WithLocation(0).WithArguments("error", "an `is` pattern on the exception type or the code its type declares"),
            Diagnostic("TRZ1017").WithLocation(1).WithArguments("failure", "`IsType<E>()`, `HasException<E>()`, or `HasCode(ErrorCodes.<code>)`"),
            Diagnostic("TRZ1017").WithLocation(2).WithArguments("error", "`IsType<E>()`, `HasException<E>()`, or `HasCode(ErrorCodes.<code>)`"));
}
