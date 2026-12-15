using System.IO.Pipelines;
using System.Net;
using System.Net.Http.Headers;
using System.Runtime.CompilerServices;
using MessagePack;
using NodaTime;
using Rasm.Data.Documents;
using Rasm.Data.Files;
using Rasm.Data.Records;

namespace Rasm.Data.Remote;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record RemoteAddress(Uri Endpoint, RemoteCatalog Catalog, Option<HttpClient> Client = default, Option<Func<HttpRequestMessage, IO<Unit>>> Authenticate = default)
    : StoreAddress {
    protected internal override IO<StoreInterpreter> Connect(IO<Instant> now)
        => Client.Match(
            Some: client => Welcomed(now, client, None),
            None: () => IO.lift(static () => new HttpClient())
                .Bind(client => Welcomed(now, client, Some(client)).IfFail(error => IO.lift(fun(client.Dispose)).Bind(_ => IO.fail<StoreInterpreter>(error)))));

    internal IO<(RemoteFrame First, HttpResponseMessage Response, PipeReader Body)> Sent(HttpClient client, IAsyncEnumerable<RemoteFrame> frames)
        => (from request in IO.lift(() => new HttpRequestMessage(HttpMethod.Post, Endpoint) {
            Content = new FramesContent(frames) { Headers = { ContentType = new MediaTypeHeaderValue("application/x-msgpack") } },
            Version = HttpVersion.Version20,
            VersionPolicy = HttpVersionPolicy.RequestVersionOrLower,
        })
            from authenticated in Authenticate.Traverse(authenticate => authenticate(request)).As()
            from response in IO.liftAsync(env => client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, env.Token))
            from received in IO.lift(Fin<Unit> () => (response.StatusCode, response.IsSuccessStatusCode) switch {
                (_, true) => unit,
                (HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden, _) => Fault.Of(DataReason.AccessDenied, (Endpoint, response.StatusCode)),
                (HttpStatusCode.TooManyRequests, _) => Fault.Of(DataReason.Throttled, (Endpoint, response.StatusCode)),
                ( >= HttpStatusCode.InternalServerError, _) => Fault.Of(DataReason.Unavailable, (Endpoint, response.StatusCode)),
                _ => Fault.Of(DataReason.Invalid, (Endpoint, response.StatusCode)),
            })
                .Bind(_ => IO.liftAsync(env => response.Content.ReadAsStreamAsync(env.Token)))
                .Map(static stream => PipeReader.Create(stream))
                .Bind(body => IO.liftVAsync(env => MessagePackSerializer.DeserializeMessagesAsync<RemoteFrame>(body, RemoteFrame.Options, env.Token).FirstAsync(env.Token))
                    .Map(first => (First: first, Response: response, Body: body)))
                .MapFail(error => error.HasException<MessagePackSerializationException>() || error.HasException<InvalidOperationException>()
                    ? Fault.Of(DataReason.Unreadable, (Endpoint, response.StatusCode), inner: error)
                    : error)
                .IfFail(error => IO.lift(fun(response.Dispose)).Bind(_ => IO.fail<(RemoteFrame First, HttpResponseMessage Response, PipeReader Body)>(error)))
            select received)
            .MapFail(error => error.HasException<HttpRequestException>() || error.HasException<TimeoutException>() || error.Is(Errors.TimedOut)
                ? Fault.Of(DataReason.Unavailable, Endpoint, inner: error)
                : error);

    internal IO<RemoteFrame> Posted(HttpClient client, RemoteFrame frame)
        => Sent(client, Seq(frame).ToAsyncEnumerable()).Bind(static sent => IO.lift(fun(sent.Response.Dispose)).Map(_ => sent.First));

    private IO<StoreInterpreter> Welcomed(IO<Instant> now, HttpClient client, Option<HttpClient> owned)
        => Posted(client, new RemoteFrame.Hello(RemoteFrame.Version))
            .Bind(static answer => IO.lift(answer.Expect<RemoteFrame.Welcome>()))
            .Map(StoreInterpreter (welcome) => new RemoteInterpreter(now, this, client, owned, welcome, None));
}

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class FramesContent(IAsyncEnumerable<RemoteFrame> frames) : HttpContent {
    protected override Task SerializeToStreamAsync(Stream stream, TransportContext? context) => SerializeToStreamAsync(stream, context, CancellationToken.None);

    protected override Task SerializeToStreamAsync(Stream stream, TransportContext? context, CancellationToken cancellationToken)
        => MessagePackSerializer.SerializeMessagesAsync(stream, frames, RemoteFrame.Options, cancellationToken);

    protected override bool TryComputeLength(out long length) {
        length = 0;
        return false;
    }
}

internal sealed class RemoteInterpreter(IO<Instant> now, RemoteAddress address, HttpClient client, Option<HttpClient> owned, RemoteFrame.Welcome welcome,
    Option<(Atom<Seq<RemoteCall>> Calls, Atom<Seq<RemoteReply>> Replies)> batch) : StoreInterpreter(now) {

    // --- [LIFECYCLE]

    public override ValueTask DisposeAsync() => owned.Iter(static held => held.Dispose()).Return(base.DisposeAsync);

    // --- [SCOPES]

    protected internal override Fin<Unit> Accepts(Scope scope)
        => Fault.Unless(welcome.Scopes.Exists(accepted => accepted.GetType() == scope.GetType()), DataReason.Unsupported, (address.Endpoint, Scope: scope));

    protected internal override IO<TResult> RunScope<TResult>(Scope scope, Func<StoreInterpreter, Fin<IO<IO<TResult>>>> plan)
        => from held in IO.lift(static () => (Calls: Atom(Seq<RemoteCall>()), Replies: Atom(Seq<RemoteReply>())))
           from staged in IO.lift(() => plan(new RemoteInterpreter(Now, address, client, None, welcome, Some(held))))
           from read in staged
           from replies in iff(held.Calls.Value.IsEmpty, IO.pure(Seq<RemoteReply>()), Replied(new RemoteFrame.Run(Some(scope), held.Calls.Value))).As()
           from stored in held.Replies.SwapIO(_ => replies)
           from value in read
           select value;

    // --- [DOCUMENTS]

    protected internal override Fin<IO<IO<Option<Stored<EncodedBytes>>>>> GetDocument(string collection, string key, Option<int> maxVersion)
        => Remote(RemoteHooks.GetDocument, (collection, key, maxVersion));

    protected internal override Fin<IO<IO<Revision>>> PutDocument(string collection, string key, EncodedBytes content, Option<int> version, Option<Precondition> when)
        => Remote(RemoteHooks.PutDocument, (collection, key, content, version, when));

    protected internal override Fin<IO<IO<bool>>> DeleteDocument(string collection, string key, Option<Precondition> when) => Remote(RemoteHooks.DeleteDocument, (collection, key, when));

    protected internal override Fin<IO<IO<Seq<Stored<Unit>>>>> ListDocuments(string collection, Option<string> prefix, Option<int> limit)
        => Remote(RemoteHooks.ListDocuments, (collection, prefix, limit));

    // --- [VALUES]

    protected internal override Fin<IO<IO<Option<EncodedBytes>>>> GetValue(string scope, string key) => Remote(RemoteHooks.GetValue, (scope, key));

    protected internal override Fin<IO<IO<Unit>>> SetValue(string scope, string key, EncodedBytes value, Option<Precondition> when, Option<NodaTime.Duration> expiry)
        => Remote(RemoteHooks.SetValue, (scope, key, value, when, expiry));

    protected internal override Fin<IO<IO<bool>>> RemoveValue(string scope, string key, Option<Precondition> when) => Remote(RemoteHooks.RemoveValue, (scope, key, when));

    protected internal override Fin<IO<IO<Seq<string>>>> ScanValues(string scope, Option<string> prefix, Option<int> limit) => Remote(RemoteHooks.ScanValues, (scope, prefix, limit));

    // --- [ROWS]

    protected internal override Fin<IO<IO<Seq<TRow>>>> SelectRows<TRow>(Option<Filter<TRow>> where, Seq<(ColumnRef<TRow> Column, SortOrder Order)> order, Option<int> limit,
        Option<Scope> scope)
        => Typed<TRow>().Bind(codec => Remote(RemoteHooks.SelectRows<TRow>(), (where, order, limit), RemoteCatalog.Named<TRow>()).Then(rows => IO.lift(rows.Traverse(codec.Decode).As())));

    protected internal override Fin<IO<IO<long>>> WriteRows<TRow>(WriteMode mode, Seq<TRow> rows, Option<Scope> scope)
        => Typed<TRow>().Bind(codec => rows.Traverse(codec.Encode).As().Bind(encoded => Remote(RemoteHooks.WriteRows, (mode, encoded), RemoteCatalog.Named<TRow>())));

    protected internal override Fin<IO<IO<long>>> UpdateRows<TRow>(Filter<TRow> where, Seq<FieldUpdate<TRow>> updates, Option<Scope> scope)
        => Typed<TRow>().Bind(_ => Remote(RemoteHooks.UpdateRows<TRow>(), (where, updates), RemoteCatalog.Named<TRow>()));

    protected internal override Fin<IO<IO<long>>> DeleteRows<TRow>(Filter<TRow> where, Option<Scope> scope)
        => Typed<TRow>().Bind(_ => Remote(RemoteHooks.DeleteRows<TRow>(), where, RemoteCatalog.Named<TRow>()));

    protected internal override Fin<IO<IO<Seq<SchemaStep>>>> Reconcile(SchemaMode mode) => Remote(RemoteHooks.Reconcile, mode);

    // --- [EVENTS]

    protected internal override Fin<IO<IO<StreamReceipt>>> AppendEvents<TEvent>(StreamKey stream, Seq<TEvent> events, Option<Precondition> when,
        Seq<(string Kind, string Value)> tags)
        => Typed<TEvent>().Bind(codec => events.Traverse(codec.Encode).As().Bind(encoded => Remote(RemoteHooks.AppendEvents, (stream, encoded, when, tags), RemoteCatalog.Named<TEvent>())));

    protected internal override Fin<IO<IO<Seq<RecordedEvent<TEvent>>>>> ReadEvents<TEvent>(Option<StreamKey> stream, Seq<(string Kind, string Value)> tags, long fromSequence,
        Option<int> limit)
        => Typed<TEvent>().Bind(codec => Remote(RemoteHooks.ReadEvents, (stream, tags, fromSequence, limit), RemoteCatalog.Named<TEvent>()).Then(events => IO.lift(events
            .Traverse(recorded => codec.Decode(recorded.Data).Map(data => new RecordedEvent<TEvent>(recorded.Stream, recorded.Version, recorded.Sequence, recorded.At, data, recorded.Tags)))
            .As())));

    // --- [QUEUES]

    protected internal override Fin<IO<IO<WriteOutcome<WorkId>>>> Enqueue(string queue, string partition, EncodedBytes data, int priority, int maxAttempts,
        Option<NodaTime.Duration> delay, Option<string> dedupeKey)
        => Remote(RemoteHooks.Enqueue, (queue, partition, data, priority, maxAttempts, delay, dedupeKey));

    protected internal override Fin<IO<IO<Option<Lease<EncodedBytes, EncodedBytes>>>>> Lease(string queue, WorkerId worker, NodaTime.Duration lease, Option<string> partition)
        => Remote(RemoteHooks.Lease, (queue, worker, lease, partition));

    protected internal override Fin<IO<IO<LeaseOutcome>>> UpdateLease(string queue, WorkId id, DeliveryToken token, LeaseAction action)
        => Remote(RemoteHooks.UpdateLease, (queue, id, token, action));

    protected internal override Fin<IO<IO<bool>>> Release(string queue, WorkId id, ReleaseAction action) => Remote(RemoteHooks.Release, (queue, id, action));

    protected internal override Fin<IO<IO<Seq<WorkItem<EncodedBytes, EncodedBytes>>>>> Inspect(string queue, Option<WorkId> id, Option<WorkStatus> status,
        Option<NodaTime.Duration> staleAfter)
        => Remote(RemoteHooks.Inspect, (queue, id, status, staleAfter));

    // --- [BLOBS]

    protected internal override Fin<IO<IO<Option<BlobMeta>>>> HeadBlob(string key) => Remote(RemoteHooks.HeadBlob, key);

    protected internal override Fin<IO<IO<Option<(BlobMeta Meta, Stream Content)>>>> ReadBlob(string key, BlobRead read)
        => Streamed(
            RemoteHooks.ReadBlob,
            (key, read),
            IO.pure(AsyncEnumerable.Empty<RemoteFrame>()),
            static (meta, response, body) => meta.Match(
                Some: found => from pipe in IO.lift(static () => new Pipe())
                               from pumped in Completed(pipe.Writer, Source.lift(Frames(response, body)).ReduceIO(unit, (_, frame) => frame switch {
                                   RemoteFrame.Chunk { Bytes: var bytes } => IO.liftVAsync(env => pipe.Writer.WriteAsync(bytes, env.Token)).Map(static _ => Reduced.Unit),
                                   RemoteFrame.Closed { Refusals.IsEmpty: true } => Reduced.DoneIO(unit),
                                   RemoteFrame.Closed { Refusals: var refusals } => IO.fail<Reduced<Unit>>(RemoteRefusal.Raised(refusals)),
                                   RemoteFrame.Hello or RemoteFrame.Welcome or RemoteFrame.Run or RemoteFrame.Ran or RemoteFrame.Open or RemoteFrame.Noticed => Reduced.ContinueIO(unit),
                               }))
                                   .Fork()
                               select Some((Meta: found, Content: pipe.Reader.AsStream())),
                None: () => IO.lift(fun(response.Dispose)).Map(static _ => Option<(BlobMeta Meta, Stream Content)>.None)));

    protected internal override Fin<IO<IO<WriteOutcome<FileReceipt>>>> WriteBlob(BlobTarget target, BlobSource source, BlobHeaders headers, Option<Precondition> when)
        => source switch {
            BlobSource.Bytes { Data: var data } => Remote(RemoteHooks.WriteBlob, (target, Some(data), None, headers, when)),
            BlobSource.Stored { Key: var key } => Remote(RemoteHooks.WriteBlob, (target, None, Some(key), headers, when)),
            BlobSource.File { Path: var path } => Streamed(
                RemoteHooks.WriteBlob,
                (target, None, None, headers, when),
                IO.lift(() => RemoteFrame.Chunks(File.OpenRead(path.To()))),
                static (outcome, response, _) => IO.lift(fun(response.Dispose)).Map(_ => outcome)),
            BlobSource.Writer { Encode: var encode } => Streamed(
                RemoteHooks.WriteBlob,
                (target, None, None, headers, when),
                from pipe in IO.lift(static () => new Pipe())
                from encoding in Completed(pipe.Writer, encode(pipe.Writer.AsStream())).Fork()
                select RemoteFrame.Chunks(pipe.Reader.AsStream()),
                static (outcome, response, _) => IO.lift(fun(response.Dispose)).Map(_ => outcome)),
        };

    protected internal override Fin<IO<IO<bool>>> DeleteBlob(string key, Option<Precondition> when) => Remote(RemoteHooks.DeleteBlob, (key, when));

    protected internal override Fin<IO<IO<Seq<BlobMeta>>>> ListBlobs(Option<string> prefix, Option<int> limit) => Remote(RemoteHooks.ListBlobs, (prefix, limit));

    protected internal override Fin<IO<IO<Uri>>> PresignBlob(string key, PresignMethod method, NodaTime.Duration expiry) => Remote(RemoteHooks.PresignBlob, (key, method, expiry));

    // --- [STAGES]

    protected internal override Fin<IO<IO<StageManifest>>> PrepareStage(Guid stageId, string prefix, Seq<(string RelativeName, string DestinationKey)> entries)
        => Remote(RemoteHooks.PrepareStage, (stageId, prefix, entries));

    protected internal override Fin<IO<IO<StageManifest>>> SealStage(Guid stageId, string prefix, DigestKind digest) => Remote(RemoteHooks.SealStage, (stageId, prefix, digest));

    protected internal override Fin<IO<IO<StageManifest>>> CommitStage(Guid stageId, string prefix, Option<Precondition> when)
        => Remote(RemoteHooks.CommitStage, (stageId, prefix, when));

    protected internal override Fin<IO<IO<Unit>>> DiscardStage(Guid stageId, string prefix) => Remote(RemoteHooks.DiscardStage, (stageId, prefix));

    protected internal override Fin<IO<IO<Seq<StageManifest>>>> RecoverStages(string prefix, Option<Precondition> when) => Remote(RemoteHooks.RecoverStages, (prefix, when));

    // --- [SEARCH]

    protected internal override Fin<IO<IO<Seq<Hit<TRow>>>>> QueryIndex<TRow>(SearchMode mode, Option<Filter<TRow>> filter, int limit)
        => Typed<TRow>().Bind(codec => Remote(RemoteHooks.QueryIndex<TRow>(), (mode, filter, limit), RemoteCatalog.Named<TRow>()).Then(hits => IO.lift(hits
            .Traverse(hit => codec.Decode(hit.Value).Map(value => new Hit<TRow>(value, hit.Score, hit.Highlights)))
            .As())));

    protected internal override Fin<IO<IO<Unit>>> RebuildIndex<TRow>() => Typed<TRow>().Bind(_ => Remote(RemoteHooks.RebuildIndex, unit, RemoteCatalog.Named<TRow>()));

    // --- [CACHE]

    protected internal override Fin<IO<IO<Unit>>> EvictKey(string region, string key) => Remote(RemoteHooks.EvictKey, (region, key));

    protected internal override Fin<IO<IO<Unit>>> EvictTag(string region, string tag) => Remote(RemoteHooks.EvictTag, (region, tag));

    // --- [NOTICES]

    protected internal override Fin<IO<IO<Source<ChangeNotice>>>> Watch(string channel, Option<string> prefix)
        => Streamed(
            RemoteHooks.Watch,
            (channel, prefix),
            IO.pure(AsyncEnumerable.Empty<RemoteFrame>()),
            static (_, response, body) => IO.pure(Source.lift(Frames(response, body)).Bind(static frame => frame switch {
                RemoteFrame.Noticed { Notice: var notice } => Source.pure(notice),
                RemoteFrame.Closed { Refusals.IsEmpty: true } => Source.empty<ChangeNotice>(),
                RemoteFrame.Closed { Refusals: var refusals } => MonadIO.liftIO<Source, ChangeNotice>(IO.fail<ChangeNotice>(RemoteRefusal.Raised(refusals))).As(),
                RemoteFrame.Hello or RemoteFrame.Welcome or RemoteFrame.Run or RemoteFrame.Ran or RemoteFrame.Open or RemoteFrame.Chunk => Source.empty<ChangeNotice>(),
            })));

    protected internal override Fin<IO<IO<Option<long>>>> Publish(string channel, string message) => Remote(RemoteHooks.Publish, (channel, message));

    // --- [EXCHANGES]

    private Fin<RemoteCall> Called<TArgs, TResult>(RemoteHook<TArgs, TResult> hook, TArgs arguments, Option<string> type)
        => Fault.Unless(welcome.Hooks.Exists(name => name == hook.Name), DataReason.Unsupported, (address.Endpoint, Hook: hook.Name)).Bind(_ => hook.Call(arguments, type));

    private Fin<IO<IO<TResult>>> Remote<TArgs, TResult>(RemoteHook<TArgs, TResult> hook, TArgs arguments, Option<string> type = default)
        => Called(hook, arguments, type).Map(call => batch.Match(
            Some: held => held.Calls.SwapIO(calls => calls.Add(call)).Map(calls => IO.lift(() => hook.Read(held.Replies.Value, calls.Count - 1))),
            None: () => Replied(new RemoteFrame.Run(None, [call])).Map(replies => IO.lift(hook.Read(replies, 0)))));

    private Fin<IO<IO<TValue>>> Streamed<TArgs, TResult, TValue>(RemoteHook<TArgs, TResult> hook, TArgs arguments, IO<IAsyncEnumerable<RemoteFrame>> chunks,
        Func<TResult, HttpResponseMessage, PipeReader, IO<TValue>> answer)
        => Fault.Unless(batch.IsNone, DataReason.Unsupported, (address.Endpoint, Hook: hook.Name, Scope: typeof(Scope)))
            .Bind(_ => Called(hook, arguments, None))
            .Map(call => chunks
                .Bind(tail => address.Sent(client, tail.Prepend(new RemoteFrame.Open(call))))
                .Bind(sent => IO.lift(sent.First.Expect<RemoteFrame.Ran>().Bind(ran => hook.Read(ran.Replies, 0)))
                    .Bind(result => answer(result, sent.Response, sent.Body))
                    .IfFail(error => IO.lift(fun(sent.Response.Dispose)).Bind(_ => IO.fail<TValue>(error))))
                .Staged());

    private IO<Seq<RemoteReply>> Replied(RemoteFrame.Run run) => address.Posted(client, run).Bind(static answer => IO.lift(answer.Expect<RemoteFrame.Ran>().Map(static ran => ran.Replies)));

    private Fin<StoreCodec<T>> Typed<T>() where T : class
        => address.Catalog.Codec<T>()
            .Filter(_ => welcome.Types.Exists(static name => name == RemoteCatalog.Named<T>()))
            .ToFin(Fault.Of(DataReason.Unsupported, (address.Endpoint, Type: typeof(T))));

    private static IO<Unit> Completed(PipeWriter writer, IO<Unit> fill)
        => fill.Match(Succ: static _ => (Exception?)null, Fail: static error => error.ToException()).Bind(fault => IO.liftVAsync(() => writer.CompleteAsync(fault).ToUnit()));

    private static async IAsyncEnumerable<RemoteFrame> Frames(HttpResponseMessage response, PipeReader body, [EnumeratorCancellation] CancellationToken token = default) {
        using HttpResponseMessage held = response;
        await foreach (RemoteFrame frame in MessagePackSerializer.DeserializeMessagesAsync<RemoteFrame>(body, RemoteFrame.Options, token).ConfigureAwait(false)) {
            yield return frame;
        }
    }
}
