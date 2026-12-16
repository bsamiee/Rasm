using NodaTime;
using Npgsql;
using Rasm.Data.Records;
using Rasm.Testing;
using Xunit;

namespace Rasm.Data.Server.Tests;

[Collection<PostgresCollection>]
public sealed class NoticeTests(PostgresCluster cluster) {
    [Fact(Timeout = 60_000)]
    public async Task AFilteredListenerReceivesChannelWideInvalidationForAnOversizedKeyAndPreservesMessageBoundaries() {
        CancellationToken token = TestContext.Current.CancellationToken;
        var (_, address) = await cluster.DatabaseAsync(token);
        await using Store reader = await address.Open(PostgresCluster.Now).RunAsync(token);
        await using Store writer = await address.Open(PostgresCluster.Now).RunAsync(token);
        _ = await writer.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        Source<ChangeNotice> watch = await reader.Run(ChangeNotice.Watch("edits", "a/")).RunAsync(token);
        EncodedBytes json = new(CodecKind.Json, "{}"u8.ToArray());
        const string message = "saved\nnext page";
        IO<Option<long>> edits =
            from other in writer.Run(ChangeNotice.Publish("other", "unrelated"))
            from ignored in writer.Run(Document.Put("edits", "b/page", json))
            from changed in writer.Run(Operation.Transaction(transaction =>
                from put in transaction.Run(Document.Put("edits", "a/page", json))
                from delete in transaction.Run(Document.Delete("edits", "a/page"))
                select delete))
            from overflow in writer.Run(Document.Put("edits", "b/" + new string('ک', 4100), json))
            from completed in writer.Run(ChangeNotice.Publish("edits", message))
            select completed;

        Seq<ChangeNotice> notices = await watch.ReduceIO(Seq<ChangeNotice>(), (heard, notice) => notice.Kind switch {
            ChangeKind.Invalidated when heard.IsEmpty => writer.Run(ChangeNotice.Publish("edits", "ready")).Map(_ => Reduced.Continue(heard)),
            ChangeKind.Channel when notice.Data == Some("ready") => heard.IsEmpty
                ? edits.Map(_ => Reduced.Continue(heard.Add(notice)))
                : Reduced.ContinueIO(heard),
            ChangeKind.Channel => Reduced.DoneIO(heard.Add(notice)),
            _ => Reduced.ContinueIO(heard.Add(notice)),
        }).RunAsync(token);

        Assert.Equal([(ChangeKind.Upserted, "a/page"), (ChangeKind.Deleted, "a/page"), (ChangeKind.Invalidated, ""), (ChangeKind.Channel, "")],
            notices.Skip(1).Select(static notice => (notice.Kind, notice.Key)));
        Assert.Equal(Some(message), notices.Last.Bind(static notice => notice.Data));
    }

    [Fact(Timeout = 60_000)]
    public async Task AReconnectedListenerInvalidatesItsOldViewBeforeForwardingNewChanges() {
        CancellationToken token = TestContext.Current.CancellationToken;
        var (direct, address) = await cluster.DatabaseAsync(token);
        await using Store reader = await address.Open(PostgresCluster.Now).RunAsync(token);
        await using Store writer = await address.Open(PostgresCluster.Now).RunAsync(token);
        _ = await writer.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        await using NpgsqlDataSource db = NpgsqlDataSource.Create(direct);
        await using NpgsqlCommand disconnect = db.CreateCommand("""
            SELECT pg_terminate_backend(pid, 5000) FROM pg_stat_activity
            WHERE datname = current_database() AND query ILIKE 'LISTEN %'
            """);
        Source<ChangeNotice> watch = await reader.Run(ChangeNotice.Watch("pages")).RunAsync(token);
        EncodedBytes json = new(CodecKind.Json, "{}"u8.ToArray());
        var changes = await watch.ReduceIO(Seq<ChangeNotice>(), (seen, notice) => (seen.Count, notice.Kind) switch {
            (0, ChangeKind.Invalidated) => writer.Run(ChangeNotice.Publish("pages", "online")).Map(_ => Reduced.Continue(seen)),
            (0, ChangeKind.Channel) when notice.Data == Some("online") => IO.liftAsync(async env => {
                Assert.True(Assert.IsType<bool>(await disconnect.ExecuteScalarAsync(env.Token)));
                return Reduced.Continue(seen.Add(notice));
            }),
            (1, ChangeKind.Channel) when notice.Data == Some("online") => Reduced.ContinueIO(seen),
            (1, ChangeKind.Invalidated) => writer.Run(Document.Put("pages", "next", json)).Map(_ => Reduced.Continue(seen.Add(notice))),
            _ => Reduced.DoneIO(seen.Add(notice)),
        }).RunAsync(token);
        Assert.Equal(Seq(ChangeKind.Channel, ChangeKind.Invalidated, ChangeKind.Upserted), changes.Map(static notice => notice.Kind));
        Assert.Equal("next", changes[2].Key);
    }

    [Fact(Timeout = 60_000)]
    public async Task AFailedConsumerGetsTheUnacknowledgedTransactionAgainButNeverTheRollback() {
        CancellationToken token = TestContext.Current.CancellationToken;
        var (direct, address) = await cluster.DatabaseAsync(token);
        await using NpgsqlDataSource db = NpgsqlDataSource.Create(direct);
        await using NpgsqlCommand clock = db.CreateCommand("SELECT clock_timestamp()");
        await using Store writer = await address.Open(PostgresCluster.Now).RunAsync(token);
        _ = await writer.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        EncodedBytes json = new(CodecKind.Json, "{}"u8.ToArray());
        Operation<Source<ChangeNotice>> follow = ChangeNotice.Follow($"reader_{Guid.NewGuid():N}", ["edits"]);
        Error interruption = Error.New("consumer failed before acknowledgement");
        Instant before = Instant.FromDateTimeUtc(Assert.IsType<DateTime>(await clock.ExecuteScalarAsync(token)));
        await using (Store reader = await address.Open(PostgresCluster.Now).RunAsync(token)) {
            Source<ChangeNotice> feed = await reader.Run(follow).RunAsync(token);
            IO<Unit> publish = IO.liftAsync(async env => {
                _ = await Expect.FailReasonAsync(writer.Run(Operation.Transaction(transaction =>
                    from staged in transaction.Run(Document.Put("edits", "discarded", json))
                    from missing in transaction.Run(Document.Delete("edits", "missing", Some<Precondition>(new Precondition.Exists())))
                    select missing)), DataReason.NotFound);
                _ = await writer.Run(ChangeNotice.Publish("unrelated", "outside")).RunAsync(env.Token);
                _ = await writer.Run(Operation.Transaction(transaction =>
                    from first in transaction.Run(Document.Put("edits", "first", json))
                    from second in transaction.Run(Document.Put("edits", "second", json))
                    select second)).RunAsync(env.Token);
                return unit;
            });

            Error failure = await feed.ReduceIO(Seq<string>(), (seen, notice) => notice.Kind switch {
                ChangeKind.Invalidated => publish.Map(_ => Reduced.Continue(seen)),
                ChangeKind.Upserted when notice.Key == "second" => IO.lift(() => Assert.Equal(Seq("first"), seen))
                    .Bind(_ => IO.fail<Reduced<Seq<string>>>(interruption)),
                _ => Reduced.ContinueIO(seen.Add(notice.Key)),
            }).RequireFailureAsync();
            Assert.True(failure.Is(interruption));
        }

        Instant after = Instant.FromDateTimeUtc(Assert.IsType<DateTime>(await clock.ExecuteScalarAsync(token)));
        const string tail = "later\nnext";
        _ = await writer.Run(ChangeNotice.Publish("edits", tail)).RunAsync(token);
        await using Store resumed = await address.Open(IO.pure(Instant.FromUnixTimeSeconds(0))).RunAsync(token);
        Source<ChangeNotice> replay = await resumed.Run(follow).RunAsync(token);
        var received = await replay.ReduceIO(Seq<ChangeNotice>(), static (seen, notice) => notice.Kind is ChangeKind.Channel
            ? Reduced.DoneIO(seen.Add(notice))
            : Reduced.ContinueIO(seen.Add(notice))).RunAsync(token);
        Assert.Equal(Seq("first", "second", ""), received.Map(static notice => notice.Key));
        Assert.Equal(Some(tail), received[2].Data);
        Assert.InRange(received[0].At, before, after);
        Assert.Equal(received[0].At, received[1].At);
    }
}
