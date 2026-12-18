using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp.LanguageExt;
using Xunit;

namespace Taraz.Tests.CSharp.LanguageExt.EffectExecution;

public sealed class FinInEffectTests : CodeFixVerifier<FinInEffectRule, CSharpCodeFix, CSharpCodeFixTest<FinInEffectRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task OnlyAnErrorAlternativeDuplicatesTheFailureChannel()
        => VerifyAnalyzerAsync(
            """
        using LanguageExt;
        using LanguageExt.Common;

        internal static class Loaded {
            internal static IO<Fin<int>> {|TRZ1019:Load|}(Fin<int> value) => IO.pure(value);
            internal static IO<Either<Error, int>> {|TRZ1019:Read|}(Either<Error, int> value) => IO.pure(value);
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
                internal static partial IO<Fin<int>> {|TRZ1019:Decode|}(IO<Fin<int>> {|TRZ1019:input|});
            }
            """),
            }, },
        }.RunAsync(TestContext.Current.CancellationToken);
}
