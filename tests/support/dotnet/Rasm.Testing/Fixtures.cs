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

    private readonly ConditionalWeakTable<ITest, Scope> _scopes = [];

    public ValueTask OnTestStartingAsync(IXunitTest test) {
        _scopes.Add(test, new Scope());
        return ValueTask.CompletedTask;
    }

    public async ValueTask<T> TakeAsync<T>(IO<Fixture<T>> open) {
        ITestContext context = TestContext.Current;
        Scope scope = context.Test is { } test && _scopes.TryGetValue(test, out Scope? held)
            ? held
            : throw new InvalidOperationException($"{typeof(T).Name} fixture taken outside a running test: register [assembly: AssemblyFixture(typeof(Fixtures))] and take it inside the test body");
        Fixture<T> opened = await open.RunAsync(context.CancellationToken).ConfigureAwait(false);
        return await scope.Register(opened.Settle).Match(
            Some: async ValueTask<T> (result) => {
                await opened.Settle(result).RunAsync(CancellationToken.None).ConfigureAwait(false);
                throw new InvalidOperationException($"{typeof(T).Name} fixture opened after its test finished");
            },
            None: () => ValueTask.FromResult(opened.Value)).ConfigureAwait(false);
    }

    public async ValueTask OnTestFinishedAsync(IXunitTest test) {
        TestResult result = TestContext.Current.TestState?.Result ?? TestResult.NotRun;
        Seq<Func<TestResult, IO<Unit>>> settles = _scopes.Remove(test, out Scope? scope) ? scope.Close(result) : [];
        await settles.Map<K<IO, Unit>>(settle => IO.lift(() => settle(result)).Flatten())
            .PartitionFallible<Error, IO, Unit>().As()
            .Bind(static parts => unless(parts.Fails.IsEmpty, IO.fail<Unit>(Error.Many(parts.Fails))))
            .RunAsync(CancellationToken.None).ConfigureAwait(false);
    }

    private sealed class Scope {
        private Either<TestResult, Seq<Func<TestResult, IO<Unit>>>> _state = Seq<Func<TestResult, IO<Unit>>>();

        public Option<TestResult> Register(Func<TestResult, IO<Unit>> settle)
            => ImmutableInterlocked.Update(ref _state, static (state, release) => state.IsLeft ? state : state.Map(release.Cons), settle)
                ? None
                : Volatile.Read(ref _state).Swap().ToOption();

        public Seq<Func<TestResult, IO<Unit>>> Close(TestResult result)
            => Interlocked.Exchange(ref _state, result).IfLeft([]);
    }

    // --- [LOCAL]

    public static IO<Fixture<DirectoryInfo>> Folder { get; } =
        IO.lift(static () => Directory.CreateTempSubdirectory()).Map(static folder => new Fixture<DirectoryInfo>(folder, _ => IO.lift(() => folder.Delete(recursive: true))));
}
