using Amazon.S3.Model;
using NodaTime;
using NodaTime.Text;
using Rasm.S3.Objects;
using Rasm.S3.Transfers;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Traversals;

namespace Rasm.S3.Publication;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class StageLease : IDisposable {
    private const string Expiration = "lease-expires";

    private readonly Bucket _owner;
    private readonly IO<Instant> _now;
    private readonly CancellationTokenSource _stop = new();
    private readonly CancellationToken _lifetime;
    private Option<ForkIO<Unit>> _renewing;
    private readonly Atom<(Revision Revision, Instant Expires)> _held;
    private int _busy;

    internal StageLease(Bucket owner, IO<Instant> now, string key, Revision revision, Instant expires)
        => (_owner, _now, Key, _held, _lifetime) = (owner, now, key, Atom((Revision: revision, Expires: expires)), _stop.Token);

    internal string Key { get; }

    internal IO<bool> IsActive => _lifetime.IsCancellationRequested ? IO.pure(value: false) : _now.Map(at => at < _held.Value.Expires);

    internal static Fin<(Revision Revision, Instant Expires)> Read(string key, GetObjectMetadataResponse response)
        => (ObjectMetadata.Tag(key, response.ETag),
                Optional(response.Metadata[Expiration])
                    .Bind(text => InstantPattern.ExtendedIso.Parse(text) is { Success: true } parsed ? Some(parsed.Value) : None)
                    .ToFin(Fault.Of(StorageReason.Corrupt, key)))
            .Apply(static (revision, expires) => (revision, expires))
            .As();

    internal static IO<Revision> Put(Bucket owner, string key, Precondition condition, Instant expires)
        => IO.lift(Guid.NewGuid)
            .Bind(id => new S3Upload(
                owner,
                key,
                UploadBody.Of(id.ToByteArray()),
                new BlobHeaders(Metadata: Map((Expiration, InstantPattern.ExtendedIso.Format(expires)))),
                HashMap<DigestKind, ContentDigest>(),
                Some(condition), Some(id.ToString("N"))).Whole());

    internal IO<Unit> Start()
        => use(() => new PeriodicTimer(_owner.LeaseDuration / 3))
            .Bind(timer => IO.liftVAsync(() => TickAsync(timer))
                .Bind(tick => tick ? _held.ValueIO.Bind(Renew).Map(static _ => true) : IO.pure(value: false))
                .RepeatWhile(identity)
                .Map(static _ => unit))
            .Bracket()
            .IfFail(_ => IO.liftAsync(() => _stop.CancelAsync().ToUnit()))
            .Fork()
            .Bind(fork => IO.lift(() => _renewing = Some(fork)).Map(static _ => unit));

    private async ValueTask<bool> TickAsync(PeriodicTimer timer) {
        try {
            return await timer.WaitForNextTickAsync(_lifetime).ConfigureAwait(false);
        } catch (OperationCanceledException) when (_lifetime.IsCancellationRequested) {
            return false;
        }
    }

    private IO<Unit> Renew((Revision Revision, Instant Expires) held)
        => from at in _now
           let remaining = (held.Expires - at).ToTimeSpan()
           from active in IO.lift(Fault.Unless(remaining > TimeSpan.Zero, StorageReason.Contended, Key))
           let expires = at + NodaTime.Duration.FromTimeSpan(_owner.LeaseDuration)
           from revision in Put(_owner, Key, new Precondition.Matching(held.Revision), expires).Timeout(remaining)
           from updated in _held.SwapIO(_ => (revision, expires))
           select unit;

    internal IO<T> Run<T>(IO<T> body, IO<Unit>? completed = null)
        => IO.liftVAsync(env => Interlocked.CompareExchange(ref _busy, 1, 0) is 0
            ? RunAsync(body, completed ?? IO.pure(unit), env)
            : IO.fail<T>(Fault.Of(StorageReason.Contended, Key)).RunAsync(env));

    private async ValueTask<T> RunAsync<T>(IO<T> body, IO<Unit> completed, EnvIO env) {
        try {
            using EnvIO settled = EnvIO.New(env.Resources, CancellationToken.None, env.Source, env.SyncContext);
            return await IO.liftVAsync(OwnedAsync).Ensuring(completed).RunAsync(settled).ConfigureAwait(false);
        } finally {
            Volatile.Write(ref _busy, 0);
        }

        async ValueTask<T> OwnedAsync() {
            using CancellationTokenSource linked = CancellationTokenSource.CreateLinkedTokenSource(env.Token, _lifetime);
            using EnvIO active = EnvIO.New(env.Resources, linked.Token, env.Source, env.SyncContext);
            try {
                return await IsActive.Bind(held => held ? body : IO.fail<T>(Fault.Of(StorageReason.Contended, Key)))
                    .RunAsync(active).ConfigureAwait(false);
            } catch (OperationCanceledException) when (_lifetime.IsCancellationRequested && !env.Token.IsCancellationRequested) {
                throw Fault.Of(StorageReason.Contended, Key).ToErrorException();
            }
        }
    }

    internal IO<Unit> Release()
        => (from stopped in IO.liftAsync(() => _stop.CancelAsync().ToUnit())
            from renewed in _renewing.Traverse(static fork => fork.Await).As()
            from deleted in _owner.Remove(Key, Some<Precondition>(new Precondition.Matching(_held.Value.Revision)))
                | @catch(StorageReason.Conflict.IsCauseOf, static _ => IO.pure(value: false))
            select unit).Ensuring(IO.lift(Dispose));

    public void Dispose() => _stop.Dispose();
}
