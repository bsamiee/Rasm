using System.Runtime.CompilerServices;
using Xunit;
using Xunit.Sdk;
using Xunit.v3;

namespace Rasm.Testing;

public sealed record Fixture<T>(T Value, Func<TestResult, IO<Unit>> Settle);

public sealed class Fixtures : INotifyTestLifecycleAsync {
    private readonly ConditionalWeakTable<ITest, Scope> _scopes = [];

    public ValueTask OnTestStartingAsync(IXunitTest test) {
        _scopes.Add(test, new Scope());
        return ValueTask.CompletedTask;
    }

    public ValueTask<T> TakeAsync<T>(IO<Fixture<T>> open) => TakeAsync<T>(open.RunAsync);

    public ValueTask<T> TakeAsync<T>(Func<CancellationToken, ValueTask<Fixture<T>>> open)
        => TakeAsync(open, static fixture => fixture);

    public ValueTask<T> OwnAsync<T>(IO<T> open) where T : IAsyncDisposable => OwnAsync<T>(open.RunAsync);

    public ValueTask<T> OwnAsync<T>(Func<CancellationToken, ValueTask<T>> open) where T : IAsyncDisposable
        => TakeAsync(open, static resource => new Fixture<T>(resource, _ => IO.liftVAsync(() => resource.DisposeAsync().ToUnit())));

    private async ValueTask<T> TakeAsync<TResource, T>(Func<CancellationToken, ValueTask<TResource>> open, Func<TResource, Fixture<T>> fixture) {
        ITestContext context = TestContext.Current;
        Scope scope = context.Test is { } test && _scopes.TryGetValue(test, out Scope? held)
            ? held
            : throw new InvalidOperationException(
                $"{typeof(T).Name} fixture taken outside a running test: register [assembly: AssemblyFixture(typeof(Fixtures))] and take it inside the test body");
        CancellationToken cancellation = context.CancellationToken;
        cancellation.ThrowIfCancellationRequested();
        Fixture<T> opened = fixture(await open(cancellation).ConfigureAwait(false));
        return await scope.Register(opened.Settle).Match(
            Some: async ValueTask<T> (result) => {
                try {
                    await SettleAsync(opened.Settle, result).ConfigureAwait(false);
                } catch (Exception failure) {
                    throw new InvalidOperationException($"{typeof(T).Name} fixture opened after its test finished and could not be released", failure);
                }

                throw new InvalidOperationException($"{typeof(T).Name} fixture opened after its test finished");
            },
            None: () => cancellation.IsCancellationRequested ? ValueTask.FromCanceled<T>(cancellation) : ValueTask.FromResult(opened.Value)).ConfigureAwait(false);
    }

    public ValueTask OnTestFinishedAsync(IXunitTest test)
        => _scopes.Remove(test, out Scope? scope)
            ? scope.CloseAsync(TestContext.Current.TestState?.Result ?? TestResult.NotRun)
            : ValueTask.CompletedTask;

    private static ValueTask<Unit> SettleAsync(Func<TestResult, IO<Unit>> settle, TestResult result)
        => settle(result).RunAsync(CancellationToken.None);

    private sealed class Scope {
        private Either<TestResult, Seq<Func<TestResult, IO<Unit>>>> _state = Seq<Func<TestResult, IO<Unit>>>();

        public Option<TestResult> Register(Func<TestResult, IO<Unit>> settle)
            => ImmutableInterlocked.Update(ref _state, static (state, release) => state.IsLeft ? state : state.Map(release.Cons), settle)
                ? None
                : Volatile.Read(ref _state).Swap().ToOption();

        public ValueTask CloseAsync(TestResult result)
            => Interlocked.Exchange(ref _state, result).IfLeft([]) switch {
                { IsEmpty: true } => ValueTask.CompletedTask,
                var settles => SettleAllAsync(settles, result),
            };

        private static async ValueTask SettleAllAsync(Seq<Func<TestResult, IO<Unit>>> settles, TestResult result)
            => _ = await settles.FoldM(Seq<Error>(), (failures, settle) => IO.liftVAsync(() => SettleAsync(settle, result))
                    .Map(_ => failures).Catch(failure => IO.pure(failures.Add(failure))))
                .As().Bind(static failures => unless(failures.IsEmpty, IO.fail<Unit>(Error.Many(failures))))
                .RunAsync(CancellationToken.None).ConfigureAwait(false);
    }

    public static IO<Fixture<DirectoryInfo>> Folder { get; } = IO.lift(static env => {
        env.Token.ThrowIfCancellationRequested();
        (string path, Action release) = TemporaryFolder.Created();
        return new Fixture<DirectoryInfo>(new DirectoryInfo(path), _ => IO.lift(release));
    });

    public ValueTask<string> PathAsync(string fileName) {
        return fileName switch {
            null => ValueTask.FromException<string>(new ArgumentNullException(nameof(fileName))),
            var valid when valid is not ("" or [.., ' ' or '.']) && !TemporaryFolder.HasReservedCharacters(valid)
                => JoinAsync(valid),
            _ => ValueTask.FromException<string>(new ArgumentException("A single file name is required.", nameof(fileName))),
        };

        async ValueTask<string> JoinAsync(string valid)
            => Path.Join((await TakeAsync(Folder).ConfigureAwait(false)).FullName, valid);
    }

    public static Task<T[]> TogetherAsync<T>(params Func<Task<T>>[] actions) {
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        TaskCompletionSource start = new(TaskCreationOptions.RunContinuationsAsynchronously);
        Task<T[]> results = Task.WhenAll(actions.Select(async action => {
            await start.Task.WaitAsync(cancellation).ConfigureAwait(false);
            cancellation.ThrowIfCancellationRequested();
            return await action().ConfigureAwait(false);
        }));
        start.SetResult();
        return results;
    }
}
