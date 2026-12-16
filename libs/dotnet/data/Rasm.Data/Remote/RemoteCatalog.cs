using System.Collections.Generic;
using System.Globalization;
using System.IO.Pipelines;
using System.Net.Http.Headers;
using System.Reflection;
using CommunityToolkit.HighPerformance.Buffers;
using MessagePack;
using Rasm.Data.Documents;
using Rasm.Data.Files;
using Rasm.Data.Records;

namespace Rasm.Data.Remote;

// --- [MODELS] --------------------------------------------------------------------------

[MessagePackObject(true)]
[UnionTag<Hello>(0)]
[UnionTag<Welcome>(1)]
[UnionTag<Run>(2)]
[UnionTag<Ran>(3)]
[UnionTag<Open>(4)]
[UnionTag<Chunk>(5)]
[UnionTag<Noticed>(6)]
[UnionTag<Closed>(7)]
internal closed record RemoteFrame {
    internal const int Protocol = 3;

    internal static MessagePackSerializerOptions Options { get; } = StoreCodec.MessagePackOptions().WithFraming();

    internal static int ChunkBytes { get; } = (int)PipeOptions.Default.PauseWriterThreshold;

    internal static MediaTypeHeaderValue Media => new("application/x-msgpack");

    internal Fin<TFrame> Expect<TFrame>() where TFrame : RemoteFrame
        => this switch {
            TFrame expected => expected,
            Closed { Refusals: var refusals } => RemoteRefusal.Raised(refusals),
            Hello or Welcome or Run or Ran or Open or Chunk or Noticed => Fault.Of(DataReason.Unreadable, (Expected: typeof(TFrame), Frame: GetType())),
        };

    internal IO<bool> Written(PipeWriter output)
        => IO.lift(() => MessagePackSerializer.Serialize(output, this, Options))
            .Bind(_ => IO.liftVAsync(env => output.FlushAsync(env.Token)))
            .Map(static flushed => !flushed.IsCompleted);

    internal static IO<RemoteFrame> Read(PipeReader input) => IO.liftVAsync(env => MessagePackSerializer.DeserializeAsync<RemoteFrame>(input, Options, env.Token));

    internal static Source<RemoteFrame> Received(PipeReader input)
        => MonadIO.liftIO<Source, IAsyncEnumerable<Option<RemoteFrame>>>(IO.token.Map(token => MessagePackSerializer
                .DeserializeMessagesAsync<RemoteFrame>(input, Options, token)
                .Select(static frame => Some(frame))
                .Append(Option<RemoteFrame>.None)
                .TakeWhile(static frame => !frame.Exists(static held => held is Closed { Refusals.IsEmpty: true }))))
            .As()
            .Bind(static frames => Source.lift(frames))
            .Bind(static frame => MonadIO.liftIO<Source, RemoteFrame>(IO.lift(frame
                .ToFin(Fault.Of(DataReason.Unavailable, typeof(Closed)))
                .Bind(static held => held switch {
                    Closed { Refusals: var refusals } => Fin.Fail<RemoteFrame>(RemoteRefusal.Raised(refusals)),
                    Hello or Welcome or Run or Ran or Open or Chunk or Noticed => held,
                }))).As());

    internal static IO<IAsyncEnumerable<RemoteFrame>> Chunks(Stream content)
        => use(static () => MemoryOwner<byte>.Allocate(ChunkBytes)).Map(buffer => AsyncEnumerable.InfiniteSequence(0, 1)
            .Select((_, token) => content.ReadAtLeastAsync(buffer.Memory, buffer.Length, throwOnEndOfStream: false, token))
            .TakeWhile(static count => count > 0)
            .Select(RemoteFrame (count) => new Chunk(buffer.Memory[..count])));

    internal sealed record Hello(int Version) : RemoteFrame;

    internal sealed record Welcome(Seq<string> Hooks, Seq<string> Types, Seq<Scope> Scopes) : RemoteFrame;

    internal sealed record Run(Option<Scope> Scope, Seq<RemoteCall> Calls) : RemoteFrame;

    internal sealed record Ran(Seq<RemoteReply> Replies) : RemoteFrame;

    internal sealed record Open(RemoteCall Call) : RemoteFrame;

    internal sealed record Chunk(ReadOnlyMemory<byte> Bytes) : RemoteFrame;

    internal sealed record Noticed(ChangeNotice Notice) : RemoteFrame;

    internal sealed record Closed(Seq<RemoteRefusal> Refusals) : RemoteFrame;
}

[MessagePackObject(true)]
internal sealed record RemoteCall(string Hook, Option<string> Type, ReadOnlyMemory<byte> Arguments);

[MessagePackObject(true)]
internal sealed record RemoteRefusal(DataReason Reason, string Subject, Option<int> Index) {
    internal static Seq<RemoteRefusal> Of(Error error)
        => toSeq(error.AsIterable()).Map(static leaf => leaf.Filter<Fault<DataReason>>().Head switch {
            Fault<DataReason> fault => new RemoteRefusal(fault.Reason.IfNone(DataReason.Unavailable), string.Create(CultureInfo.InvariantCulture, $"{fault.Subject}"), fault.Index),
            _ => new RemoteRefusal(leaf.HasException<MessagePackSerializationException>() ? DataReason.Unreadable : DataReason.Unavailable, leaf.Message, None),
        });

    internal static Error Raised(Seq<RemoteRefusal> refusals) => Error.Many(refusals.Map<Error>(static refusal => Fault.Of(refusal.Reason, refusal.Subject, refusal.Index)));
}

[MessagePackObject(true)]
[UnionTag<Done>(0)]
[UnionTag<Refused>(1)]
internal closed record RemoteReply {
    internal sealed record Done(ReadOnlyMemory<byte> Value) : RemoteReply;

    internal sealed record Refused(Seq<RemoteRefusal> Refusals) : RemoteReply;
}

internal sealed record RemoteHook<TArgs, TResult>(string Name) {
    internal Fin<RemoteCall> Call(TArgs arguments, Option<string> type)
        => Try.lift(() => new RemoteCall(Name, type, MessagePackSerializer.Serialize(arguments, RemoteFrame.Options)))
            .Run()
            .MapFail(error => Fault.Of(DataReason.Invalid, (Hook: Name, Arguments: typeof(TArgs)), inner: error));

    internal Fin<TResult> Read(Seq<RemoteReply> replies, int index)
        => replies.At(index).ToFin(Fault.Of(DataReason.Unreadable, (Hook: Name, Index: index))).Bind(reply => reply switch {
            RemoteReply.Done { Value: var value } => Decoded<TResult>(value),
            RemoteReply.Refused { Refusals: var refusals } => RemoteRefusal.Raised(refusals),
        });

    internal RemoteFrame Done(TResult value) => new RemoteFrame.Ran([new RemoteReply.Done(Encoded(value))]);

    internal Op<TValue> Planned<TValue>(ReadOnlyMemory<byte> arguments, Func<StoreInterpreter, TArgs, Option<Scope>, Fin<IO<IO<TValue>>>> run)
        => new Planned<TValue>(Idempotent: false, (target, scope) => Decoded<TArgs>(arguments).Bind(decoded => run(target, decoded, scope)));

    internal (string Name, Func<ReadOnlyMemory<byte>, Op<ReadOnlyMemory<byte>>> Serve) Served(Func<StoreInterpreter, TArgs, Option<Scope>, Fin<IO<IO<TResult>>>> run)
        => (Name, arguments => Planned(arguments, run).Map(Encoded));

    private ReadOnlyMemory<byte> Encoded(TResult value) => MessagePackSerializer.Serialize(value, RemoteFrame.Options);

    private Fin<TValue> Decoded<TValue>(ReadOnlyMemory<byte> bytes)
        => Try.lift(() => MessagePackSerializer.Deserialize<TValue>(bytes.Span, RemoteFrame.Options))
            .Run()
            .MapFail(error => Fault.Of(DataReason.Unreadable, (Hook: Name, Value: typeof(TValue)), inner: error));
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class RemoteCatalog {
    private static readonly Seq<Scope> s_scopes = [new Scope.ReadTransaction(), new Scope.WriteTransaction(), new Scope.Batch()];

    private readonly HashMap<string, Entry> _entries;

    private RemoteCatalog(HashMap<string, Entry> entries) => _entries = entries;

    public static RemoteCatalog Empty { get; } = new(HashMap<string, Entry>());

    internal Seq<string> Types => toSeq(_entries.Keys);

    public RemoteCatalog WithType<T>(StoreCodec<T> codec) where T : class => new(_entries.AddOrUpdate(Named<T>(), new Entry<T>(codec)));

    internal static string Named<T>() => typeof(T).FullName ?? typeof(T).Name;

    internal Option<StoreCodec<T>> Codec<T>() where T : class => _entries.Find(Named<T>()).Bind(static entry => entry is Entry<T> typed ? Some(typed.Codec) : None);

    public IO<Unit> Handle(Store target, PipeReader input, PipeWriter output)
        => RemoteFrame.Read(input)
            .Bind(frame => Answered(target, frame, input, output))
            .IfFail(error => new RemoteFrame.Closed(RemoteRefusal.Of(error)).Written(output))
            .Map(static _ => unit);

    private IO<bool> Answered(Store target, RemoteFrame frame, PipeReader input, PipeWriter output)
        => frame switch {
            RemoteFrame.Hello { Version: RemoteFrame.Protocol } => Welcomed(target.Interpreter).Written(output),
            RemoteFrame.Run run => target.Run(run.Scope.Fold(run.Calls.Traverse(Planned).As(), static (calls, scope) => calls.In(scope)))
                .Map(RemoteFrame (values) => new RemoteFrame.Ran(values.Map<RemoteReply>(static value => new RemoteReply.Done(value))))
                .IfFail(error => new RemoteFrame.Ran(run.Calls.Map<RemoteReply>(_ => new RemoteReply.Refused(RemoteRefusal.Of(error)))))
                .Bind(ran => ran.Written(output)),
            RemoteFrame.Open { Call: var call } => IO.lift(RemoteHooks.Streamed.Find(call.Hook).ToFin(Fault.Of(DataReason.Unsupported, (call.Hook, call.Type))))
                .Bind(open => open(target, call.Arguments, input, output)),
            RemoteFrame.Hello or RemoteFrame.Welcome or RemoteFrame.Ran or RemoteFrame.Chunk or RemoteFrame.Noticed or RemoteFrame.Closed
                => IO.fail<bool>(Fault.Of(DataReason.Unsupported, frame)),
        };

    private RemoteFrame.Welcome Welcomed(StoreInterpreter target)
        => new(
            toSeq(target.GetType().GetMethods(BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic))
                .Filter(static method => method.DeclaringType != typeof(StoreInterpreter) && method.GetBaseDefinition().DeclaringType == typeof(StoreInterpreter))
                .Bind(static method => method.Name is nameof(StoreInterpreter.Connection) or nameof(StoreInterpreter.Connected)
                    ? Seq(nameof(StoreInterpreter.SelectRows), nameof(StoreInterpreter.WriteRows), nameof(StoreInterpreter.UpdateRows), nameof(StoreInterpreter.DeleteRows))
                    : Seq(method.Name))
                .Distinct(),
            Types,
            s_scopes.Filter(scope => target.Accepts(scope).IsSucc));

    private Op<ReadOnlyMemory<byte>> Planned(RemoteCall call)
        => call.Type
            .Match(Some: type => _entries.Find(type).Bind(entry => entry.Hooks.Find(call.Hook)), None: () => RemoteHooks.Served.Find(call.Hook))
            .Map(serve => serve(call.Arguments))
            .IfNone(() => new Planned<ReadOnlyMemory<byte>>(Idempotent: false, (_, _) => Fault.Of(DataReason.Unsupported, (call.Hook, call.Type))));

    private abstract record Entry {
        internal abstract HashMap<string, Func<ReadOnlyMemory<byte>, Op<ReadOnlyMemory<byte>>>> Hooks { get; }
    }

    private sealed record Entry<T>(StoreCodec<T> Codec) : Entry where T : class {
        internal override HashMap<string, Func<ReadOnlyMemory<byte>, Op<ReadOnlyMemory<byte>>>> Hooks { get; } = toHashMap(Seq(
            RemoteHooks.SelectRows<T>().Served((target, arguments, scope) => target
                .SelectRows(arguments.Where, arguments.Order, arguments.Limit, scope)
                .Then(rows => IO.lift(rows.Traverse(Codec.Encode).As()))),
            RemoteHooks.WriteRows.Served((target, arguments, scope) => arguments.Rows.Traverse(Codec.Decode).As().Bind(rows => target.WriteRows(arguments.Mode, rows, scope))),
            RemoteHooks.UpdateRows<T>().Served(static (target, arguments, scope) => target.UpdateRows(arguments.Where, arguments.Updates, scope)),
            RemoteHooks.DeleteRows<T>().Served(static (target, where, scope) => target.DeleteRows(where, scope)),
            RemoteHooks.AppendEvents.Served((target, arguments, _) => arguments.Events
                .Traverse(Codec.Decode)
                .As()
                .Bind(events => target.AppendEvents(arguments.Stream, events, arguments.When, arguments.Tags))),
            RemoteHooks.ReadEvents.Served((target, arguments, _) => target
                .ReadEvents<T>(arguments.Stream, arguments.Tags, arguments.FromSequence, arguments.Limit)
                .Then(events => IO.lift(events
                    .Traverse(recorded => Codec.Encode(recorded.Data).Map(data => new RecordedEvent<EncodedBytes>(recorded.Stream, recorded.Version, recorded.Sequence, recorded.At, data, recorded.Tags)))
                    .As()))),
            RemoteHooks.QueryIndex<T>().Served((target, arguments, _) => target
                .QueryIndex(arguments.Mode, arguments.Filter, arguments.Limit)
                .Then(hits => IO.lift(hits
                    .Traverse(hit => Codec.Encode(hit.Value).Map(value => new Hit<EncodedBytes>(value, hit.Score, hit.Highlights)))
                    .As()))),
            RemoteHooks.RebuildIndex.Served(static (target, _, _) => target.RebuildIndex<T>())));
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class RemoteHooks {
    internal static RemoteHook<(string Collection, string Key), Option<Stored<EncodedBytes>>> GetDocument { get; } = new(nameof(StoreInterpreter.GetDocument));
    internal static RemoteHook<(string Collection, string Key, EncodedBytes Content, Option<int> Version, Option<Precondition> When), Revision> PutDocument { get; } =
        new(nameof(StoreInterpreter.PutDocument));
    internal static RemoteHook<(string Collection, string Key, Option<Precondition> When), bool> DeleteDocument { get; } = new(nameof(StoreInterpreter.DeleteDocument));
    internal static RemoteHook<(string Collection, Option<string> Prefix, Option<int> Limit), Seq<Stored<Unit>>> ListDocuments { get; } = new(nameof(StoreInterpreter.ListDocuments));
    internal static RemoteHook<(string Keyspace, string Key), Option<EncodedBytes>> GetValue { get; } = new(nameof(StoreInterpreter.GetValue));
    internal static RemoteHook<(string Keyspace, string Key, EncodedBytes Value, Option<Precondition> When, Option<NodaTime.Duration> Expiry), Unit> SetValue { get; } =
        new(nameof(StoreInterpreter.SetValue));
    internal static RemoteHook<(string Keyspace, string Key, Option<Precondition> When), bool> RemoveValue { get; } = new(nameof(StoreInterpreter.RemoveValue));
    internal static RemoteHook<(string Keyspace, Option<string> Prefix, Option<int> Limit), Seq<string>> ScanValues { get; } = new(nameof(StoreInterpreter.ScanValues));
    internal static RemoteHook<(WriteMode Mode, Seq<EncodedBytes> Rows), long> WriteRows { get; } = new(nameof(StoreInterpreter.WriteRows));
    internal static RemoteHook<SchemaMode, Seq<SchemaStep>> Reconcile { get; } = new(nameof(StoreInterpreter.Reconcile));
    internal static RemoteHook<(MaintenanceMode Mode, Retention Retention), Seq<MaintenanceStep>> Maintain { get; } = new(nameof(StoreInterpreter.Maintain));
    internal static RemoteHook<(StreamKey Stream, Seq<EncodedBytes> Events, Option<Precondition> When, Seq<(string Kind, string Value)> Tags), StreamReceipt> AppendEvents { get; } =
        new(nameof(StoreInterpreter.AppendEvents));
    internal static RemoteHook<(Option<StreamKey> Stream, Seq<(string Kind, string Value)> Tags, long FromSequence, Option<int> Limit), Seq<RecordedEvent<EncodedBytes>>> ReadEvents { get; } =
        new(nameof(StoreInterpreter.ReadEvents));
    internal static RemoteHook<(string Queue, string Partition, EncodedBytes Data, int Priority, int MaxAttempts, Option<NodaTime.Duration> Delay, Option<Dedupe> Dedupe),
        WriteOutcome<WorkId>> Enqueue { get; } = new(nameof(StoreInterpreter.Enqueue));
    internal static RemoteHook<(string Queue, WorkerId Worker, NodaTime.Duration Lease, int Count, Option<string> Partition), Seq<Lease<EncodedBytes, EncodedBytes>>> Lease { get; } =
        new(nameof(StoreInterpreter.Lease));
    internal static RemoteHook<(string Queue, WorkId Id, DeliveryToken Token, LeaseAction Action), LeaseOutcome> UpdateLease { get; } = new(nameof(StoreInterpreter.UpdateLease));
    internal static RemoteHook<(string Queue, WorkId Id, ReleaseAction Action), bool> Release { get; } = new(nameof(StoreInterpreter.Release));
    internal static RemoteHook<(string Queue, WorkFilter Where), Seq<WorkItem<EncodedBytes, EncodedBytes>>> Inspect { get; } = new(nameof(StoreInterpreter.Inspect));
    internal static RemoteHook<string, Option<BlobMeta>> HeadBlob { get; } = new(nameof(StoreInterpreter.HeadBlob));
    internal static RemoteHook<(string Key, BlobRead Read), Option<BlobMeta>> ReadBlob { get; } = new(nameof(StoreInterpreter.ReadBlob));
    internal static RemoteHook<(BlobTarget Target, Option<ReadOnlyMemory<byte>> Data, Option<string> Stored, BlobHeaders Headers, Option<Precondition> When), WriteOutcome<FileReceipt>>
        WriteBlob { get; } = new(nameof(StoreInterpreter.WriteBlob));
    internal static RemoteHook<(string Key, Option<Precondition> When), bool> DeleteBlob { get; } = new(nameof(StoreInterpreter.DeleteBlob));
    internal static RemoteHook<(Option<string> Prefix, Option<int> Limit), Seq<BlobMeta>> ListBlobs { get; } = new(nameof(StoreInterpreter.ListBlobs));
    internal static RemoteHook<(string Key, PresignMethod Method, NodaTime.Duration Expiry), Uri> PresignBlob { get; } = new(nameof(StoreInterpreter.PresignBlob));
    internal static RemoteHook<(Guid StageId, string Prefix, Seq<(string RelativeName, string DestinationKey)> Entries), StageManifest> PrepareStage { get; } =
        new(nameof(StoreInterpreter.PrepareStage));
    internal static RemoteHook<(Guid StageId, string Prefix, DigestKind Digest), StageManifest> SealStage { get; } = new(nameof(StoreInterpreter.SealStage));
    internal static RemoteHook<(Guid StageId, string Prefix, Option<Precondition> When), StageManifest> CommitStage { get; } = new(nameof(StoreInterpreter.CommitStage));
    internal static RemoteHook<(Guid StageId, string Prefix), Unit> DiscardStage { get; } = new(nameof(StoreInterpreter.DiscardStage));
    internal static RemoteHook<(string Prefix, Option<Precondition> When), Seq<StageManifest>> RecoverStages { get; } = new(nameof(StoreInterpreter.RecoverStages));
    internal static RemoteHook<Unit, Unit> RebuildIndex { get; } = new(nameof(StoreInterpreter.RebuildIndex));
    internal static RemoteHook<(string Region, string Key), Unit> EvictKey { get; } = new(nameof(StoreInterpreter.EvictKey));
    internal static RemoteHook<(string Region, string Tag), Unit> EvictTag { get; } = new(nameof(StoreInterpreter.EvictTag));
    internal static RemoteHook<(string Channel, Option<string> Prefix), Unit> Watch { get; } = new(nameof(StoreInterpreter.Watch));
    internal static RemoteHook<(string Channel, string Message), Option<long>> Publish { get; } = new(nameof(StoreInterpreter.Publish));

    internal static HashMap<string, Func<ReadOnlyMemory<byte>, Op<ReadOnlyMemory<byte>>>> Served { get; } = toHashMap(Seq(
        GetDocument.Served(static (target, arguments, _) => target.GetDocument(arguments.Collection, arguments.Key)),
        PutDocument.Served(static (target, arguments, _) => target.PutDocument(arguments.Collection, arguments.Key, arguments.Content, arguments.Version, arguments.When)),
        DeleteDocument.Served(static (target, arguments, _) => target.DeleteDocument(arguments.Collection, arguments.Key, arguments.When)),
        ListDocuments.Served(static (target, arguments, _) => target.ListDocuments(arguments.Collection, arguments.Prefix, arguments.Limit)),
        GetValue.Served(static (target, arguments, _) => target.GetValue(arguments.Keyspace, arguments.Key)),
        SetValue.Served(static (target, arguments, _) => target.SetValue(arguments.Keyspace, arguments.Key, arguments.Value, arguments.When, arguments.Expiry)),
        RemoveValue.Served(static (target, arguments, _) => target.RemoveValue(arguments.Keyspace, arguments.Key, arguments.When)),
        ScanValues.Served(static (target, arguments, _) => target.ScanValues(arguments.Keyspace, arguments.Prefix, arguments.Limit)),
        Reconcile.Served(static (target, mode, _) => target.Reconcile(mode)),
        Maintain.Served(static (target, arguments, _) => target.Maintain(arguments.Mode, arguments.Retention)),
        Enqueue.Served(static (target, arguments, _) => target.Enqueue(
            arguments.Queue, arguments.Partition, arguments.Data, arguments.Priority, arguments.MaxAttempts, arguments.Delay, arguments.Dedupe)),
        Lease.Served(static (target, arguments, _) => target.Lease(arguments.Queue, arguments.Worker, arguments.Lease, arguments.Count, arguments.Partition)),
        UpdateLease.Served(static (target, arguments, _) => target.UpdateLease(arguments.Queue, arguments.Id, arguments.Token, arguments.Action)),
        Release.Served(static (target, arguments, _) => target.Release(arguments.Queue, arguments.Id, arguments.Action)),
        Inspect.Served(static (target, arguments, _) => target.Inspect(arguments.Queue, arguments.Where)),
        HeadBlob.Served(static (target, key, _) => target.HeadBlob(key)),
        WriteBlob.Served(static (target, arguments, _) => (arguments.Data.Map<BlobSource>(static data => new BlobSource.Bytes(data))
                || arguments.Stored.Map<BlobSource>(static key => new BlobSource.Stored(key)))
            .ToFin(Fault.Of(DataReason.Unsupported, (Hook: WriteBlob.Name, Source: typeof(BlobSource.Writer))))
            .Bind(source => target.WriteBlob(arguments.Target, source, arguments.Headers, arguments.When))),
        DeleteBlob.Served(static (target, arguments, _) => target.DeleteBlob(arguments.Key, arguments.When)),
        ListBlobs.Served(static (target, arguments, _) => target.ListBlobs(arguments.Prefix, arguments.Limit)),
        PresignBlob.Served(static (target, arguments, _) => target.PresignBlob(arguments.Key, arguments.Method, arguments.Expiry)),
        PrepareStage.Served(static (target, arguments, _) => target.PrepareStage(arguments.StageId, arguments.Prefix, arguments.Entries)),
        SealStage.Served(static (target, arguments, _) => target.SealStage(arguments.StageId, arguments.Prefix, arguments.Digest)),
        CommitStage.Served(static (target, arguments, _) => target.CommitStage(arguments.StageId, arguments.Prefix, arguments.When)),
        DiscardStage.Served(static (target, arguments, _) => target.DiscardStage(arguments.StageId, arguments.Prefix)),
        RecoverStages.Served(static (target, arguments, _) => target.RecoverStages(arguments.Prefix, arguments.When)),
        EvictKey.Served(static (target, arguments, _) => target.EvictKey(arguments.Region, arguments.Key)),
        EvictTag.Served(static (target, arguments, _) => target.EvictTag(arguments.Region, arguments.Tag)),
        Publish.Served(static (target, arguments, _) => target.Publish(arguments.Channel, arguments.Message))));

    internal static HashMap<string, Func<Store, ReadOnlyMemory<byte>, PipeReader, PipeWriter, IO<bool>>> Streamed { get; } =
        HashMap<string, Func<Store, ReadOnlyMemory<byte>, PipeReader, PipeWriter, IO<bool>>>(
            (Watch.Name, static (target, arguments, _, output) => target
                .Run(Watch.Planned(arguments, static (interpreter, watched, _) => interpreter.Watch(watched.Channel, watched.Prefix)))
                .Bind(source => Watch.Done(unit).Written(output)
                    .Bind(listening => source.ReduceIO(listening, (_, notice) => new RemoteFrame.Noticed(notice).Written(output)
                        .Map(static heard => heard ? Reduced.Continue(heard) : Reduced.Done(heard))))
                    .Bind(_ => new RemoteFrame.Closed([]).Written(output)))),
            (ReadBlob.Name, static (target, arguments, _, output) => target
                .Run(ReadBlob.Planned(arguments, static (interpreter, read, _) => interpreter.ReadBlob(read.Key, read.Read)))
                .Bind(found => found.Match(
                    Some: held => (from content in useAsync(IO.pure(held.Content))
                                   from chunks in RemoteFrame.Chunks(content)
                                   from replied in ReadBlob.Done(Some(held.Meta)).Written(output)
                                   from streamed in IO.liftAsync(env => MessagePackSerializer
                                       .SerializeMessagesAsync(
                                           output,
                                           chunks.Append(new RemoteFrame.Closed([])),
                                           RemoteFrame.Options,
                                           env.Token)
                                       .ToUnit())
                                   select replied).Bracket(),
                    None: () => ReadBlob.Done(None).Written(output)))),
            (WriteBlob.Name, static (target, arguments, input, output) => target
                .Run(WriteBlob.Planned(arguments, (interpreter, written, _) => interpreter.WriteBlob(
                    written.Target,
                    new BlobSource.Writer(destination => RemoteFrame.Received(input).ReduceIO(unit, (_, frame) => IO.lift(frame.Expect<RemoteFrame.Chunk>())
                        .Bind(chunk => IO.liftVAsync(env => destination.WriteAsync(chunk.Bytes, env.Token).ToUnit()))
                        .Map(static held => Reduced.Continue(held)))),
                    written.Headers,
                    written.When)))
                .Bind(outcome => WriteBlob.Done(outcome).Written(output))));

    internal static RemoteHook<(Option<Filter<T>> Where, Seq<(ColumnRef<T> Column, SortOrder Order)> Order, Option<int> Limit), Seq<EncodedBytes>> SelectRows<T>() where T : class
        => new(nameof(StoreInterpreter.SelectRows));

    internal static RemoteHook<(Filter<T> Where, Seq<FieldUpdate<T>> Updates), long> UpdateRows<T>() where T : class => new(nameof(StoreInterpreter.UpdateRows));

    internal static RemoteHook<Filter<T>, long> DeleteRows<T>() where T : class => new(nameof(StoreInterpreter.DeleteRows));

    internal static RemoteHook<(SearchMode Mode, Option<Filter<T>> Filter, int Limit), Seq<Hit<EncodedBytes>>> QueryIndex<T>() where T : class
        => new(nameof(StoreInterpreter.QueryIndex));
}
