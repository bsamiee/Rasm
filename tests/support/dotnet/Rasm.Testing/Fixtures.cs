using Xunit;
using Xunit.Sdk;
using Xunit.v3;

namespace Rasm.Testing;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Fixture<T>(T Value, Func<TestResult, IO<Unit>> Settle);

public sealed class Fixtures : INotifyTestLifecycleAsync {
    public static IO<Fixture<DirectoryInfo>> Folder { get; } = IO.lift(static () => {
        TemporaryFolder folder = new();
        return new Fixture<DirectoryInfo>(folder.Root, _ => IO.lift(folder.Dispose));
    });

    private ImmutableDictionary<ITest, Seq<Func<TestResult, IO<Unit>>>> _taken = [];

    private static async ValueTask SettledAsync(Seq<Func<TestResult, IO<Unit>>> settlements) {
        TestResult result = TestContext.Current.TestState?.Result ?? TestResult.NotRun;
        ExceptionAggregator failures = ExceptionAggregator.Create();
        foreach (Func<TestResult, IO<Unit>> settle in settlements)
            await failures.RunAsync(async () => _ = await settle(result).RunAsync(CancellationToken.None).ConfigureAwait(false)).ConfigureAwait(false);

        failures.ThrowIfFaulted();
    }

    // --- [LIFECYCLE]

    public ValueTask OnTestStartingAsync(IXunitTest test) {
        _ = ImmutableInterlocked.TryAdd(ref _taken, test, []);
        return ValueTask.CompletedTask;
    }

    public ValueTask OnTestFinishedAsync(IXunitTest test)
        => ImmutableInterlocked.TryRemove(ref _taken, test, out Seq<Func<TestResult, IO<Unit>>> settlements) ? SettledAsync(settlements) : ValueTask.CompletedTask;

    // --- [RESOURCES]

    public ValueTask<T> TakeAsync<T>(IO<Fixture<T>> open) => TakeAsync(open.RunAsync);

    public async ValueTask<T> TakeAsync<T>(Func<CancellationToken, ValueTask<Fixture<T>>> open) {
        ITestContext context = TestContext.Current;
        ITest test = context.Test is { } running && Volatile.Read(ref _taken).ContainsKey(running)
            ? running
            : throw OutsideTest();
        Fixture<T> opened = await open(context.CancellationToken).ConfigureAwait(false);
        bool registered = ImmutableInterlocked.Update(ref _taken, static (active, entry) => active.TryGetValue(entry.Test, out Seq<Func<TestResult, IO<Unit>>> held)
            ? active.SetItem(entry.Test, entry.Settle.Cons(held))
            : active, (Test: test, opened.Settle));
        if (!registered)
            await SettledAsync([opened.Settle]).ConfigureAwait(false);

        context.CancellationToken.ThrowIfCancellationRequested();
        return registered ? opened.Value : throw OutsideTest();

        static InvalidOperationException OutsideTest() => new($"{typeof(T).Name} fixture taken outside a running test. Take it inside the test body.");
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
