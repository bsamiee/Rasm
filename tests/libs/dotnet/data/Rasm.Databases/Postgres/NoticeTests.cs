using NodaTime;
using Npgsql;
using Rasm.Databases.Postgres;
using Rasm.Storage.Documents;
using Rasm.Storage.Records;
using Rasm.Storage.Serialization;
using Rasm.Storage.Watching;
using Rasm.Testing;
using Xunit;

namespace Rasm.Databases.Tests.Postgres;

// --- [TESTS] ---------------------------------------------------------------------------

[Collection<PostgresFixture>]
public sealed class NoticeTests(PostgresCluster cluster) {
    [Fact(Timeout = 60_000)]
    public async Task AFilteredListenerReceivesChannelWideInvalidationForAnOversizedKeyAndPreservesMessageBoundaries() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (string _, PostgresAddress address) = await cluster.Primary.DatabaseAsync(token);
        await using Store reader = await address.Open(PostgresServer.Now).RunAsync(token);
        await using Store writer = await address.Open(PostgresServer.Now).RunAsync(token);
        _ = await writer.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        Source<ChangeNotice> watch = await reader.Run(ChangeNotice.Watch("edits", "a/")).RunAsync(token);
        EncodedBytes json = new(CodecKind.Json, "{}"u8.ToArray());
        const string Message = "saved\nnext page";
        IO<Option<long>> edits =
            from other in writer.Run(ChangeNotice.Publish("other", "unrelated"))
            from ignored in writer.Run(Document.Put("edits", "b/page", json))
            from changed in writer.Run(Operation.Transaction(transaction =>
                transaction.Run(Document.Put("edits", "a/page", json)).Bind(_ => transaction.Run(Document.Delete("edits", "a/page")))))
            from overflow in writer.Run(Document.Put("edits", "b/" + new string('ک', 4100), json))
            from completed in writer.Run(ChangeNotice.Publish("edits", Message))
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
        Assert.Equal(Some(Message), notices.Last.Bind(static notice => notice.Data));
    }

    [Fact]
    public async Task AFollowOverABorrowedDataSourceIsRefusedUntilItsReplicationSettingsAreStated() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (string direct, PostgresAddress address) = await cluster.Primary.DatabaseAsync(token);
        await using NpgsqlDataSource borrowed = NpgsqlDataSource.Create(direct);
        PostgresConnections connections = new(borrowed);
        Operation<Source<ChangeNotice>> follow = ChangeNotice.Follow("audit", ["edits"]);
        await using Store store = await (address with { Connections = connections }).Open(PostgresServer.Now).RunAsync(token);
        _ = Expect.FailedReason(store.Check(follow), StorageReason.Invalid);
        PostgresConnections invalid = connections with { Replication = "missing delimiter" };
        await using Store malformed = await (address with { Connections = invalid }).Open(PostgresServer.Now).RunAsync(token);
        _ = Expect.FailedReason(malformed.Check(follow), StorageReason.Invalid);
        await using Store stated = await (address with { Connections = connections with { Replication = direct } }).Open(PostgresServer.Now).RunAsync(token);
        Assert.True(stated.Check(follow).IsSucc);
    }

    [Fact(Timeout = 60_000)]
    public async Task AReconnectedListenerInvalidatesItsOldViewBeforeForwardingNewChanges() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (string direct, PostgresAddress address) = await cluster.Primary.DatabaseAsync(token);
        await using Store reader = await address.Open(PostgresServer.Now).RunAsync(token);
        await using Store writer = await address.Open(PostgresServer.Now).RunAsync(token);
        _ = await writer.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        await using NpgsqlDataSource db = NpgsqlDataSource.Create(direct);
        await using NpgsqlCommand disconnect = db.CreateCommand("""
            SELECT pg_terminate_backend(pid, 5000) FROM pg_stat_activity
            WHERE datname = current_database() AND query ILIKE 'LISTEN %'
            """);
        Source<ChangeNotice> watch = await reader.Run(ChangeNotice.Watch("pages")).RunAsync(token);
        EncodedBytes json = new(CodecKind.Json, "{}"u8.ToArray());
        Seq<ChangeNotice> changes = await watch.ReduceIO(Seq<ChangeNotice>(), (seen, notice) => (seen.Count, notice.Kind) switch {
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
        (string direct, PostgresAddress address) = await cluster.Primary.DatabaseAsync(token);
        await using NpgsqlDataSource db = NpgsqlDataSource.Create(direct);
        await using NpgsqlCommand clock = db.CreateCommand("SELECT clock_timestamp()");
        await using Store writer = await address.Open(PostgresServer.Now).RunAsync(token);
        _ = await writer.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        EncodedBytes json = new(CodecKind.Json, "{}"u8.ToArray());
        Operation<Source<ChangeNotice>> follow = ChangeNotice.Follow($"reader_{Guid.NewGuid():N}", ["edits"]);
        Error interruption = Error.New("consumer failed before acknowledgement");
        Instant before = Instant.FromDateTimeUtc(Assert.IsType<DateTime>(await clock.ExecuteScalarAsync(token)));
        await using (Store reader = await address.Open(PostgresServer.Now).RunAsync(token)) {
            Source<ChangeNotice> feed = await reader.Run(follow).RunAsync(token);
            IO<Unit> publish = IO.liftAsync(async env => {
                _ = await Expect.FailReasonAsync(writer.Run(Operation.Transaction(transaction =>
                    transaction.Run(Document.Put("edits", "discarded", json))
                        .Bind(_ => transaction.Run(Document.Delete("edits", "missing", new Precondition.Exists()))))), StorageReason.NotFound);
                _ = await writer.Run(ChangeNotice.Publish("unrelated", "outside")).RunAsync(env.Token);
                _ = await writer.Run(Operation.Transaction(transaction =>
                    transaction.Run(Document.Put("edits", "first", json))
                        .Bind(_ => transaction.Run(Document.Put("edits", "second", json))))).RunAsync(env.Token);
                return unit;
            });

            Error failure = await feed.ReduceIO(Seq<string>(), (seen, notice) => notice.Kind switch {
                ChangeKind.Invalidated => publish.Map(_ => Reduced.Continue(seen)),
                ChangeKind.Upserted when notice.Key is "second" => IO.lift(() => Assert.Equal(Seq("first"), seen))
                    .Bind(_ => IO.fail<Reduced<Seq<string>>>(interruption)),
                _ => Reduced.ContinueIO(seen.Add(notice.Key)),
            }).RequireFailureAsync();
            Assert.True(failure.Is(interruption));
        }

        Instant after = Instant.FromDateTimeUtc(Assert.IsType<DateTime>(await clock.ExecuteScalarAsync(token)));
        const string Tail = "later\nnext";
        _ = await writer.Run(ChangeNotice.Publish("edits", Tail)).RunAsync(token);
        await using Store resumed = await address.Open(IO.pure(Instant.FromUnixTimeSeconds(0))).RunAsync(token);
        Source<ChangeNotice> replay = await resumed.Run(follow).RunAsync(token);
        Seq<ChangeNotice> received = await replay.ReduceIO(Seq<ChangeNotice>(), static (seen, notice) => notice.Kind is ChangeKind.Channel
            ? Reduced.DoneIO(seen.Add(notice))
            : Reduced.ContinueIO(seen.Add(notice))).RunAsync(token);
        Assert.Equal(Seq("first", "second", ""), received.Map(static notice => notice.Key));
        Assert.Equal(Some(Tail), received[2].Data);
        Assert.InRange(received[0].At, before, after);
        Assert.Equal(received[0].At, received[1].At);
    }
}
