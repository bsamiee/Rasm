using System.Runtime.CompilerServices;
using Xunit;
using Xunit.Sdk;
using Xunit.v3;

namespace Rasm.Testing;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Fixture<T>(T Value, Func<TestResult, IO<Unit>> Settle);

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class Fixtures : INotifyTestLifecycleAsync {

    // --- [SCOPES]

    private readonly ConditionalWeakTable<ITest, Atom<Seq<Func<TestResult, IO<Unit>>>>> _scopes = [];

    public ValueTask OnTestStartingAsync(IXunitTest test) {
        _scopes.Add(test, Atom(Seq<Func<TestResult, IO<Unit>>>()));
        return ValueTask.CompletedTask;
    }

    public async ValueTask<T> TakeAsync<T>(IO<Fixture<T>> open) {
        Atom<Seq<Func<TestResult, IO<Unit>>>> scope = TestContext.Current.Test is { } test && _scopes.TryGetValue(test, out Atom<Seq<Func<TestResult, IO<Unit>>>>? held)
            ? held
            : throw new InvalidOperationException($"{typeof(T).Name} fixture taken outside a running test: register [assembly: AssemblyFixture(typeof(Fixtures))] and take it inside the test body");
        Fixture<T> opened = await open.RunAsync(TestContext.Current.CancellationToken).ConfigureAwait(false);
        scope.Swap(settles => opened.Settle.Cons(settles));
        return opened.Value;
    }

    public async ValueTask OnTestFinishedAsync(IXunitTest test) =>
        await (from settles in IO.lift(() => _scopes.Remove(test, out Atom<Seq<Func<TestResult, IO<Unit>>>>? scope) ? scope.Value : [])
               from parts in settles.Map<K<IO, Unit>>(static settle => settle(TestContext.Current.TestState?.Result ?? TestResult.NotRun)).PartitionFallible<Error, IO, Unit>().As()
               from settled in unless(parts.Fails.IsEmpty, IO.fail<Unit>(Error.Many(parts.Fails)))
               select settled).RunAsync(CancellationToken.None).ConfigureAwait(false);

    // --- [LOCAL]

    public static IO<Fixture<DirectoryInfo>> Folder { get; } =
        IO.lift(static () => Directory.CreateTempSubdirectory()).Map(static folder => new Fixture<DirectoryInfo>(folder, _ => IO.lift(() => folder.Delete(recursive: true))));
}
