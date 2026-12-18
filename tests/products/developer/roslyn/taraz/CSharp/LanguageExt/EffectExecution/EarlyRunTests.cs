using Microsoft.CodeAnalysis.Testing;
using Taraz.CSharp.LanguageExt;
using Xunit;

namespace Taraz.Tests.CSharp.LanguageExt.EffectExecution;

public sealed class EarlyRunTests : CodeFixVerifier<EarlyRunRule, CSharpCodeFix, CSharpCodeFixTest<EarlyRunRule, CSharpCodeFix>, DefaultVerifier> {
    [Fact]
    public Task OnlyRunsInsideEffectsNeedTheOuterEnvironment()
        => VerifyAnalyzerAsync(
            """
        using LanguageExt;

        internal static class Composed {
            internal static IO<int> Bound(IO<int> source, IO<int> other) => source.Bind(value => IO.pure(value + {|TRZ1028:other.Run()|}));
            internal static IO<int> Lifted(IO<int> other) => IO.lift(() => {|TRZ1028:other.Run()|} + 1);
            internal static IO<int> Shared(IO<int> other) => IO.liftAsync(async env => await other.RunAsync(env) + 1);
            internal static IO<int> Dropped(IO<int> other) => IO.liftAsync(async env => await {|TRZ1028:other.RunAsync()|} + 1);
            internal static IO<int> Cancelable(IO<int> other) => IO.liftAsync(async env => await other.RunAsync(env.Token) + 1);
            internal static IO<int> Missing(IO<int> other) => IO.lift(env => {|TRZ1028:other.Run(default(EnvIO)!)|});
            internal static IO<int> Defaulted(IO<int> other) =>
                IO.liftAsync(async env => await {|TRZ1028:other.RunAsync(default(System.Threading.CancellationToken))|});
            internal static IO<int> Uncancelable(IO<int> other) =>
                IO.liftAsync(async env => await {|TRZ1028:other.RunAsync(System.Threading.CancellationToken.None)|});
            internal static int Host(IO<int> other) => other.Run();
        }
        """);
}
