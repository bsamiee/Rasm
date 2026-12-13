using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.LanguageExt;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ErrorMessageMatchTests : CSharpAnalyzerVerifier<ErrorMessageMatchAnalyzer> {
    [Fact]
    public Task FollowsTheMessageReachingClassification() => VerifyAnalyzerAsync(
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
                return {|#1:text.StartsWith("error:", StringComparison.Ordinal)|};
            }

            internal static bool Type(Exception error) => error is TimeoutException;
            internal static bool Unreachable(Exception error) => (true ? "OK" : error.Message) == "OK";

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
        Diagnostic().WithLocation(0).WithArguments("error"),
        Diagnostic().WithLocation(1).WithArguments("failure"),
        Diagnostic().WithLocation(2).WithArguments("error"));
}
