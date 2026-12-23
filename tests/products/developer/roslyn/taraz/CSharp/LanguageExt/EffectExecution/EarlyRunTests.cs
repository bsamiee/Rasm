using Taraz.CSharp.LanguageExt;
using Xunit;

namespace Taraz.Tests.CSharp.LanguageExt.EffectExecution;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class EarlyRunTests : CSharpRuleTest<CancellationRule> {
    [Fact]
    public Task OnlyRunsInsideEffectsNeedTheOuterEnvironment()
        => VerifyAnalyzerAsync(
            """
        using LanguageExt;

        internal static class Composed {
            internal static IO<int> Bound(IO<int> source, IO<int> other) => source.Bind(value => IO.pure(value + {|TNET0904:other.Run()|}));
            internal static IO<int> Lifted(IO<int> other) => IO.lift(() => {|TNET0904:other.Run()|} + 1);
            internal static IO<int> Shared(IO<int> other) => IO.liftAsync(async env => await other.RunAsync(env) + 1);
            internal static IO<int> Dropped(IO<int> other) => IO.liftAsync(async env => await {|TNET0904:other.RunAsync()|} + 1);
            internal static IO<int> Cancelable(IO<int> other) => IO.liftAsync(async env => await other.RunAsync(env.Token) + 1);
            internal static IO<int> Missing(IO<int> other) => IO.lift(env => {|TNET0904:other.Run(default(EnvIO)!)|});
            internal static IO<int> Defaulted(IO<int> other) =>
                IO.liftAsync(async env => await {|TNET0904:other.RunAsync(default(System.Threading.CancellationToken))|});
            internal static IO<int> Uncancelable(IO<int> other) =>
                IO.liftAsync(async env => await {|TNET0904:other.RunAsync(System.Threading.CancellationToken.None)|});
            internal static int Host(IO<int> other) => other.Run();
        }
        """);
}
