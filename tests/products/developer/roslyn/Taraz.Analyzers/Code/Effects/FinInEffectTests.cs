using Taraz.Analyzers.Code;
using Taraz.Analyzers.Tests.Verifiers;
using Xunit;

namespace Taraz.Analyzers.Tests.Code.Effects;

public sealed class FinInEffectTests : CSharpAnalyzerVerifier<FinInEffectRule> {
    [Fact]
    public Task OnlyAnErrorAlternativeDuplicatesTheFailureChannel() => VerifyAnalyzerAsync(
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
    public Task OnlyTheDefiningPartialSignatureOwnsTheResultAndParameterFindings() => VerifyAsync(new() {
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
    });
}
