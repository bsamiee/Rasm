using System.Runtime.CompilerServices;
using Xunit;
using Xunit.Sdk;
using Xunit.v3;

namespace Rasm.Testing;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Fixture<T>(T Value, Func<TestResult, IO<Unit>> Settle);

public sealed class Fixtures : INotifyTestLifecycleAsync {
    private readonly ConditionalWeakTable<ITest, Scope> _scopes = [];

    public ValueTask OnTestStartingAsync(IXunitTest test) {
        _scopes.Add(test, new Scope());
        return ValueTask.CompletedTask;
    }

    public ValueTask<T> TakeAsync<T>(IO<Fixture<T>> open) => TakeAsync(open.RunAsync);

    public ValueTask<T> OwnAsync<T>(IO<T> open) where T : IAsyncDisposable => OwnAsync(open.RunAsync);

    public ValueTask<T> OwnAsync<T>(Func<CancellationToken, ValueTask<T>> open) where T : IAsyncDisposable
        => TakeAsync<T>(async cancellation => {
            T resource = await open(cancellation).ConfigureAwait(false);
            return new(resource, _ => IO.liftVAsync(() => resource.DisposeAsync().ToUnit()));
        });

    public async ValueTask<T> TakeAsync<T>(Func<CancellationToken, ValueTask<Fixture<T>>> open) {
        ITestContext context = TestContext.Current;
        Scope scope = context.Test is { } test && _scopes.TryGetValue(test, out Scope? held)
            ? held
            : throw new InvalidOperationException(
                $"{typeof(T).Name} fixture taken outside a running test: register [assembly: AssemblyFixture(typeof(Fixtures))] and take it inside the test body");
        CancellationToken cancellation = context.CancellationToken;
        cancellation.ThrowIfCancellationRequested();
        Fixture<T> opened = await open(cancellation).ConfigureAwait(false);
        return await scope.Register(opened.Settle).Match(
            Some: async ValueTask<T> (result) => {
                try {
                    await opened.Settle(result).RunAsync(CancellationToken.None).ConfigureAwait(false);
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

    private sealed class Scope {
        private Either<TestResult, Seq<Func<TestResult, IO<Unit>>>> _state = Seq<Func<TestResult, IO<Unit>>>();

        public Option<TestResult> Register(Func<TestResult, IO<Unit>> settle)
            => ImmutableInterlocked.Update(ref _state, static (state, release) => state.IsLeft ? state : state.Map(release.Cons), settle)
                ? None
                : Volatile.Read(ref _state).Swap().ToOption();

        public async ValueTask CloseAsync(TestResult result)
            => _ = await Interlocked.Exchange(ref _state, result).IfLeft([])
                .FoldM(Seq<Error>(), (failures, settle) => IO.lift(() => settle(result)).Flatten().Bracket().Local()
                    .Map(_ => failures).Catch(failure => IO.pure(failures.Add(failure))))
                .As().Bind(static failures => unless(failures.IsEmpty, IO.fail<Unit>(Error.Many(failures))))
                .RunAsync(CancellationToken.None).ConfigureAwait(false);
    }

    public static IO<Fixture<DirectoryInfo>> Folder { get; } = IO.lift(static env => {
        env.Token.ThrowIfCancellationRequested();
        TemporaryFolder folder = new();
        return new Fixture<DirectoryInfo>(folder.Root, _ => IO.lift(folder.Dispose));
    });

    public async ValueTask<string> PathAsync(string fileName)
        => fileName switch {
            null => throw new ArgumentNullException(nameof(fileName)),
            var valid when valid is not ("" or [.., ' ' or '.']) && !TemporaryFolder.HasReservedCharacters(valid)
                => Path.Join((await TakeAsync(Folder).ConfigureAwait(false)).FullName, valid),
            _ => throw new ArgumentException("A single file name is required.", nameof(fileName)),
        };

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
