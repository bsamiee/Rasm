using System.IO.Pipelines;
using System.Net;
using System.Net.Http.Headers;
using System.Runtime.CompilerServices;
using MessagePack;
using NodaTime;
using Rasm.Data.Blobs;
using Rasm.Data.Documents;
using Rasm.Data.Events;
using Rasm.Data.Notices;
using Rasm.Data.Queues;
using Rasm.Data.Records;
using Rasm.Data.Search;

namespace Rasm.Data.Remote;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record RemoteAddress(Uri Endpoint, RemoteCatalog Catalog, Option<HttpClient> Client = default, Option<Func<HttpRequestMessage, IO<Unit>>> Authenticate = default)
    : StoreAddress {
    protected internal override IO<StoreInterpreter> Connect(IO<Instant> now)
        => Client.Match(
            Some: client => Welcomed(now, client, None),
            None: () => IO.lift(static () => new HttpClient())
                .Bind(client => Welcomed(now, client, Some(client)).IfFail(error => IO.lift(fun(client.Dispose)).Bind(_ => IO.fail<StoreInterpreter>(error)))));

    internal IO<RemoteFrame> Answered(HttpClient client, RemoteFrame frame)
        => use(Sent(client, new ByteArrayContent(MessagePackSerializer.Serialize(frame, RemoteFrame.Options))))
            .Bind(static response => Received(response).Map(static received => received.First))
            .Bracket();

    internal IO<HttpResponseMessage> Sent(HttpClient client, HttpContent content)
        => (from request in IO.lift(() => new HttpRequestMessage(HttpMethod.Post, Endpoint) {
            Content = content,
            Version = HttpVersion.Version20,
            VersionPolicy = HttpVersionPolicy.RequestVersionOrLower,
        })
            from typed in IO.lift(() => content.Headers.ContentType = new MediaTypeHeaderValue("application/x-msgpack"))
            from authenticated in Authenticate.Traverse(authenticate => authenticate(request)).As()
            from response in IO.liftAsync(env => client.SendAsync(request, HttpCompletionOption.ResponseHeadersRead, env.Token))
            from accepted in IO.lift(Fin<Unit> () => (response.StatusCode, response.IsSuccessStatusCode) switch {
                (_, true) => unit,
                (HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden, _) => Fault.Of(DataReason.AccessDenied, (Endpoint, response.StatusCode)),
                (HttpStatusCode.TooManyRequests, _) => Fault.Of(DataReason.Throttled, (Endpoint, response.StatusCode)),
                ( >= HttpStatusCode.InternalServerError, _) => Fault.Of(DataReason.Unavailable, (Endpoint, response.StatusCode)),
                _ => Fault.Of(DataReason.Invalid, (Endpoint, response.StatusCode)),
            })
                .IfFail(error => IO.lift(fun(response.Dispose)).Bind(_ => IO.fail<Unit>(error)))
            select response)
            .MapFail(error => error.HasException<HttpRequestException>() || error.HasException<TimeoutException>() || error.Is(Errors.TimedOut)
                ? Fault.Of(DataReason.Unavailable, Endpoint, inner: error)
                : error);

    internal static IO<(RemoteFrame First, PipeReader Body)> Received(HttpResponseMessage response)
        => IO.liftAsync(env => response.Content.ReadAsStreamAsync(env.Token))
            .Map(static stream => PipeReader.Create(stream))
            .Bind(static body => IO.liftVAsync(env => MessagePackSerializer.DeserializeMessagesAsync<RemoteFrame>(body, RemoteFrame.Options, env.Token).FirstAsync(env.Token))
                .Map(first => (First: first, Body: body)))
            .MapFail(error => error.HasException<MessagePackSerializationException>() || error.HasException<InvalidOperationException>()
                ? Fault.Of(DataReason.Unreadable, response.StatusCode, inner: error)
                : error);

    private IO<StoreInterpreter> Welcomed(IO<Instant> now, HttpClient client, Option<HttpClient> owned)
        => Answered(client, new RemoteFrame.Hello(RemoteFrame.Version))
            .Bind(static answer => IO.lift(answer.Welcomed))
            .Map(StoreInterpreter (welcome) => new RemoteInterpreter(now, this, client, owned, welcome, None));
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class RemoteInterpreter(IO<Instant> now, RemoteAddress address, HttpClient client, Option<HttpClient> owned, RemoteFrame.Welcome welcome,
    Option<(Atom<Seq<RemoteCall>> Calls, Atom<Seq<RemoteReply>> Replies)> batch) : StoreInterpreter(now) {

    // --- [LIFECYCLE]

    public override ValueTask DisposeAsync() => owned.Iter(static held => held.Dispose()).Return(base.DisposeAsync);

    // --- [SCOPES]

    protected internal override Fin<Unit> Accepts(Scope scope)
        => welcome.Scopes.Exists(accepted => accepted.GetType() == scope.GetType()) ? unit : Fault.Of(DataReason.Unsupported, (address.Endpoint, Scope: scope));

    protected internal override IO<TResult> RunScope<TResult>(Scope scope, Func<StoreInterpreter, Fin<IO<IO<TResult>>>> plan)
        => from held in IO.lift(static () => (Calls: Atom(Seq<RemoteCall>()), Replies: Atom(Seq<RemoteReply>())))
           from staged in IO.lift(() => plan(new RemoteInterpreter(Now, address, client, None, welcome, Some(held))))
           from read in staged
           from replies in iff(held.Calls.Value.IsEmpty, IO.pure(Seq<RemoteReply>()), Posted(new RemoteFrame.Run(Some(scope), held.Calls.Value))).As()
           from stored in IO.lift(() => held.Replies.Swap(_ => replies))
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
        => Typed<TRow>().Bind(typed => Decoded(Remote(RemoteHooks.SelectRows<TRow>(), (where, order, limit), typed.Name), rows => rows.Traverse(typed.Codec.Decode).As()));

    protected internal override Fin<IO<IO<long>>> WriteRows<TRow>(WriteMode mode, Seq<TRow> rows, Option<Scope> scope)
        => Typed<TRow>().Bind(typed => rows.Traverse(typed.Codec.Encode).As().Bind(encoded => Remote(RemoteHooks.WriteRows, (mode, encoded), typed.Name)));

    protected internal override Fin<IO<IO<long>>> UpdateRows<TRow>(Filter<TRow> where, Seq<FieldUpdate<TRow>> updates, Option<Scope> scope)
        => Typed<TRow>().Bind(typed => Remote(RemoteHooks.UpdateRows<TRow>(), (where, updates), typed.Name));

    protected internal override Fin<IO<IO<long>>> DeleteRows<TRow>(Filter<TRow> where, Option<Scope> scope)
        => Typed<TRow>().Bind(typed => Remote(RemoteHooks.DeleteRows<TRow>(), where, typed.Name));

    protected internal override Fin<IO<IO<Seq<SchemaStep>>>> Reconcile(SchemaMode mode) => Remote(RemoteHooks.Reconcile, mode);

    // --- [EVENTS]

    protected internal override Fin<IO<IO<StreamReceipt>>> AppendEvents<TEvent>(StreamKey stream, Seq<TEvent> events, Option<Precondition> when,
        Seq<(string Kind, string Value)> tags)
        => Typed<TEvent>().Bind(typed => events.Traverse(typed.Codec.Encode).As().Bind(encoded => Remote(RemoteHooks.AppendEvents, (stream, encoded, when, tags), typed.Name)));

    protected internal override Fin<IO<IO<Seq<RecordedEvent<TEvent>>>>> ReadEvents<TEvent>(Option<StreamKey> stream, Seq<(string Kind, string Value)> tags, long fromSequence,
        Option<int> limit)
        => Typed<TEvent>().Bind(typed => Decoded(
            Remote(RemoteHooks.ReadEvents, (stream, tags, fromSequence, limit), typed.Name),
            events => events
                .Traverse(recorded => typed.Codec.Decode(recorded.Data).Map(data => new RecordedEvent<TEvent>(recorded.Stream, recorded.Version, recorded.Sequence, recorded.At, data, recorded.Tags)))
                .As()));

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
            static call => IO.pure<HttpContent>(new ByteArrayContent(MessagePackSerializer.Serialize<RemoteFrame>(new RemoteFrame.Open(call), RemoteFrame.Options))),
            static (meta, response, body) => meta.Match(
                Some: found => from pipe in IO.lift(static () => new Pipe())
                               from pumped in Pumped(body, pipe.Writer, response).Fork()
                               select Some((Meta: found, Content: pipe.Reader.AsStream())),
                None: () => IO.lift(fun(response.Dispose)).Map(static _ => Option<(BlobMeta Meta, Stream Content)>.None)));

    protected internal override Fin<IO<IO<WriteOutcome<FileReceipt>>>> WriteBlob(BlobTarget target, BlobSource source, BlobHeaders headers, Option<Precondition> when)
        => source switch {
            BlobSource.Bytes { Data: var data } => Remote(RemoteHooks.WriteBlob, (target, Some(data), None, headers, when)),
            BlobSource.Stored { Key: var key } => Remote(RemoteHooks.WriteBlob, (target, None, Some(key), headers, when)),
            BlobSource.Writer { Encode: var encode } => Streamed(
                RemoteHooks.WriteBlob,
                (target, None, None, headers, when),
                call => Uploaded(call, from pipe in IO.lift(static () => new Pipe())
                                       from encoding in encode(pipe.Writer.AsStream())
                                           .Bind(_ => IO.liftVAsync(() => pipe.Writer.CompleteAsync().ToUnit()))
                                           .IfFail(error => IO.liftVAsync(() => pipe.Writer.CompleteAsync(error.ToException()).ToUnit()))
                                           .Fork()
                                       select pipe.Reader.AsStream()),
                static (outcome, response, _) => IO.lift(fun(response.Dispose)).Map(_ => outcome)),
            BlobSource.File { Path: var path } => Streamed(
                RemoteHooks.WriteBlob,
                (target, None, None, headers, when),
                call => Uploaded(call, IO.lift(Stream () => File.OpenRead(path.To()))),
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
        => Typed<TRow>().Bind(typed => Decoded(
            Remote(RemoteHooks.QueryIndex<TRow>(), (mode, filter, limit), typed.Name),
            hits => hits.Traverse(hit => typed.Codec.Decode(hit.Value).Map(value => new Hit<TRow>(value, hit.Score, hit.Highlights))).As()));

    protected internal override Fin<IO<IO<Unit>>> RebuildIndex<TRow>() => Typed<TRow>().Bind(typed => Remote(RemoteHooks.RebuildIndex, unit, typed.Name));

    // --- [CACHE]

    protected internal override Fin<IO<IO<Unit>>> EvictKey(string region, string key) => Remote(RemoteHooks.EvictKey, (region, key));

    protected internal override Fin<IO<IO<Unit>>> EvictTag(string region, string tag) => Remote(RemoteHooks.EvictTag, (region, tag));

    // --- [NOTICES]

    protected internal override Fin<IO<IO<Source<ChangeNotice>>>> Watch(string channel, Option<string> prefix)
        => Streamed(
            RemoteHooks.Watch,
            (channel, prefix),
            static call => from pipe in IO.lift(static () => new Pipe())
                           from opened in IO.liftVAsync(env => pipe.Writer.WriteAsync(MessagePackSerializer.Serialize<RemoteFrame>(new RemoteFrame.Open(call), RemoteFrame.Options), env.Token))
                           select (HttpContent)new StreamContent(pipe.Reader.AsStream()),
            static (_, response, body) => IO.pure(Source.lift(Notices(body, response))));

    protected internal override Fin<IO<IO<Option<long>>>> Publish(string channel, string message) => Remote(RemoteHooks.Publish, (channel, message));

    // --- [EXCHANGES]

    private Fin<IO<IO<TResult>>> Remote<TArgs, TResult>(RemoteHook<TArgs, TResult> hook, TArgs arguments, Option<string> type = default)
        => from offered in guard<Error>(welcome.Hooks.Exists(name => name == hook.Name), () => Fault.Of(DataReason.Unsupported, (address.Endpoint, Hook: hook.Name)))
           from call in hook.Call(arguments, type)
           select batch.Match(
               Some: held => IO.lift(() => held.Calls.Swap(calls => calls.Add(call)).Count - 1)
                   .Map(index => IO.lift(() => held.Replies.Value.At(index).ToFin(Fault.Of(DataReason.Unreadable, (Hook: hook.Name, Index: index))).Bind(hook.Read))),
               None: () => Posted(new RemoteFrame.Run(None, Seq(call)))
                   .Map(replies => IO.lift(replies.Head.ToFin(Fault.Of(DataReason.Unreadable, (Hook: hook.Name, Index: 0))).Bind(hook.Read))));

    private Fin<IO<IO<TValue>>> Streamed<TArgs, TResult, TValue>(RemoteHook<TArgs, TResult> hook, TArgs arguments, Func<RemoteCall, IO<HttpContent>> request,
        Func<TResult, HttpResponseMessage, PipeReader, IO<TValue>> answer)
        => from offered in guard<Error>(welcome.Hooks.Exists(name => name == hook.Name), () => Fault.Of(DataReason.Unsupported, (address.Endpoint, Hook: hook.Name)))
           from unscoped in guard<Error>(batch.IsNone, () => Fault.Of(DataReason.Unsupported, (address.Endpoint, Hook: hook.Name, Scoped: true)))
           from call in hook.Call(arguments, None)
           select request(call)
               .Bind(content => address.Sent(client, content))
               .Bind(response => RemoteAddress.Received(response)
                   .Bind(received => IO.lift(received.First.Replies.Bind(replies => replies.Head.ToFin(Fault.Of(DataReason.Unreadable, (Hook: hook.Name, Index: 0)))).Bind(hook.Read))
                       .Bind(result => answer(result, response, received.Body)))
                   .IfFail(error => IO.lift(fun(response.Dispose)).Bind(_ => IO.fail<TValue>(error))))
               .Map(static value => IO.pure(value));

    private IO<Seq<RemoteReply>> Posted(RemoteFrame.Run run) => address.Answered(client, run).Bind(static answer => IO.lift(answer.Replies));

    private Fin<(StoreCodec<T> Codec, Option<string> Name)> Typed<T>() where T : class
        => from codec in address.Catalog.Codec<T>().ToFin(Fault.Of(DataReason.Unsupported, (address.Endpoint, Type: typeof(T))))
           from offered in guard<Error>(welcome.Types.Exists(static name => name == RemoteCatalog.Named<T>()), () => Fault.Of(DataReason.Unsupported, (address.Endpoint, Type: typeof(T))))
           select (Codec: codec, Name: Some(RemoteCatalog.Named<T>()));

    private static Fin<IO<IO<TValue>>> Decoded<TResult, TValue>(Fin<IO<IO<TResult>>> plan, Func<TResult, Fin<TValue>> decode)
        => plan.Map(stage => stage.Map(read => read.Bind(result => IO.lift(decode(result)))));

    private static IO<HttpContent> Uploaded(RemoteCall call, IO<Stream> source)
        => from content in source
           from pipe in IO.lift(static () => new Pipe())
           from sent in IO.liftAsync(env => MessagePackSerializer
                   .SerializeMessagesAsync(pipe.Writer, Seq<RemoteFrame>(new RemoteFrame.Open(call)).ToAsyncEnumerable().Concat(RemoteFrame.Chunks(content)), RemoteFrame.Options, env.Token)
                   .ToUnit())
               .Bind(_ => IO.liftVAsync(() => pipe.Writer.CompleteAsync().ToUnit()))
               .IfFail(error => IO.liftVAsync(() => pipe.Writer.CompleteAsync(error.ToException()).ToUnit()))
               .Fork()
           select (HttpContent)new StreamContent(pipe.Reader.AsStream());

    private static IO<Unit> Pumped(PipeReader body, PipeWriter content, HttpResponseMessage response)
        => IO.liftVAsync(env => MessagePackSerializer.DeserializeMessagesAsync<RemoteFrame>(body, RemoteFrame.Options, env.Token)
                .AggregateAsync(Seq<RemoteRefusal>(), (refused, frame, token) => frame switch {
                    RemoteFrame.Chunk { Bytes: var bytes } => content.WriteAsync(bytes, token).Map(_ => refused),
                    RemoteFrame.Closed { Refusals: var closed } => ValueTask.FromResult(refused + closed),
                    RemoteFrame.Hello or RemoteFrame.Welcome or RemoteFrame.Run or RemoteFrame.Ran or RemoteFrame.Open or RemoteFrame.Noticed => ValueTask.FromResult(refused),
                }, env.Token))
            .Bind(refusals => IO.liftVAsync(() => content.CompleteAsync(refusals.IsEmpty ? null : RemoteRefusal.Raised(refusals).ToException()).ToUnit()))
            .IfFail(error => IO.liftVAsync(() => content.CompleteAsync(error.ToException()).ToUnit()))
            .Finally(IO.lift(fun(response.Dispose)));

    private static async IAsyncEnumerable<ChangeNotice> Notices(PipeReader body, HttpResponseMessage response, [EnumeratorCancellation] CancellationToken token = default) {
        using HttpResponseMessage held = response;
        await foreach (ChangeNotice notice in MessagePackSerializer.DeserializeMessagesAsync<RemoteFrame>(body, RemoteFrame.Options, token)
            .TakeWhile(static frame => frame is not RemoteFrame.Closed)
            .OfType<RemoteFrame.Noticed>()
            .Select(static noticed => noticed.Notice)
            .ConfigureAwait(false)) {
            yield return notice;
        }
    }
}
