using System.IO.Pipelines;
using System.Reflection;
using System.Threading.Channels;
using MessagePack;
using Rasm.Data.Blobs;
using Rasm.Data.Documents;
using Rasm.Data.Events;
using Rasm.Data.Queues;
using Rasm.Data.Records;
using Rasm.Data.Search;
using Rasm.Traversals;

namespace Rasm.Data.Remote;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record RemoteHook<TArgs, TResult>(string Name) {
    internal Fin<RemoteCall> Call(TArgs arguments, Option<string> type)
        => Try.lift(() => new RemoteCall(Name, type, MessagePackSerializer.Serialize(arguments, RemoteFrame.Options)))
            .Run()
            .MapFail(error => Fault.Of(DataReason.Invalid, (Hook: Name, Arguments: typeof(TArgs)), inner: error));

    internal Fin<TArgs> Arguments(RemoteCall call) => Decoded<TArgs>(call.Arguments);

    internal ReadOnlyMemory<byte> Encoded(TResult value) => MessagePackSerializer.Serialize(value, RemoteFrame.Options);

    internal Fin<TResult> Read(RemoteReply reply)
        => reply switch {
            RemoteReply.Done { Value: var value } => Decoded<TResult>(value),
            RemoteReply.Refused { Refusals: var refusals } => RemoteRefusal.Raised(refusals),
        };

    internal (string Name, Func<StoreInterpreter, ReadOnlyMemory<byte>, Option<Scope>, Fin<IO<IO<ReadOnlyMemory<byte>>>>> Serve) Served(Func<StoreInterpreter, TArgs, Option<Scope>, Fin<IO<IO<TResult>>>> run)
        => (Name, (target, arguments, scope) => Decoded<TArgs>(arguments)
            .Bind(decoded => run(target, decoded, scope))
            .Map(stage => stage.Map(read => read.Map(Encoded))));

    private Fin<TValue> Decoded<TValue>(ReadOnlyMemory<byte> bytes)
        => Try.lift(() => MessagePackSerializer.Deserialize<TValue>(bytes.Span, RemoteFrame.Options))
            .Run()
            .MapFail(error => Fault.Of(DataReason.Unreadable, (Hook: Name, Value: typeof(TValue)), inner: error));
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class RemoteCatalog {
    private readonly HashMap<string, Entry> _entries;

    private RemoteCatalog(HashMap<string, Entry> entries) => _entries = entries;

    public static RemoteCatalog Empty { get; } = new(HashMap<string, Entry>());

    internal Seq<string> Types => toSeq(_entries.Keys);

    public RemoteCatalog WithType<T>(StoreCodec<T> codec) where T : class => new(_entries.AddOrUpdate(Named<T>(), new Entry<T>(codec)));

    internal static string Named<T>() => typeof(T).FullName ?? typeof(T).Name;

    internal Option<StoreCodec<T>> Codec<T>() where T : class => _entries.Find(Named<T>()).Bind(static entry => entry is Entry<T> typed ? Some(typed.Codec) : None);

    public IO<Unit> Handle(Store target, PipeReader input, PipeWriter output)
        => IO.liftVAsync(env => MessagePackSerializer.DeserializeMessagesAsync<RemoteFrame>(input, RemoteFrame.Options, env.Token).FirstOrDefaultAsync(env.Token))
            .Bind(first => Optional(first).Match(Some: frame => Answered(target.Interpreter, frame, input), None: () => IO.pure(AsyncEnumerable.Empty<RemoteFrame>())))
            .Bind(answers => IO.liftAsync(env => MessagePackSerializer.SerializeMessagesAsync(output, answers, RemoteFrame.Options, env.Token).ToUnit()));

    private IO<IAsyncEnumerable<RemoteFrame>> Answered(StoreInterpreter target, RemoteFrame frame, PipeReader input)
        => frame switch {
            RemoteFrame.Hello { Version: RemoteFrame.Version } => IO.lift(() => Seq<RemoteFrame>(Welcomed(target)).ToAsyncEnumerable()),
            RemoteFrame.Run run => Ran(target, run).Map(static answer => Seq(answer).ToAsyncEnumerable()),
            RemoteFrame.Open { Call: var call } => Opened(target, call, input)
                .IfFail(static error => Seq<RemoteFrame>(new RemoteFrame.Ran([new RemoteReply.Refused(RemoteRefusal.Of(error))])).ToAsyncEnumerable()),
            RemoteFrame.Hello or RemoteFrame.Welcome or RemoteFrame.Ran or RemoteFrame.Chunk or RemoteFrame.Noticed or RemoteFrame.Closed
                => IO.pure(Seq<RemoteFrame>(new RemoteFrame.Closed([new RemoteRefusal(DataReason.Unsupported, $"{frame}", None)])).ToAsyncEnumerable()),
        };

    private RemoteFrame Welcomed(StoreInterpreter target) {
        Seq<string> overridden = toSeq(target.GetType().GetMethods(BindingFlags.Instance | BindingFlags.Public | BindingFlags.NonPublic))
            .Filter(static method => method.DeclaringType != typeof(StoreInterpreter) && method.GetBaseDefinition().DeclaringType == typeof(StoreInterpreter))
            .Map(static method => method.Name)
            .Distinct();
        return new RemoteFrame.Welcome(
            overridden.Exists(static name => name is nameof(StoreInterpreter.Connection))
                ? overridden + Seq(nameof(StoreInterpreter.SelectRows), nameof(StoreInterpreter.WriteRows), nameof(StoreInterpreter.UpdateRows), nameof(StoreInterpreter.DeleteRows))
                : overridden,
            Types,
            Seq<Scope>(new Scope.ReadTransaction(), new Scope.WriteTransaction(), new Scope.Batch()).Filter(scope => target.Accepts(scope).IsSucc));
    }

    private IO<RemoteFrame> Ran(StoreInterpreter target, RemoteFrame.Run run)
        => IO.lift(run.Calls.Traverse(call => Planned(target, call, run.Scope)).As())
            .Bind(plans => run.Scope.Match(
                Some: scope => target.RunScope(scope, scoped => run.Calls.Traverse(call => Planned(scoped, call, run.Scope)).As().Map(Sequenced)),
                None: () => Sequenced(plans).Bind(static read => read)))
            .Map(RemoteFrame (values) => new RemoteFrame.Ran(values.Map<RemoteReply>(static value => new RemoteReply.Done(value))))
            .IfFail(error => new RemoteFrame.Ran(run.Calls.Map<RemoteReply>(_ => new RemoteReply.Refused(RemoteRefusal.Of(error)))));

    private Fin<IO<IO<ReadOnlyMemory<byte>>>> Planned(StoreInterpreter target, RemoteCall call, Option<Scope> scope)
        => call.Type
            .Match(Some: type => _entries.Find(type).Bind(entry => entry.Hooks.Find(call.Hook)), None: () => RemoteHooks.Served.Find(call.Hook))
            .ToFin(Fault.Of(DataReason.Unsupported, (call.Hook, call.Type)))
            .Bind(serve => serve(target, call.Arguments, scope));

    private static IO<IO<Seq<ReadOnlyMemory<byte>>>> Sequenced(Seq<IO<IO<ReadOnlyMemory<byte>>>> plans)
        => plans.MapM(static stage => stage).Map(static reads => reads.MapM(static read => read));

    private static IO<IAsyncEnumerable<RemoteFrame>> Opened(StoreInterpreter target, RemoteCall call, PipeReader input)
        => call.Hook switch {
            nameof(StoreInterpreter.Watch) => IO.lift(RemoteHooks.Watch.Arguments(call).Bind(arguments => target.Watch(arguments.Channel, arguments.Prefix)))
                .Bind(static stage => stage)
                .Bind(static read => read)
                .Bind(source => from channel in IO.lift(static () => Channel.CreateUnbounded<RemoteFrame>(new UnboundedChannelOptions { SingleReader = true }))
                                from pumped in source
                                    .ReduceIO(unit, (state, notice) => IO.lift(() => channel.Writer.TryWrite(new RemoteFrame.Noticed(notice)) ? Reduced.Continue(state) : Reduced.Done(state)))
                                    .Map(static _ => Seq<RemoteRefusal>())
                                    .IfFail(RemoteRefusal.Of)
                                    .Map(refusals => channel.Writer.TryWrite(new RemoteFrame.Closed(refusals)) && channel.Writer.TryComplete())
                                    .Fork()
                                from closed in IO.liftVAsync(env => MessagePackSerializer.DeserializeMessagesAsync<RemoteFrame>(input, RemoteFrame.Options, env.Token).CountAsync(env.Token))
                                    .Bind(_ => pumped.Cancel)
                                    .Bind(_ => IO.lift(() => channel.Writer.TryComplete()))
                                    .Fork()
                                select Seq<RemoteFrame>(new RemoteFrame.Ran([new RemoteReply.Done(RemoteHooks.Watch.Encoded(unit))])).ToAsyncEnumerable().Concat(channel.Reader.ReadAllAsync())),
            nameof(StoreInterpreter.ReadBlob) => IO.lift(RemoteHooks.ReadBlob.Arguments(call).Bind(arguments => target.ReadBlob(arguments.Key, arguments.Read)))
                .Bind(static stage => stage)
                .Bind(static read => read)
                .Map(static found => Seq<RemoteFrame>(new RemoteFrame.Ran([new RemoteReply.Done(RemoteHooks.ReadBlob.Encoded(found.Map(static held => held.Meta)))])).ToAsyncEnumerable()
                    .Concat(found.Match(Some: static held => RemoteFrame.Chunks(held.Content), None: AsyncEnumerable.Empty<RemoteFrame>))),
            nameof(StoreInterpreter.WriteBlob) => IO.lift(RemoteHooks.WriteBlob.Arguments(call).Bind(arguments => target.WriteBlob(
                    arguments.Target,
                    new BlobSource.Writer(destination => IO.liftVAsync(env => MessagePackSerializer.DeserializeMessagesAsync<RemoteFrame>(input, RemoteFrame.Options, env.Token)
                        .OfType<RemoteFrame.Chunk>()
                        .AggregateAsync(unit, async (state, chunk, token) => {
                            await destination.WriteAsync(chunk.Bytes, token).ConfigureAwait(false);
                            return state;
                        }, env.Token))),
                    arguments.Headers,
                    arguments.When)))
                .Bind(static stage => stage)
                .Bind(static read => read)
                .Map(static outcome => Seq<RemoteFrame>(new RemoteFrame.Ran([new RemoteReply.Done(RemoteHooks.WriteBlob.Encoded(outcome))])).ToAsyncEnumerable()),
            _ => IO.fail<IAsyncEnumerable<RemoteFrame>>(Fault.Of(DataReason.Unsupported, (call.Hook, call.Type))),
        };

    private abstract record Entry {
        internal abstract HashMap<string, Func<StoreInterpreter, ReadOnlyMemory<byte>, Option<Scope>, Fin<IO<IO<ReadOnlyMemory<byte>>>>>> Hooks { get; }
    }

    private sealed record Entry<T>(StoreCodec<T> Codec) : Entry where T : class {
        internal override HashMap<string, Func<StoreInterpreter, ReadOnlyMemory<byte>, Option<Scope>, Fin<IO<IO<ReadOnlyMemory<byte>>>>>> Hooks { get; } = toHashMap(Seq(
            RemoteHooks.SelectRows<T>().Served((target, arguments, scope) => target
                .SelectRows(arguments.Where, arguments.Order, arguments.Limit, scope)
                .Map(stage => stage.Map(read => read.Bind(rows => IO.lift(rows.Traverse(Codec.Encode).As()))))),
            RemoteHooks.WriteRows.Served((target, arguments, scope) => arguments.Rows.Traverse(Codec.Decode).As().Bind(rows => target.WriteRows(arguments.Mode, rows, scope))),
            RemoteHooks.UpdateRows<T>().Served(static (target, arguments, scope) => target.UpdateRows(arguments.Where, arguments.Updates, scope)),
            RemoteHooks.DeleteRows<T>().Served(static (target, where, scope) => target.DeleteRows(where, scope)),
            RemoteHooks.AppendEvents.Served((target, arguments, _) => arguments.Events
                .Traverse(Codec.Decode)
                .As()
                .Bind(events => target.AppendEvents(arguments.Stream, events, arguments.When, arguments.Tags))),
            RemoteHooks.ReadEvents.Served((target, arguments, _) => target
                .ReadEvents<T>(arguments.Stream, arguments.Tags, arguments.FromSequence, arguments.Limit)
                .Map(stage => stage.Map(read => read.Bind(events => IO.lift(events
                    .Traverse(recorded => Codec.Encode(recorded.Data).Map(data => new RecordedEvent<EncodedBytes>(recorded.Stream, recorded.Version, recorded.Sequence, recorded.At, data, recorded.Tags)))
                    .As()))))),
            RemoteHooks.QueryIndex<T>().Served((target, arguments, _) => target
                .QueryIndex(arguments.Mode, arguments.Filter, arguments.Limit)
                .Map(stage => stage.Map(read => read.Bind(hits => IO.lift(hits
                    .Traverse(hit => Codec.Encode(hit.Value).Map(value => new Hit<EncodedBytes>(value, hit.Score, hit.Highlights)))
                    .As()))))),
            RemoteHooks.RebuildIndex.Served(static (target, _, _) => target.RebuildIndex<T>())));
    }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class RemoteHooks {
    internal static readonly RemoteHook<(string Collection, string Key, Option<int> MaxVersion), Option<Stored<EncodedBytes>>> GetDocument = new(nameof(StoreInterpreter.GetDocument));
    internal static readonly RemoteHook<(string Collection, string Key, EncodedBytes Content, Option<int> Version, Option<Precondition> When), Revision> PutDocument =
        new(nameof(StoreInterpreter.PutDocument));
    internal static readonly RemoteHook<(string Collection, string Key, Option<Precondition> When), bool> DeleteDocument = new(nameof(StoreInterpreter.DeleteDocument));
    internal static readonly RemoteHook<(string Collection, Option<string> Prefix, Option<int> Limit), Seq<Stored<Unit>>> ListDocuments = new(nameof(StoreInterpreter.ListDocuments));
    internal static readonly RemoteHook<(string Scope, string Key), Option<EncodedBytes>> GetValue = new(nameof(StoreInterpreter.GetValue));
    internal static readonly RemoteHook<(string Scope, string Key, EncodedBytes Value, Option<Precondition> When, Option<NodaTime.Duration> Expiry), Unit> SetValue =
        new(nameof(StoreInterpreter.SetValue));
    internal static readonly RemoteHook<(string Scope, string Key, Option<Precondition> When), bool> RemoveValue = new(nameof(StoreInterpreter.RemoveValue));
    internal static readonly RemoteHook<(string Scope, Option<string> Prefix, Option<int> Limit), Seq<string>> ScanValues = new(nameof(StoreInterpreter.ScanValues));
    internal static readonly RemoteHook<(WriteMode Mode, Seq<EncodedBytes> Rows), long> WriteRows = new(nameof(StoreInterpreter.WriteRows));
    internal static readonly RemoteHook<SchemaMode, Seq<SchemaStep>> Reconcile = new(nameof(StoreInterpreter.Reconcile));
    internal static readonly RemoteHook<(StreamKey Stream, Seq<EncodedBytes> Events, Option<Precondition> When, Seq<(string Kind, string Value)> Tags), StreamReceipt> AppendEvents =
        new(nameof(StoreInterpreter.AppendEvents));
    internal static readonly RemoteHook<(Option<StreamKey> Stream, Seq<(string Kind, string Value)> Tags, long FromSequence, Option<int> Limit), Seq<RecordedEvent<EncodedBytes>>> ReadEvents =
        new(nameof(StoreInterpreter.ReadEvents));
    internal static readonly RemoteHook<(string Queue, string Partition, EncodedBytes Data, int Priority, int MaxAttempts, Option<NodaTime.Duration> Delay, Option<string> DedupeKey),
        WriteOutcome<WorkId>> Enqueue = new(nameof(StoreInterpreter.Enqueue));
    internal static readonly RemoteHook<(string Queue, WorkerId Worker, NodaTime.Duration Lease, Option<string> Partition), Option<Lease<EncodedBytes, EncodedBytes>>> Lease =
        new(nameof(StoreInterpreter.Lease));
    internal static readonly RemoteHook<(string Queue, WorkId Id, DeliveryToken Token, LeaseAction Action), LeaseOutcome> UpdateLease = new(nameof(StoreInterpreter.UpdateLease));
    internal static readonly RemoteHook<(string Queue, WorkId Id, ReleaseAction Action), bool> Release = new(nameof(StoreInterpreter.Release));
    internal static readonly RemoteHook<(string Queue, Option<WorkId> Id, Option<WorkStatus> Status, Option<NodaTime.Duration> StaleAfter), Seq<WorkItem<EncodedBytes, EncodedBytes>>> Inspect =
        new(nameof(StoreInterpreter.Inspect));
    internal static readonly RemoteHook<string, Option<BlobMeta>> HeadBlob = new(nameof(StoreInterpreter.HeadBlob));
    internal static readonly RemoteHook<(string Key, BlobRead Read), Option<BlobMeta>> ReadBlob = new(nameof(StoreInterpreter.ReadBlob));
    internal static readonly RemoteHook<(BlobTarget Target, Option<ReadOnlyMemory<byte>> Data, Option<string> Stored, BlobHeaders Headers, Option<Precondition> When), WriteOutcome<FileReceipt>>
        WriteBlob = new(nameof(StoreInterpreter.WriteBlob));
    internal static readonly RemoteHook<(string Key, Option<Precondition> When), bool> DeleteBlob = new(nameof(StoreInterpreter.DeleteBlob));
    internal static readonly RemoteHook<(Option<string> Prefix, Option<int> Limit), Seq<BlobMeta>> ListBlobs = new(nameof(StoreInterpreter.ListBlobs));
    internal static readonly RemoteHook<(string Key, PresignMethod Method, NodaTime.Duration Expiry), Uri> PresignBlob = new(nameof(StoreInterpreter.PresignBlob));
    internal static readonly RemoteHook<(Guid StageId, string Prefix, Seq<(string RelativeName, string DestinationKey)> Entries), StageManifest> PrepareStage =
        new(nameof(StoreInterpreter.PrepareStage));
    internal static readonly RemoteHook<(Guid StageId, string Prefix, DigestKind Digest), StageManifest> SealStage = new(nameof(StoreInterpreter.SealStage));
    internal static readonly RemoteHook<(Guid StageId, string Prefix, Option<Precondition> When), StageManifest> CommitStage = new(nameof(StoreInterpreter.CommitStage));
    internal static readonly RemoteHook<(Guid StageId, string Prefix), Unit> DiscardStage = new(nameof(StoreInterpreter.DiscardStage));
    internal static readonly RemoteHook<(string Prefix, Option<Precondition> When), Seq<StageManifest>> RecoverStages = new(nameof(StoreInterpreter.RecoverStages));
    internal static readonly RemoteHook<Unit, Unit> RebuildIndex = new(nameof(StoreInterpreter.RebuildIndex));
    internal static readonly RemoteHook<(string Region, string Key), Unit> EvictKey = new(nameof(StoreInterpreter.EvictKey));
    internal static readonly RemoteHook<(string Region, string Tag), Unit> EvictTag = new(nameof(StoreInterpreter.EvictTag));
    internal static readonly RemoteHook<(string Channel, Option<string> Prefix), Unit> Watch = new(nameof(StoreInterpreter.Watch));
    internal static readonly RemoteHook<(string Channel, string Message), Option<long>> Publish = new(nameof(StoreInterpreter.Publish));

    internal static readonly HashMap<string, Func<StoreInterpreter, ReadOnlyMemory<byte>, Option<Scope>, Fin<IO<IO<ReadOnlyMemory<byte>>>>>> Served = toHashMap(Seq(
        GetDocument.Served(static (target, arguments, _) => target.GetDocument(arguments.Collection, arguments.Key, arguments.MaxVersion)),
        PutDocument.Served(static (target, arguments, _) => target.PutDocument(arguments.Collection, arguments.Key, arguments.Content, arguments.Version, arguments.When)),
        DeleteDocument.Served(static (target, arguments, _) => target.DeleteDocument(arguments.Collection, arguments.Key, arguments.When)),
        ListDocuments.Served(static (target, arguments, _) => target.ListDocuments(arguments.Collection, arguments.Prefix, arguments.Limit)),
        GetValue.Served(static (target, arguments, _) => target.GetValue(arguments.Scope, arguments.Key)),
        SetValue.Served(static (target, arguments, _) => target.SetValue(arguments.Scope, arguments.Key, arguments.Value, arguments.When, arguments.Expiry)),
        RemoveValue.Served(static (target, arguments, _) => target.RemoveValue(arguments.Scope, arguments.Key, arguments.When)),
        ScanValues.Served(static (target, arguments, _) => target.ScanValues(arguments.Scope, arguments.Prefix, arguments.Limit)),
        Reconcile.Served(static (target, mode, _) => target.Reconcile(mode)),
        Enqueue.Served(static (target, arguments, _) => target.Enqueue(
            arguments.Queue, arguments.Partition, arguments.Data, arguments.Priority, arguments.MaxAttempts, arguments.Delay, arguments.DedupeKey)),
        Lease.Served(static (target, arguments, _) => target.Lease(arguments.Queue, arguments.Worker, arguments.Lease, arguments.Partition)),
        UpdateLease.Served(static (target, arguments, _) => target.UpdateLease(arguments.Queue, arguments.Id, arguments.Token, arguments.Action)),
        Release.Served(static (target, arguments, _) => target.Release(arguments.Queue, arguments.Id, arguments.Action)),
        Inspect.Served(static (target, arguments, _) => target.Inspect(arguments.Queue, arguments.Id, arguments.Status, arguments.StaleAfter)),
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

    internal static RemoteHook<(Option<Filter<T>> Where, Seq<(ColumnRef<T> Column, SortOrder Order)> Order, Option<int> Limit), Seq<EncodedBytes>> SelectRows<T>() where T : class
        => new(nameof(StoreInterpreter.SelectRows));

    internal static RemoteHook<(Filter<T> Where, Seq<FieldUpdate<T>> Updates), long> UpdateRows<T>() where T : class => new(nameof(StoreInterpreter.UpdateRows));

    internal static RemoteHook<Filter<T>, long> DeleteRows<T>() where T : class => new(nameof(StoreInterpreter.DeleteRows));

    internal static RemoteHook<(SearchMode Mode, Option<Filter<T>> Filter, int Limit), Seq<Hit<EncodedBytes>>> QueryIndex<T>() where T : class => new(nameof(StoreInterpreter.QueryIndex));
}
