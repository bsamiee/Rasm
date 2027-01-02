using Taraz.CSharp.LanguageExt;
using Xunit;

namespace Taraz.Tests.CSharp.LanguageExt;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class BlockingInitializerTests : CSharpRuleTest<BlockingInitializerRule> {
    [Fact]
    public Task AFactoryRunsTheBoundEffectAndLeavesTheProjectionDeferred()
        => VerifySourceAsync("""
            using System;
            using System.Threading.Tasks;
            using LanguageExt;

            internal static class Startup {
                private static IO<int> Located(IO<int> input) => input.MapFail(error => error);
                private static IO<int> Open() => Located((from a in IO.pure(1)
                                                        from b in Apart()
                                                        select a + b).Bracket());
                private static IO<int> Apart() => IO.liftAsync(() => {|#1:Task.Factory.StartNew(() => 3)|});
                private static int Load() => {|#0:Open().Run()|};
                internal static readonly Lazy<int> Value = new(Load);
                internal static readonly Lazy<IO<int>> Pending = new(() => Open());
                internal static readonly Lazy<int> Sync = new(() => Located(IO.pure(1)).Run());
                internal static readonly IO<int> Nested = IO.pure(1).Map(_ => Apart()).Run();
                internal static readonly Func<int> Deferred = () => Open().Run();
            }
            """, ErrorsAt("TNET0912", (0, 1)));

    [Fact]
    public Task OnlyTheTaskReturnedOrAwaitedByTheLiftCanSuspendTheRunner()
        => VerifySourceAsync("""
            using LanguageExt;
            using System.Threading.Tasks;

            internal static class Startup {
                internal static Fin<int> Value { get; } = {|#0:IO.liftAsync(() => {|#1:Task.Run(() => 4)|}).RunSafe()|};
                internal static int Ready { get; } = IO.liftAsync(() => Task.FromResult(1)).Run();
                internal static int Unrelated { get; } = IO.liftAsync(() => {
                    _ = Task.Run(() => 2);
                    return Task.FromResult(3);
                }).Run();
            }
            """, ErrorsAt("TNET0912", (0, 1)));

    [Fact]
    public Task BindRunsItsContinuationAndProjectsDataEvenWhenNamedArgumentsAreReordered()
        => VerifySourceAsync("""
            using LanguageExt;
            using System.Threading.Tasks;

            internal static class Data {
                static IO<int> Scheduled() => IO.liftAsync(() => {|#1:Task.Run(() => 1)|});
                static readonly int Blocks = {|#0:IO.pure(1).SelectMany<int, int>(project: (x, y) => x + y, bind: _ => Scheduled()).Run()|};
                static readonly IO<int> Deferred = IO.pure(1).SelectMany<int, IO<int>>(project: (x, y) => Scheduled(), bind: _ => IO.pure(1)).Run();
                static readonly Task<int> Ready = IO.liftAsync<Task<int>>(async () => { await Task.CompletedTask; return Task.Run(() => 1); }).Run();
            }
            """, ErrorsAt("TNET0912", (0, 1)));

    [Fact]
    public Task ACallerCanSupplyTheEffectToTheSynchronousRunner()
        => VerifySourceAsync("""
            using LanguageExt;
            using System;
            using System.Threading.Tasks;

            internal static class Data {
                private static IO<int> Open => IO.liftAsync(() => {|#1:Task.Run(() => 1)|});
                private static int Force(IO<int> effect) => {|#0:effect.Run()|};
                private static int Invoke(Func<int> open) => open();
                internal static readonly int Value = Invoke(() => Force(Open));
                internal static readonly int Sync = Force(IO.pure(1));
                internal static readonly Func<int> Later = () => Open.Run();
            }
            """, ErrorsAt("TNET0912", (0, 1)));
}
