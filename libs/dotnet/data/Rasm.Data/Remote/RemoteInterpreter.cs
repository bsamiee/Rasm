using System.IO.Pipelines;
using System.Net;
using NodaTime;
using Rasm.Data.Files;
using Rasm.Data.Records;
using Rasm.Traversals;

namespace Rasm.Data.Remote;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class RemoteInterpreter(IO<Instant> now, RemoteAddress address, HttpClient client, StoreCapabilities capabilities, FrozenSet<string> types,
    Option<(Atom<Seq<Command>> Commands, Atom<Seq<Reply>> Replies)> scoped = default) : StoreInterpreter(now) {

    // --- [LIFECYCLE]

    protected internal override StoreCapabilities Capabilities => capabilities;

    public override ValueTask DisposeAsync() {
        if (address.Client.IsNone && scoped.IsNone)
            client.Dispose();

        return base.DisposeAsync();
    }

    // --- [SCOPES]

    protected internal override IO<TResult> RunScope<TResult>(Scope scope, Func<StoreInterpreter, Fin<IO<IO<TResult>>>> plan)
        => from _ in IO.lift(Fault.Unless(scoped.IsNone, DataReason.Invalid, (address.Endpoint, Scope: scope)))
           from held in IO.lift(static () => (Commands: Atom(Seq<Command>()), Replies: Atom(Seq<Reply>())))
           from staged in IO.lift(() => plan(new RemoteInterpreter(Now, address, client, capabilities, types, Some(held))))
           from read in staged
           let commands = held.Commands.Value
           from replies in iff(commands.IsEmpty, IO.pure(Seq<Reply>()), Replied(new Frame.Run(Some(scope), commands))).As()
           from stored in held.Replies.SwapIO(_ => replies)
           from value in read
           select value;

    // --- [DOCUMENTS]

    protected internal override Fin<IO<IO<Option<Stored<EncodedBytes>>>>> GetDocument(string collection, string key)
        => Unary(StoreCapabilities.Documents, new Command.GetDocument(collection, key), static (Reply.Document doc) => doc.Value);

    protected internal override Fin<IO<IO<Revision>>> PutDocument(string collection, string key, EncodedBytes content, Option<int> version, Option<Precondition> when)
        => Unary(StoreCapabilities.Documents, new Command.PutDocument(collection, key, content, version, when), static (Reply.Revised revised) => revised.Value);

    protected internal override Fin<IO<IO<bool>>> DeleteDocument(string collection, string key, Option<Precondition> when)
        => Unary(StoreCapabilities.DeleteDocument, new Command.DeleteDocument(collection, key, when), static (Reply.Flag flag) => flag.Value);

    protected internal override Fin<IO<IO<Seq<Stored<Unit>>>>> ListDocuments(string collection, Page page)
        => Unary(StoreCapabilities.Documents, new Command.ListDocuments(collection, page), static (Reply.Documents docs) => docs.Value);

    // --- [VALUES]

    protected internal override Fin<IO<IO<Option<(EncodedBytes Value, Revision Revision)>>>> GetValue(string keyspace, string key)
        => Unary(StoreCapabilities.Values, new Command.GetValue(keyspace, key), static (Reply.Entry entry) => entry.Value);

    protected internal override Fin<IO<IO<Revision>>> SetValue(string keyspace, string key, EncodedBytes value, Option<Precondition> when, Option<NodaTime.Duration> expiry)
        => Unary(StoreCapabilities.Values, new Command.SetValue(keyspace, key, value, when, expiry), static (Reply.Revised revised) => revised.Value);

    protected internal override Fin<IO<IO<bool>>> RemoveValue(string keyspace, string key, Option<Precondition> when)
        => Unary(StoreCapabilities.Values, new Command.RemoveValue(keyspace, key, when), static (Reply.Flag flag) => flag.Value);

    protected internal override Fin<IO<IO<Seq<string>>>> ScanValues(string keyspace, Page page)
        => Unary(StoreCapabilities.Values, new Command.ScanValues(keyspace, page), static (Reply.Strings strings) => strings.Value);

    // --- [ROWS]

    protected internal override Fin<IO<IO<Seq<TRow>>>> SelectRows<TRow>(Option<Filter<TRow>> where, Seq<(ColumnRef<TRow> Column, SortOrder Order)> order, Option<int> limit,
        Option<Scope> scope)
        => Typed<TRow>().Bind(codec => Parsed(
            StoreCapabilities.Rows,
            new Command.SelectRows(
                RemoteCatalog.Named<TRow>(),
                where.Map(static filter => FilterExpression.From(filter)),
                order.Map(static item => (Column: item.Column.MemberName, item.Order)),
                limit),
            (Reply.Encoded rows) => rows.Value.Traverse(codec.Decode).As()));

    protected internal override Fin<IO<IO<long>>> WriteRows<TRow>(WriteMode mode, Seq<TRow> rows, Option<Scope> scope)
        => from codec in Typed<TRow>()
           from encoded in rows.Traverse(codec.Encode).As()
           from plan in Counted(StoreCapabilities.Rows, new Command.WriteRows(RemoteCatalog.Named<TRow>(), mode, encoded))
           select plan;

    protected internal override Fin<IO<IO<long>>> UpdateRows<TRow>(Filter<TRow> where, Seq<FieldUpdate<TRow>> updates, Option<Scope> scope)
        => Typed<TRow>().Bind(_ => Counted(
            StoreCapabilities.MutateRows,
            new Command.UpdateRows(
                RemoteCatalog.Named<TRow>(),
                FilterExpression.From(where),
                updates.Map(static field => (Column: field.Column.MemberName, field.Value)))));

    protected internal override Fin<IO<IO<long>>> DeleteRows<TRow>(Filter<TRow> where, Option<Scope> scope)
        => Typed<TRow>().Bind(_ => Counted(StoreCapabilities.MutateRows, new Command.DeleteRows(RemoteCatalog.Named<TRow>(), FilterExpression.From(where))));

    private Fin<IO<IO<long>>> Counted(StoreCapabilities required, Command command) => Parsed(required, command, (Reply.Count count) => One(count.Value));

    protected internal override Fin<IO<IO<Seq<SchemaStep>>>> Reconcile(SchemaMode mode)
        => Unary(StoreCapabilities.Rows, new Command.Reconcile(mode), static (Reply.SchemaSteps steps) => steps.Value);

    protected internal override Fin<IO<IO<Seq<MaintenanceStep>>>> Maintain(MaintenanceMode mode, Retention retention)
        => Unary(StoreCapabilities.Maintain, new Command.Maintain(mode, retention), static (Reply.MaintenanceSteps steps) => steps.Value);

    // --- [EVENTS]

    protected internal override Fin<IO<IO<StreamReceipt>>> AppendEvents<TEvent>(StreamKey stream, Seq<TEvent> events, Option<Precondition> when,
        Seq<(string Kind, string Value)> tags)
        => from codec in Typed<TEvent>()
           from encoded in events.Traverse(codec.Encode).As()
           from plan in Unary(
               StoreCapabilities.Events,
               new Command.AppendEvents(RemoteCatalog.Named<TEvent>(), stream, encoded, when, tags),
               static (Reply.Receipt receipt) => receipt.Value)
           select plan;

    protected internal override Fin<IO<IO<Seq<RecordedEvent<TEvent>>>>> ReadEvents<TEvent>(Option<StreamKey> stream, Seq<(string Kind, string Value)> tags, long fromSequence,
        Option<int> limit)
        => Typed<TEvent>().Bind(codec => Parsed(
            StoreCapabilities.Events,
            new Command.ReadEvents(RemoteCatalog.Named<TEvent>(), stream, tags, fromSequence, limit),
            (Reply.Events events) => events.Value.Traverse(recorded => Reply.Convert(recorded, codec.Decode)).As()));

    // --- [QUEUES]

    protected internal override Fin<IO<IO<WriteOutcome<WorkId>>>> Enqueue(string queue, string partition, EncodedBytes data, int priority, int maxAttempts,
        Option<NodaTime.Duration> delay, Option<Dedupe> dedupe)
        => Unary(
            StoreCapabilities.Queues,
            new Command.Enqueue(queue, partition, data, priority, maxAttempts, delay, dedupe),
            static (Reply.Work work) => work.Value);

    protected internal override Fin<IO<IO<Seq<Lease<EncodedBytes, EncodedBytes>>>>> Lease(string queue, WorkerId worker, NodaTime.Duration lease, int count,
        Option<string> partition) => Unary(StoreCapabilities.Queues, new Command.Lease(queue, worker, lease, count, partition), static (Reply.Leases leases) => leases.Value);

    protected internal override Fin<IO<IO<LeaseOutcome>>> UpdateLease(string queue, WorkId id, DeliveryToken token, LeaseAction action)
        => Unary(StoreCapabilities.Queues, new Command.UpdateLease(queue, id, token, action), static (Reply.LeaseStatus outcome) => outcome.Value);

    protected internal override Fin<IO<IO<bool>>> Release(string queue, WorkId id, ReleaseAction action)
        => Unary(StoreCapabilities.Queues, new Command.Release(queue, id, action), static (Reply.Flag flag) => flag.Value);

    protected internal override Fin<IO<IO<Seq<WorkItem<EncodedBytes, EncodedBytes>>>>> Inspect(string queue, WorkFilter where)
        => Unary(StoreCapabilities.Queues, new Command.Inspect(queue, where), static (Reply.WorkItems items) => items.Value);

    // --- [BLOBS]

    protected internal override Fin<IO<IO<Option<BlobMeta>>>> HeadBlob(string key)
        => Parsed(StoreCapabilities.Blobs, new Command.HeadBlob(key), (Reply.Blobs blobs) => Solo(blobs.Value));

    protected internal override Fin<IO<IO<Option<(BlobMeta Meta, Stream Content)>>>> ReadBlob(string key, BlobRead read)
        => Streamed(StoreCapabilities.Blobs, new StreamRequest.ReadBlob(key, read)).Map(stream => (
                from response in use(address.Sent(client, new Frame.Open(stream)))
                from opened in use(address.Opened(response, static frame => frame.Acknowledged<Reply.Blobs>()),
                    static held => IO.liftVAsync(() => held.Body.CompleteAsync().ToUnit()))
                from found in IO.lift(Solo(opened.Reply.Value))
                from result in found.Match(
                    Some: meta => Piped(key, response, opened.Body, read, meta).Map(content => Some((Meta: meta, Content: content))),
                    None: () => IO.liftVAsync(() => opened.Body.CompleteAsync().ToUnit())
                        .Ensuring(IO.lift(response.Dispose))
                        .Map(static _ => Option<(BlobMeta Meta, Stream Content)>.None))
                select result)
            .BracketFail()
            .Staged());

    protected internal override Fin<IO<IO<WriteOutcome<FileReceipt>>>> WriteBlob(BlobTarget target, BlobSource source, BlobHeaders headers, Option<Precondition> when)
        => source switch {
            BlobSource.Bytes { Data: var data } when scoped.IsSome || data.Length <= Frame.ChunkBytes
                => Unary(StoreCapabilities.Blobs, new Command.WriteBlob(target, data, headers, when), static (Reply.File file) => file.Value),
            BlobSource.Bytes { Data: var data } => Uploaded(target, headers, when, writer => Frame.WriteChunks(data, writer)),
            BlobSource.Stored { Key: var key }
                => Unary(StoreCapabilities.Blobs, new Command.CopyBlob(target, key, headers, when), static (Reply.File file) => file.Value),
            BlobSource.File { Path: var path } => Uploaded(target, headers, when, writer => path.Opened().Bind(content => Frame.Pump(content, writer)).Bracket()),
            BlobSource.Writer { Encode: var encode } => Uploaded(target, headers, when, writer => (
                from pipe in IO.lift(static () => new Pipe(new PipeOptions(useSynchronizationContext: false)))
                from encoding in use(Frame.Completed(pipe.Writer, IO.lift(() => encode(pipe.Writer.AsStream())).Flatten()).IfFail(unit).Fork(), static fork => fork.Cancel)
                from reader in useAsync(() => pipe.Reader.AsStream())
                from pumped in Frame.Pump(reader, writer)
                select pumped).Bracket()),
        };

    protected internal override Fin<IO<IO<bool>>> DeleteBlob(string key, Option<Precondition> when)
        => Unary(StoreCapabilities.Blobs, new Command.DeleteBlob(key, when), static (Reply.Flag flag) => flag.Value);

    protected internal override Fin<IO<IO<Seq<BlobMeta>>>> ListBlobs(Page page)
        => Unary(StoreCapabilities.Blobs, new Command.ListBlobs(page), static (Reply.Blobs blobs) => blobs.Value);

    protected internal override Fin<IO<IO<Uri>>> PresignBlob(string key, PresignMethod method, NodaTime.Duration expiry)
        => Unary(StoreCapabilities.PresignBlob, new Command.PresignBlob(key, method, expiry), static (Reply.Link link) => link.Value);

    // --- [STAGES]

    protected internal override Fin<IO<IO<StageManifest>>> PrepareStage(Guid stageId, string prefix, Seq<(string RelativeName, string DestinationKey)> entries)
        => Parsed<Reply.Manifests, StageManifest>(StoreCapabilities.Stages, new Command.PrepareStage(stageId, prefix, entries), Manifest);

    protected internal override Fin<IO<IO<StageManifest>>> SealStage(Guid stageId, string prefix, DigestKind digest)
        => Parsed<Reply.Manifests, StageManifest>(StoreCapabilities.Stages, new Command.SealStage(stageId, prefix, digest), Manifest);

    protected internal override Fin<IO<IO<StageManifest>>> CommitStage(Guid stageId, string prefix, Option<Precondition> when)
        => Parsed<Reply.Manifests, StageManifest>(StoreCapabilities.Stages, new Command.CommitStage(stageId, prefix, when), Manifest);

    protected internal override Fin<IO<IO<Unit>>> DiscardStage(Guid stageId, string prefix)
        => Unary(StoreCapabilities.Stages, new Command.DiscardStage(stageId, prefix), static (Reply.Void _) => unit);

    protected internal override Fin<IO<IO<Seq<StageManifest>>>> RecoverStages(string prefix, NodaTime.Duration staleAfter, Option<Precondition> when)
        => Unary(StoreCapabilities.Stages, new Command.RecoverStages(prefix, staleAfter, when), static (Reply.Manifests manifests) => manifests.Value);

    // --- [SEARCH]

    protected internal override Fin<IO<IO<Seq<Hit<TRow>>>>> QueryIndex<TRow>(SearchMode mode, Option<Filter<TRow>> filter, int limit)
        => from codec in Typed<TRow>()
           let query = new Command.QueryIndex(RemoteCatalog.Named<TRow>(), mode, filter.Map(static held => FilterExpression.From(held)), limit)
           from plan in Parsed(StoreCapabilities.Search, query, (Reply.Hits hits) => hits.Value.Traverse(hit => Reply.Convert(hit, codec.Decode)).As())
           select plan;

    protected internal override Fin<IO<IO<Unit>>> RebuildIndex<TRow>()
        => Typed<TRow>().Bind(_ => Unary(StoreCapabilities.Search, new Command.RebuildIndex(RemoteCatalog.Named<TRow>()), static (Reply.Void _) => unit));

    // --- [CACHE]

    protected internal override Fin<IO<IO<Unit>>> EvictKey(string region, string key)
        => Unary(StoreCapabilities.Cache, new Command.EvictKey(region, key), static (Reply.Void _) => unit);

    protected internal override Fin<IO<IO<Unit>>> EvictTag(string region, string tag)
        => Unary(StoreCapabilities.Cache, new Command.EvictTag(region, tag), static (Reply.Void _) => unit);

    // --- [NOTICES]

    protected internal override Fin<IO<IO<Source<ChangeNotice>>>> Watch(string channel, Option<string> prefix)
        => Notices(StoreCapabilities.Watch, new StreamRequest.Watch(channel, prefix));

    protected internal override Fin<IO<IO<Source<ChangeNotice>>>> Follow(string subscriber, Seq<string> channels)
        => Notices(StoreCapabilities.Follow, new StreamRequest.Follow(subscriber, channels));

    protected internal override Fin<IO<IO<Option<long>>>> Publish(string channel, string message)
        => Unary(StoreCapabilities.Publish, new Command.Publish(channel, message), static (Reply.Count count) => count.Value);

    // --- [EXCHANGES]

    private Fin<IO<IO<TResult>>> Unary<TRemote, TResult>(StoreCapabilities required, Command command, Func<TRemote, TResult> read) where TRemote : Reply
        => Parsed<TRemote, TResult>(required, command, value => read(value));

    private Fin<IO<IO<TResult>>> Parsed<TRemote, TResult>(StoreCapabilities required, Command command, Func<TRemote, Fin<TResult>> read) where TRemote : Reply
        => Fault.Unless(Capabilities.HasFlag(required), DataReason.Unsupported, (address.Endpoint, Command: command.GetType()))
            .Map(_ => scoped.Match(
                Some: held => held.Commands.SwapIO(commands => commands.Add(command))
                    .Map(commands => IO.lift(() => Reply.At<TRemote>(held.Replies.Value, commands.Count - 1).Bind(read))),
                None: () => Replied(new Frame.Run(None, [command]))
                    .Map(replies => IO.lift(Reply.At<TRemote>(replies, 0).Bind(read)))));

    private Fin<StreamRequest> Streamed(StoreCapabilities required, StreamRequest stream)
        => Fault.Unless(scoped.IsNone, DataReason.Unsupported, (address.Endpoint, Stream: stream.GetType(), Scope: typeof(Scope)))
            .Bind(_ => Fault.Unless(Capabilities.HasFlag(required), DataReason.Unsupported, (address.Endpoint, Stream: stream.GetType())))
            .Map(_ => stream);

    private Fin<IO<IO<Source<ChangeNotice>>>> Notices(StoreCapabilities required, StreamRequest stream)
        => Streamed(required, stream).Map(opened => IO.pure(MonadIO
                .liftIO<Source, PipeReader>(
                    from response in use(address.Sent(client, new Frame.Open(opened)))
                    from ack in use(address.Opened(response, static frame => frame.Acknowledged<Reply.Void>()),
                        static held => IO.liftVAsync(() => held.Body.CompleteAsync().ToUnit()))
                    select ack.Body)
                .As()
                .Bind(body => Frame.Received<Frame.Noticed>(body, address.Refused))
                .Map(static frame => frame.Notice))
            .Staged());

    private Fin<IO<IO<WriteOutcome<FileReceipt>>>> Uploaded(BlobTarget target, BlobHeaders headers, Option<Precondition> when, Func<PipeWriter, IO<bool>> send)
        => Streamed(StoreCapabilities.Blobs, new StreamRequest.WriteBlob(target, headers, when)).Map(stream =>
            address.Posted(
                    address.Sent(client, new FramesContent(writer => new Frame.Open(stream).Streamed(writer, send)) { Headers = { ContentType = Frame.Media } }),
                    static frame => frame.Acknowledged<Reply.File>())
                .Map(static file => file.Value)
                .Staged());

    private IO<Stream> Piped(string key, HttpResponseMessage response, PipeReader body, BlobRead read, BlobMeta meta)
        => from expected in read is BlobRead.Verified
               ? IO.lift(meta.Digest.ToFin(Fault.Of(DataReason.Unreadable, key)).Map(Some))
               : IO.pure(Option<ContentDigest>.None)
           from pipe in IO.lift(static () => new Pipe(new PipeOptions(useSynchronizationContext: false)))
           from pump in Frame.Completed(pipe.Writer, Frame.Received<Frame.Chunk>(body, address.Refused)
                   .ReduceIO(unit, (_, chunk) => IO.liftVAsync(env => pipe.Writer.WriteAsync(chunk.Bytes, env.Token))
                       .Map(static flushed => flushed.IsCompleted ? Reduced.Done(unit) : Reduced.Unit)))
               .IfFail(unit)
               .Ensuring(IO.liftVAsync(() => body.CompleteAsync().ToUnit()).Ensuring(IO.lift(response.Dispose)))
               .Fork()
           select (Stream)new PumpStream(
               expected.Fold(pipe.Reader.AsStream(), static (content, digest) => new DigestStream(content, digest.Kind, expected: digest)),
               pump);

    private IO<Seq<Reply>> Replied(Frame.Run run) => address.Posted(address.Sent(client, run), answer => answer.Replies(run.Commands.Count));

    private Fin<T> One<T>(Option<T> value) => value.ToFin(Fault.Of(DataReason.Unreadable, (address.Endpoint, Value: typeof(T))));

    private Fin<StageManifest> Manifest(Reply.Manifests manifests) => One(manifests.Value.Count is 1 ? manifests.Value.Head : None);

    private Fin<Option<BlobMeta>> Solo(Seq<BlobMeta> blobs) => Fault.Unless(blobs.Count <= 1, DataReason.Unreadable, (address.Endpoint, Blobs: blobs.Count)).Map(_ => blobs.Head);

    private Fin<StoreCodec<T>> Typed<T>() where T : class
        => address.Catalog.Codec<T>()
            .Filter(_ => types.Contains(RemoteCatalog.Named<T>()))
            .ToFin(Fault.Of(DataReason.Unsupported, (address.Endpoint, Type: typeof(T))));
}

file sealed class FramesContent(Func<PipeWriter, IO<bool>> send) : HttpContent {
    private static readonly StreamPipeWriterOptions s_writer = new(leaveOpen: true);

    protected override Task SerializeToStreamAsync(Stream stream, TransportContext? context) => SerializeToStreamAsync(stream, context, CancellationToken.None);

    protected override Task SerializeToStreamAsync(Stream stream, TransportContext? context, CancellationToken cancellationToken)
        => IO.lift(() => PipeWriter.Create(stream, s_writer))
            .Bind(writer => Frame.Completed(writer, send(writer)))
            .RunAsync(cancellationToken)
            .AsTask();

    protected override bool TryComputeLength(out long length) {
        length = 0;
        return false;
    }
}

file sealed class PumpStream(Stream inner, ForkIO<Unit> pump) : Stream {
    private int _disposed;

    public override bool CanRead => inner.CanRead;

    public override bool CanSeek => false;

    public override bool CanWrite => false;

    public override long Length => throw new NotSupportedException();

    public override long Position { get => throw new NotSupportedException(); set => throw new NotSupportedException(); }

    public override int Read(Span<byte> buffer) => inner.Read(buffer);

    public override int Read(byte[] buffer, int offset, int count) => inner.Read(buffer, offset, count);

    public override ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken cancellationToken = default) => inner.ReadAsync(buffer, cancellationToken);

    public override Task<int> ReadAsync(byte[] buffer, int offset, int count, CancellationToken cancellationToken) => inner.ReadAsync(buffer, offset, count, cancellationToken);

    public override Task CopyToAsync(Stream destination, int bufferSize, CancellationToken cancellationToken) => inner.CopyToAsync(destination, bufferSize, cancellationToken);

    public override void CopyTo(Stream destination, int bufferSize) => inner.CopyTo(destination, bufferSize);

    public override void Flush() => throw new NotSupportedException();

    public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();

    public override void SetLength(long value) => throw new NotSupportedException();

    public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();

    public override ValueTask DisposeAsync() {
        if (Interlocked.Exchange(ref _disposed, 1) is not 0)
            return ValueTask.CompletedTask;

        _ = pump.Cancel.Run();
        GC.SuppressFinalize(this);
        return inner.DisposeAsync();
    }

    protected override void Dispose(bool disposing) {
        if (!disposing || Interlocked.Exchange(ref _disposed, 1) is not 0) {
            base.Dispose(disposing);
            return;
        }

        _ = pump.Cancel.Run();
        inner.Dispose();
        base.Dispose(disposing);
    }
}
