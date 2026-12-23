using Taraz.CSharp;
using Taraz.CSharp.LanguageExt;
using Xunit;

namespace Taraz.Tests.CSharp.LanguageExt.EffectExecution;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class FinInEffectTests : CSharpRuleTest<FinInEffectRule> {
    [Fact]
    public Task OnlyAnErrorAlternativeDuplicatesTheFailureChannel()
        => VerifyAnalyzerAsync(
            """
        using LanguageExt;
        using LanguageExt.Common;

        internal static class Loaded {
            internal static IO<Fin<int>> {|TNET0812:Load|}(Fin<int> value) => IO.pure(value);
            internal static IO<Either<Error, int>> {|TNET0812:Read|}(Either<Error, int> value) => IO.pure(value);
            internal static IO<Either<string, int>> Decode(Either<string, int> value) => IO.pure(value);
            internal static IO<Option<int>> Find(Option<int> value) => IO.pure(value);
        }
        """);

    [Fact]
    public Task OnlyTheDefiningPartialSignatureOwnsTheResultAndParameterFindings()
        => new CSharpCodeFixTest<FinInEffectRule, CSharpCodeFix> {
            TestState = { Sources = {
                ("/Body.cs", """
            using LanguageExt;

            internal static partial class Parser {
                internal static partial IO<Fin<int>> Decode(IO<Fin<int>> input) => input;
            }
            """),
                ("/Contract.cs", """
            using LanguageExt;

            internal static partial class Parser {
                internal static partial IO<Fin<int>> {|TNET0812:Decode|}(IO<Fin<int>> {|TNET0812:input|});
            }
            """),
            }, },
        }.RunAsync(TestContext.Current.CancellationToken);
}
