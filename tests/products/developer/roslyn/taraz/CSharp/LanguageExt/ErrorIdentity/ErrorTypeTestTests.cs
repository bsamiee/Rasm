using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp.LanguageExt;
using Xunit;

namespace Taraz.Tests.CSharp.LanguageExt.ErrorIdentity;

public sealed class ErrorTypeTestTests : CodeFixVerifier<ErrorTypeTestRule, CSharpCodeFix, CSharpCodeFixTest<ErrorTypeTestRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task AnErrorMayContainSeveralFailuresUntilALeafHasBeenSelected()
        => VerifyAnalyzerAsync(
            """
        using System;
        using LanguageExt.Common;

        internal static class Classified {
            internal static bool Tested(Error error) => {|TRZ1003:error is Expected|};
            internal static int Bound(Error error) => {|TRZ1003:error is Expected expected|} ? expected.Code : 0;
            internal static int Cast(Error error) => ({|TRZ1003:(Expected)error|}).Code;
            internal static Type Kind(Error error) => {|TRZ1003:error.GetType()|};
            internal static Expected? Optional(Error error) => {|TRZ1003:error as Expected|};
            internal static string TypeMember(Error error) => nameof(error.GetType);
            internal static bool Aggregate(Error error) => error is ManyErrors;
            internal static bool HeadTested(Error error) => {|TRZ1003:error.Head is Expected|};
            internal static bool Boxed(object value) => value is Expected;
        }
        """);

    [Fact]
    public Task IgnoresARuntimeTypeReadOnlyAsText()
        => VerifyAnalyzerAsync(
            """
        using LanguageExt.Common;

        internal static class Tagged {
            internal static string Tag(Error error) => error.GetType().ToString();
        }
        """);

    [Fact]
    public Task IgnoresATypedHeadWhenThePatternPinsCountToOne()
        => VerifyAnalyzerAsync(
            """
        using LanguageExt.Common;

        internal static class Sole {
            internal static Expected? Single(Error error) => error is { Count: 1, Head: Expected expected } ? expected : null;
        }
        """);

    [Fact]
    public Task ReportsTypeTestsOnEntriesOfASequenceWhichCanHoldManyErrors()
        => VerifyAnalyzerAsync(
            """
        using System.Linq;
        using LanguageExt.Common;
        using static LanguageExt.Prelude;

        internal static class Iterated {
            internal static bool Leaves(Error error) => error.AsIterable().Where(static leaf => leaf.Code > 0).Any(static leaf => {|TRZ1003:leaf is Expected|});
            internal static bool Looped(Error error) {
                foreach (Error leaf in error.AsIterable())
                    if ({|TRZ1003:leaf is Expected|})
                        return true;
                return false;
            }
            internal static bool Wrapped(Error error) => Seq(error).Exists(static item => {|TRZ1003:item is Expected|});
            internal static bool Replaced(Error leaves, Error replacement) =>
                leaves.AsIterable().Select(_ => replacement).Any(static item => {|TRZ1003:item is Expected|});
        }
        """);

    [Fact]
    public Task ReportsSwitchArmsBeforeAManyErrorsArmAndIgnoresArmsAfterIt()
        => VerifyAnalyzerAsync(
            """
        using LanguageExt.Common;

        internal static class Dispatched {
            internal static int Aggregated(Error error) => error switch { ManyErrors => 0, Expected => 1, _ => 2 };
            internal static int Leading(Error error) => error switch { {|TRZ1003:Expected|} => 1, ManyErrors => 0, _ => 2 };
            internal static int Guarded(Error error, bool skip) =>
                error switch { ManyErrors when skip => 0, {|TRZ1003:Expected|} => 1, _ => 2 };
            internal static int Labelled(Error error) {
                switch (error) {
                    case {|TRZ1003:Expected|}:
                        return 1;
                    case ManyErrors:
                        return 0;
                    default:
                        return 2;
                }
            }
        }
        """);
}
