using System.Collections.Concurrent;
using Xunit;
using Xunit.Sdk;
using Xunit.v3;

namespace Rasm.Testing;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Fixture<T>(T Value, Func<TestResult, IO<Unit>> Settle);

public sealed class Fixtures : INotifyTestLifecycleAsync {
    private readonly ConcurrentDictionary<ITest, ConcurrentStack<Func<TestResult, IO<Unit>>>> _taken = new();

    public static IO<Fixture<DirectoryInfo>> Folder { get; } = IO.lift(static () => {
        TemporaryFolder folder = new();
        return new Fixture<DirectoryInfo>(folder.Root, _ => IO.lift(folder.Dispose));
    });

    // --- [LIFECYCLE]

    public ValueTask OnTestStartingAsync(IXunitTest test) {
        _ = _taken.TryAdd(test, new());
        return ValueTask.CompletedTask;
    }

    public ValueTask OnTestFinishedAsync(IXunitTest test)
        => _taken.TryRemove(test, out ConcurrentStack<Func<TestResult, IO<Unit>>>? settlements) ? SettledAsync(settlements) : ValueTask.CompletedTask;

    private static async ValueTask SettledAsync(ConcurrentStack<Func<TestResult, IO<Unit>>> settlements) {
        TestResult result = TestContext.Current.TestState?.Result ?? TestResult.NotRun;
        ExceptionAggregator failures = ExceptionAggregator.Create();
        while (settlements.TryPop(out Func<TestResult, IO<Unit>>? settle))
            await failures.RunAsync(async () => _ = await settle(result).RunAsync(CancellationToken.None).ConfigureAwait(false)).ConfigureAwait(false);

        failures.ThrowIfFaulted();
    }

    // --- [RESOURCES]

    public ValueTask<T> TakeAsync<T>(IO<Fixture<T>> open) => TakeAsync(open.RunAsync);

    public async ValueTask<T> TakeAsync<T>(Func<CancellationToken, ValueTask<Fixture<T>>> open) {
        ITestContext context = TestContext.Current;
        (ITest test, ConcurrentStack<Func<TestResult, IO<Unit>>> settlements) = context.Test is { } running && _taken.TryGetValue(running, out ConcurrentStack<Func<TestResult, IO<Unit>>>? held)
            ? (running, held)
            : throw new InvalidOperationException(
                $"{typeof(T).Name} fixture taken outside a running test: register [assembly: AssemblyFixture(typeof(Fixtures))] and take it inside the test body");
        Fixture<T> opened = await open(context.CancellationToken).ConfigureAwait(false);
        settlements.Push(opened.Settle);
        if (!_taken.ContainsKey(test))
            await SettledAsync(settlements).ConfigureAwait(false);

        context.CancellationToken.ThrowIfCancellationRequested();
        return opened.Value;
    }

    public ValueTask<T> OwnAsync<T>(IO<T> open) where T : IAsyncDisposable => OwnAsync(open.RunAsync);

    public ValueTask<T> OwnAsync<T>(Func<CancellationToken, ValueTask<T>> open) where T : IAsyncDisposable
        => TakeAsync<T>(async cancellation => {
            T resource = await open(cancellation).ConfigureAwait(false);
            return new(resource, _ => IO.liftVAsync(() => resource.DisposeAsync().ToUnit()));
        });

    public async ValueTask<string> PathAsync(string fileName) => Path.Join((await TakeAsync(Folder).ConfigureAwait(false)).FullName, fileName);

    // --- [CONCURRENCY]

    public static Task<T[]> TogetherAsync<T>(params Func<Task<T>>[] actions) => Task.WhenAll(actions.Select(static action => Task.Run(action, TestContext.Current.CancellationToken)));
}
