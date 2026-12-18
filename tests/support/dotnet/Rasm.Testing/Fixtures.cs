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

    public async ValueTask<T> TakeAsync<T>(IO<Fixture<T>> open) {
        ITestContext context = TestContext.Current;
        Scope scope = context.Test is { } test && _scopes.TryGetValue(test, out Scope? held)
            ? held
            : throw new InvalidOperationException(
                $"{typeof(T).Name} fixture taken outside a running test: register [assembly: AssemblyFixture(typeof(Fixtures))] and take it inside the test body");
        Fixture<T> opened = await open.RunAsync(context.CancellationToken).ConfigureAwait(false);
        return await scope.Register(opened.Settle).Match(
            Some: async ValueTask<T> (result) => {
                await opened.Settle(result).RunAsync(CancellationToken.None).ConfigureAwait(false);
                throw new InvalidOperationException($"{typeof(T).Name} fixture opened after its test finished");
            },
            None: () => ValueTask.FromResult(opened.Value)).ConfigureAwait(false);
    }

    public ValueTask<T> OwnAsync<T>(IO<T> open) where T : IAsyncDisposable
        => TakeAsync(open.Map(static resource => new Fixture<T>(resource, _ => IO.liftVAsync(async _ => {
            await resource.DisposeAsync().ConfigureAwait(false);
            return unit;
        }))));

    public async ValueTask OnTestFinishedAsync(IXunitTest test) {
        TestResult result = TestContext.Current.TestState?.Result ?? TestResult.NotRun;
        Seq<Func<TestResult, IO<Unit>>> settles = _scopes.Remove(test, out Scope? scope) ? scope.Close(result) : [];
        await settles.Map<K<IO, Unit>>(settle => IO.lift(() => settle(result)).Flatten())
            .PartitionFallible<Error, IO, Unit>().As()
            .Bind(static parts => unless(parts.Fails.IsEmpty, IO.fail<Unit>(Error.Many(parts.Fails))))
            .RunAsync(CancellationToken.None).AsTask().WaitAsync(TestContext.Current.CancellationToken).ConfigureAwait(false);
    }

    private sealed class Scope {
        private Either<TestResult, Seq<Func<TestResult, IO<Unit>>>> _state = Seq<Func<TestResult, IO<Unit>>>();

        public Option<TestResult> Register(Func<TestResult, IO<Unit>> settle)
            => ImmutableInterlocked.Update(ref _state, static (state, release) => state.IsLeft ? state : state.Map(release.Cons), settle)
                ? None
                : Volatile.Read(ref _state).Swap().ToOption();

        public Seq<Func<TestResult, IO<Unit>>> Close(TestResult result) => Interlocked.Exchange(ref _state, result).IfLeft([]);
    }

    public static IO<Fixture<DirectoryInfo>> Folder { get; } =
        IO.lift(static () => new TemporaryFolder()).Map(static folder => new Fixture<DirectoryInfo>(folder.Root, _ => IO.lift(folder.Dispose)));

    public async ValueTask<string> PathAsync(string fileName)
        => fileName.Length > 0 && fileName is not ("." or "..") && string.Equals(Path.GetFileName(fileName), fileName, StringComparison.Ordinal)
            ? Path.Combine((await TakeAsync(Folder).ConfigureAwait(false)).FullName, fileName)
            : throw new ArgumentException("A single file name is required.", nameof(fileName));

    public static Task<T[]> TogetherAsync<T>(params Func<Task<T>>[] actions) {
        TaskCompletionSource start = new(TaskCreationOptions.RunContinuationsAsynchronously);
        Task<T[]> results = Task.WhenAll(actions.Select(async action => {
            await start.Task.WaitAsync(TestContext.Current.CancellationToken).ConfigureAwait(false);
            return await action().ConfigureAwait(false);
        }));
        start.SetResult();
        return results;
    }
}
