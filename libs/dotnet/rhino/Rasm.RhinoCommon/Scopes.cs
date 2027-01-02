using System.Collections.Concurrent;
using System.Collections.Generic;
using System.Linq.Expressions;
using System.Runtime.CompilerServices;
using System.Threading.Channels;
using Microsoft.VisualStudio.Threading;
using Rasm.Traversals;
using Rhino.Runtime;

namespace Rasm.RhinoCommon;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class Owned<T> {
    public T Value { get; }
    public EnvIO Scope { get; }
    public IO<Unit> Release { get; }
    internal IO<Unit> End { get; }

    internal Owned(T value, EnvIO scope, Resources owner) {
        (Value, Scope) = (value, scope);
        Release = IO.liftVAsync(environment => owner.Release(this).RunAsync(environment)).Uninterrupted;
        End = new Lease<EnvIO>(scope, static held => IO.lift(held.Source.Cancel).Ensuring(IO.lift(held.DisposeResources)).Ensuring(IO.lift(held.DisposeNonResources))).Close();
    }
}

file sealed class Lease<T>(T value, Func<T, IO<Unit>> release) {
    private Func<T, IO<Unit>>? _release = release;

    internal T Value { get; } = value;

    internal IO<Unit> Close()
        => IO.lift(() => Interlocked.Exchange(ref _release, value: null))
            .Bind(close => close is null ? unitIO : close(Value).Blocking);
}

file sealed class LayeredProperty<T> {
    private readonly LinkedList<Func<T, T>> _changes = [];
    private T? _original;

    internal void Add(LinkedListNode<Func<T, T>> change, Func<T> read, Action<T> write) {
        _original = _changes.Count is 0 ? read() : _original;
        _changes.AddLast(change);
        write(Value);
    }

    internal void Remove(LinkedListNode<Func<T, T>> change, Action<T> write) {
        if (change.List is null) return;
        _changes.Remove(change);
        T value = Value;
        _original = _changes.Count is 0 ? default : _original;
        write(value);
    }

    private T Value => _changes.Aggregate(_original!, static (held, change) => change(held));
}

public sealed class LatestWork {
    private sealed class Turn : IDisposable {
        internal CancellationTokenSource Cancellation { get; } = new();
        internal TaskCompletionSource Ended { get; } = new(TaskCreationOptions.RunContinuationsAsynchronously);

        public void Dispose() {
            Cancellation.Dispose();
            _ = Ended.TrySetResult();
        }
    }

    private (Option<Turn> Active, Task Ended) _running = (None, Task.CompletedTask);

    public IO<T> Run<T>(IO<T> work)
        => IO.lift(() => {
            Turn turn = new();
            (Option<Turn> active, Task ended) = _running;
            _running = (Some(turn), ended.IsCompleted ? turn.Ended.Task : Task.WhenAll(ended, turn.Ended.Task));
            return (Turn: turn, Prior: Canceled(active, ended));
        }).OnMainThread.Using(
            held => held.Prior >> (
                from caller in IO.env
                from linked in use(() => CancellationTokenSource.CreateLinkedTokenSource(caller.Token, held.Turn.Cancellation.Token))
                from scope in use(() => EnvIO.New(token: linked.Token, syncContext: caller.SyncContext))
                from value in (IO.lift(linked.Token.ThrowIfCancellationRequested) >> work).Scoped(Some(scope))
                select value).Bracket(),
            held => IO.lift(() => {
                _running.Active = _running.Active.Filter(turn => !ReferenceEquals(turn, held.Turn));
                held.Turn.Dispose();
            }).OnMainThread);

    public IO<Unit> Stop() => IO.lift(() => Canceled(_running.Active, _running.Ended)).OnMainThread.Flatten();

    private static IO<Unit> Canceled(Option<Turn> turn, Task ended)
        => IO.lift(Try.lift(() => turn.Iter(static held => held.Cancellation.Cancel())).Run())
            >> (ended.IsCompleted ? unitIO : Session.Waited(token => ended.WaitAsync(token).ToUnit()));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Scopes {
    private static readonly ConditionalWeakTable<object, ConcurrentDictionary<Delegate, object>> s_layered = [];
    private static readonly System.Threading.AsyncLocal<List<IO<Unit>>?> s_closing = new();

    // --- [RELEASES]

    internal static IO<Unit> Disposed(EnvIO scope)
        => IO.lift(static () => new List<IO<Unit>>()).Bind(pending =>
            IO.lift(scope.DisposeResources).Holding(s_closing, pending).OnMainThread
                .Ensuring(_ => pending.RunEvery())).Uninterrupted;

    public static IO<Unit> Closed(EnvIO scope) => Disposed(scope).Ensuring(IO.lift(scope.DisposeNonResources));

    public static void Close(EnvIO? scope) {
        try {
            scope?.DisposeResources();
        } finally {
            scope?.DisposeNonResources();
        }
    }

    public static void Retire(IO<Unit> release, Option<HostSession> owner = default) {
        if (s_closing.Value is { } pending) pending.Add(Session.With(owner, release));
        else Session.Retire(release, owner);
    }

    public static IO<Unit> Released(Action release) => Released(IO.lift(release));

    public static IO<Unit> Released(IO<Unit> release)
        => use(() => new Lease<Unit>(unit, _ => release), static lease => lease.Close()).Map(unit).Uninterrupted;

    public static IO<Unit> Changed<T>(Func<T> read, Action<T> write, T value)
        => Attached(IO.lift(read).Bind(prior => Released(IO.lift(() => write(prior)).OnMainThread) >> IO.lift(() => write(value)))).OnMainThread;

    public static IO<Unit> Changed<TOwner, T>(TOwner owner, Expression<Func<TOwner, T>> property, Func<T, T> change, Action<TOwner, T>? write = null) where TOwner : class
        => Attached(from access in IO.lift(() => Step.Accessors<TOwner, T>.Of(property).ToFin(Fault.Of(RhinoReason.Unsupported, property)))
                    let layered = (LayeredProperty<T>)s_layered.GetOrCreateValue(owner).GetOrAdd(access.Read, static _ => new LayeredProperty<T>())
                    let layer = new LinkedListNode<Func<T, T>>(change)
                    let assign = write ?? access.Write
                    let apply = new Action<T>(value => assign(owner, value))
                    from released in Released(IO.lift(() => layered.Remove(layer, apply)).OnMainThread)
                    from changed in IO.lift(() => layered.Add(layer, () => access.Read(owner), apply))
                    select unit).OnMainThread;

    public static IO<T> Restoring<T>(IO<T> change, IO<Unit> restore)
        => change | @catch(error => restore.Uninterrupted.MapFail(failed => Error.Many(Seq(error, failed))) >> IO.fail<T>(error));

    public static IO<T> Retained<T>(T live, IO<T> acquire) where T : class
        => IO.env.Bind(environment => acquire.Scoped(Some(environment)).Bind(value =>
            !ReferenceEquals(value, live) && value is IDisposable owned and not CommonObject { IsDocumentControlled: true }
                ? Acquired(IO.pure(value), _ => IO.lift(owned.Dispose))
                : IO.pure(value)).Uninterrupted);

    // --- [OWNERSHIP]

    public static IO<T> Acquired<T>(IO<T> acquire) where T : IDisposable => Acquired(acquire, static held => IO.lift(held.Dispose));

    public static IO<T> Retained<T>(IO<T> acquire) where T : System.IAsyncDisposable
        => Retained(acquire, static held => IO.liftVAsync(() => held.DisposeAsync().ToUnit()));

    public static IO<T> Retained<T>(IO<T> acquire, Func<T, IO<Unit>> release) {
        return from parent in IO.env
               from owner in Session.Owner
               from held in IO.lift(() => EnvIO.New(token: parent.Token, syncContext: parent.SyncContext)).Transferring(
                   scope => acquire.Scoped(Some(scope)).Transferring(
                       value => IO.lift(() => Register(parent.Resources, owner, scope, value)), value => release(value).OnMainThread), Closed)
               select held;

        T Register(Resources resources, Option<HostSession> owner, EnvIO scope, T value) {
            IO<Unit>? end = release(value).OnMainThread.Ensuring(Closed(scope));
            return resources.Acquire(scope, _ => IO.lift(() => {
                if (Interlocked.Exchange(ref end, value: null) is { } close) Retire(close, owner);
            })).Return(value);
        }
    }

    public static IO<T> Acquired<T>(IO<T> acquire, Func<T, IO<Unit>> release)
        => IO.env.Bind(environment =>
            use(acquire.Scoped(Some(environment)).Map(value => new Lease<T>(value, release)), static lease => lease.Close())
                .Map(static lease => lease.Value).Uninterrupted);

    public static IO<Option<T>> Acquired<T>(IO<Option<T>> acquire) where T : IDisposable => Acquired(acquire.Map(static found => found.ToSeq())).Map(static held => held.Head);

    public static IO<Seq<T>> Acquired<T>(IO<Seq<T>> acquire) where T : IDisposable
        => Acquired(acquire, static rows => IO.lift(() => Calls.Disposed(rows)));

    public static IO<T> Captured<T>(Func<T> make, Func<T, IEnumerable<IDisposable?>> outputs) => Captured(IO.lift(make), outputs);

    public static IO<T> Captured<T>(IO<T> make, Func<T, IEnumerable<IDisposable?>> outputs)
        => Acquired(make, result => IO.lift(() => Calls.Disposed(toSeq(outputs(result)))));

    public static IO<Owned<T>> Owned<T>(IO<T> body)
        => IO.env.Bind(parent => Transfer(() => EnvIO.New(token: parent.Token, syncContext: parent.SyncContext), scope =>
            from value in body.Scoped(Some(scope))
            let held = new Owned<T>(value, scope, parent.Resources)
            from registered in IO.lift(() => parent.Resources.Acquire(held, static owned => owned.End))
            select held));

    public static IO<T> Attached<T>(IO<T> body) => IO.env.Bind(parent => body.Bind(value => IO.lift(scope => parent.Resources.Acquire(scope).Return(value))).BracketFail());

    public static IO<T> Shared<T>(IO<T> body, EnvIO owner) {
        AsyncLazy<T> shared = new(() => body.RunAsync(owner).AsTask(), joinableTaskFactory: null);
        return IO.liftAsync(scope => shared.GetValueAsync(scope.Token));
    }

    public static IO<T> PerSession<T>(IO<T> body) {
        ConditionalWeakTable<HostSession, IO<T>> sessions = [];
        return IO.lift(static () => Session.Current).Bind(owner => sessions.GetValue(owner, session => Session.Shared(session, body)));
    }

    public static IO<ForkIO<T>> Forked<T>(IO<T> body)
        => IO.env.Bind(parent => Owned(Acquired(Transfer(
                () => EnvIO.New(token: parent.Token),
                scope => IO.lift(() => Session.StartFork(body, scope).Map(worker => (Scope: scope, Worker: worker)))), static run =>
                    Seq(
                            IO.liftAsync(() => run.Scope.Source.CancelAsync().ToUnit()),
                            run.Worker.Await.Map(unit) | @catch(static error => error.Is(Errors.Cancelled), static _ => unitIO))
                        .RunEvery().Ensuring(IO.lift(run.Scope.Dispose)).Uninterrupted))
            .Map(static held => new ForkIO<T>(held.Release, held.Value.Worker.Await.Uninterrupted)).Uninterrupted);

    public static IO<T> Started<T>(Func<Func<T, IO<Unit>>, IO<Unit>> run)
        => IO.lift(static () => new TaskCompletionSource<Fin<T>>(TaskCreationOptions.RunContinuationsAsynchronously)).Bind(ready =>
            (from worker in Forked(run(value => IO.lift(() => ignore(ready.TrySetResult(value))))
                 .Ensuring(outcome => IO.lift(() => ignore(ready.TrySetResult(outcome.Match<Fin<T>>(
                     Succ: static _ => Errors.Closed,
                     Fail: static error => error))))))
             from opened in IO.liftAsync(env => ready.Task.WaitAsync(env.Token))
             from value in IO.lift(opened)
             select value).BracketFail());

    public static IO<T> Serialized<T>(IO<T> body, EnvIO owner)
        => Shared(Acquired(SerialGate), owner).Bind(gate => IO.env.Bind(caller => Entered(gate, body, caller.Token)));

    public static IO<T> Serialized<T>(Channel<Unit> gate, IO<T> work)
        => IO.env.Bind(scope => IO.liftVAsync(() => gate.Writer.WriteAsync(unit, scope.Token).ToUnit())
            .Using(_ => work.Scoped(Some(scope)), _ => IO.lift(() => ignore(gate.Reader.TryRead(out _)))));

    public static IO<T> Serialized<T>(Func<Func<IO<Unit>, IO<Unit>>, IO<(T Value, IO<Unit> Close)>> open) {
        return Acquired(Transfer(SerialGate, gate =>
                Transfer(static () => new CancellationTokenSource(), closing =>
                    Transfer(static () => EnvIO.New(token: CancellationToken.None), scope => Opened(gate, closing, scope)))),
                static held => Seq(
                        IO.liftAsync(() => held.Closing.CancelAsync().ToUnit()),
                        Entered(held.Gate, held.Close.Scoped(Some(held.Scope)), CancellationToken.None))
                    .RunEvery()
                    .Ensuring(IO.lift(held.Scope.Dispose))
                    .Ensuring(IO.lift(held.Gate.Dispose))
                    .Ensuring(IO.lift(held.Closing.Dispose))
                    .Uninterrupted)
            .Map(static held => held.Value).Uninterrupted;

        IO<(T Value, IO<Unit> Close, EnvIO Scope, ReentrantSemaphore Gate, CancellationTokenSource Closing)> Opened(
            ReentrantSemaphore gate, CancellationTokenSource closing, EnvIO scope) {
            CancellationToken token = closing.Token;
            return open(body => IO.liftVAsync(async caller => {
                token.ThrowIfCancellationRequested();
                using CancellationTokenSource linked = CancellationTokenSource.CreateLinkedTokenSource(token, caller.Token);
                using EnvIO active = EnvIO.New(scope.Resources, linked.Token, linked, caller.SyncContext);
                return await gate.ExecuteAsync(() => body.RunAsync(active), linked.Token).ConfigureAwait(false);
            })).Scoped(Some(scope))
                .Map(opened => (opened.Value, opened.Close, scope, gate, closing));
        }
    }

    private static IO<ReentrantSemaphore> SerialGate
        => Session.Threading.Bind(static threading => IO.lift(() => ReentrantSemaphore.Create(1, threading, ReentrantSemaphore.ReentrancyMode.NotRecognized)));

    private static IO<T> Entered<T>(ReentrantSemaphore gate, IO<T> body, CancellationToken cancellation)
        => IO.liftVAsync(environment => gate.ExecuteAsync(() => body.RunAsync(environment), cancellation));

    // --- [TRANSFERS]

    public static IO<TOut> Transfer<T, TOut>(
        Func<T?> make, Func<T, IO<TOut>> to, [CallerArgumentExpression(nameof(make))] string expression = "") where T : class, IDisposable
        => Transfer(IO.lift(() => Conversions.Required(make(), expression: expression)), to);

    public static IO<TOut> Transfer<T, TOut>(IO<T> make, Func<T, IO<TOut>> to) where T : class, IDisposable
        => IO.env.Bind(parent => use(make.Scoped(Some(parent)), static held => IO.lift(() => Calls.Disposed(Seq(held))))
            .Bind(held => Attached(to(held)).Scoped(Some(parent))).BracketFail());

    public static IO<Seq<T>> Transfer<T>(Seq<IO<T>> values) where T : IDisposable => Transferred(values, static value => Seq(value));
    public static IO<Seq<Option<T>>> Transfer<T>(Seq<IO<Option<T>>> values) where T : IDisposable => Transferred(values, static found => found.ToSeq());
    public static IO<Seq<Seq<T>>> Transfer<T>(Seq<IO<Seq<T>>> values) where T : IDisposable => Transferred(values, static rows => rows);

    internal static IO<Seq<TItem>> Transferred<TItem, T>(Seq<IO<TItem>> values, Func<TItem, Seq<T>> owned) where T : IDisposable {
        return atomIO(Seq<T>()).Bind(TransferAll);

        IO<Seq<TItem>> TransferAll(Atom<Seq<T>> acquired) {
            return values.MapM(TransferOne)
                .Bind(static outcomes => IO.lift(outcomes.Traverse(identity).As()))
                .Ensuring(result => when(result.IsFail, IO.lift(() => Calls.Disposed(acquired.Value))).As());

            IO<Fin<TItem>> TransferOne(IO<TItem> acquire)
                => IO.env.Bind(scope => IO.liftVAsync(() => acquire.RunAsync(scope))
                    .Bind(item => acquired.SwapIO(held => held + owned(item)).Map(_ => item))
                    .Try().runFin.As().Uninterrupted);
        }
    }

    // --- [REPLACEMENT]

    extension<T>(Ref<T> cell) {
        public IO<T> Exchange(Func<T, T> next) => atomicIO(() => (Held: cell.Value, Next: cell.Swap(next)).Held);
    }

    public static IO<T> Replace<T>(Ref<Option<Owned<T>>> slot, IO<T> body) => Replaced(body, owned => slot.Exchange(_ => Some(owned)));

    public static IO<T> Replace<TKey, T>(Ref<HashMap<TKey, Owned<T>>> slots, TKey key, IO<T> body)
        => Replaced(body, owned => slots.Exchange(held => held.AddOrUpdate(key, owned)).Map(held => held.Find(key)));

    public static IO<Unit> Clear<T>(Ref<Option<Owned<T>>> slot) => slot.Exchange(static _ => None).Bind(Release).Uninterrupted;
    public static IO<Unit> Clear<TKey, T>(Ref<HashMap<TKey, Owned<T>>> slots, TKey key) => slots.Exchange(held => held.Remove(key)).Map(held => held.Find(key)).Bind(Release).Uninterrupted;

    public static IO<Unit> Clear<TKey, T>(Ref<HashMap<TKey, Owned<T>>> slots, Func<TKey, T, bool> remove)
        => atomicIO(() => {
            HashMap<TKey, Owned<T>> removed = slots.Value.Filter((key, held) => remove(key, held.Value));
            _ = slots.Swap(rows => rows.RemoveRange(removed.Keys));
            return removed.Values.Select(static held => held.Release);
        }).Bind(static releases => releases.RunEvery()).Uninterrupted;

    private static IO<T> Replaced<T>(IO<T> body, Func<Owned<T>, IO<Option<Owned<T>>>> exchange)
        => IO.env.Bind(environment =>
            (from fresh in Owned(body).Scoped(Some(environment))
             from prior in exchange(fresh)
             from released in Release(prior)
             select fresh.Value).Uninterrupted);

    private static IO<Unit> Release<T>(Option<Owned<T>> prior) => prior.Traverse(static owned => owned.Release).As().Map(unit);
}
