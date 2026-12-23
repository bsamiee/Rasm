using System.Data;
using System.Text.Json;
using JasperFx.Events;
using JasperFx.Events.Daemon;
using JasperFx.Events.Projections;
using JasperFx.Events.Tags;
using LinqToDB.Mapping;
using Marten.Events.Aggregation;
using Npgsql;
using Rasm.Databases.Postgres;
using Rasm.Storage.Documents;
using Rasm.Storage.Records;
using Rasm.Testing;
using Xunit;

namespace Rasm.Databases.Tests.Postgres;

// --- [FIXTURES] ------------------------------------------------------------------------

public readonly record struct BookTag(Guid Id);
public sealed record Posted(Guid Account, long Amount);
public sealed record MemoAdded(Guid Account, string Text);
public sealed record Statement(Guid Id, long Total);

public sealed class StatementProjection : SingleStreamProjection<Statement, Guid> {
    public static Statement Create(Posted entry) => new(entry.Account, entry.Amount);

    public static Statement Apply(Posted entry, Statement statement) => statement with { Total = statement.Total + entry.Amount };
}

// --- [TESTS] ---------------------------------------------------------------------------

[Collection<PostgresFixture>]
public sealed class TransactionTests(PostgresCluster cluster) {
    private sealed record Account(string Name, long Amount);

    private static readonly StoreSchema s_accounts = StoreSchema.Empty.Entity<Account>(static map => map
        .HasAttribute(new TableAttribute("accounts") { IsColumnAttributeRequired = false }).HasPrimaryKey(static row => row.Name));

    [Fact(Timeout = 60_000)]
    public async Task ASerializableRetryRecomputesTheBalanceFromTheWinningCommit() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (string direct, PostgresAddress address) = await cluster.Primary.DatabaseAsync(token, s_accounts);
        await using Store writer = await address.Open(PostgresServer.Now).RunAsync(token);
        await using Store reader = await address.Open(PostgresServer.Now, new ExecutionPolicy(Retry: Some<Schedule>(Schedule.recurs(1)))).RunAsync(token);
        _ = await writer.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        _ = await writer.Run(Tables.Write(WriteMode.Insert, Seq(new Account("cash", 5)))).RunAsync(token);
        Atom<int> attempts = Atom(0);
        Operation<long> interest = Operation.Transaction(inner =>
            from attempt in attempts.SwapIO(static value => value + 1)
            from rows in inner.Run(Tables.Select<Account>())
            from deposit in when(attempt is 1, writer.Run(Tables.Write(WriteMode.Update, Seq(new Account("cash", 9)))).Map(static _ => unit)).As()
            let balance = rows.Single()
            from updated in inner.Run(Tables.Write(WriteMode.Update, Seq(balance with { Amount = balance.Amount * 2 })))
            select updated, IsolationLevel.Serializable, replayOnRollback: true);
        _ = await reader.Run(interest).RunAsync(token);
        await using NpgsqlDataSource db = NpgsqlDataSource.Create(direct);
        await using NpgsqlCommand amount = db.CreateCommand("""SELECT "Amount" FROM accounts WHERE "Name" = 'cash'""");
        Assert.Equal(18L, await amount.ExecuteScalarAsync(token));
        Assert.Equal(2, attempts.Value);
    }

    [Theory]
    [InlineData(ConflictAction.Select)]
    [InlineData(ConflictAction.Update)]
    public async Task ConcurrentUpsertsReturnOneInsertAndTheActualPredecessorOfTheOtherWriter(ConflictAction action) {
        CancellationToken token = TestContext.Current.CancellationToken;
        (string direct, PostgresAddress address) = await cluster.Primary.DatabaseAsync(token, s_accounts);
        await using Store store = await address.Open(PostgresServer.Now).RunAsync(token);
        _ = await store.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        await using NpgsqlDataSource db = NpgsqlDataSource.Create(direct);
        await using NpgsqlCommand observe = db.CreateCommand("""
            CREATE TABLE history (position bigint GENERATED ALWAYS AS IDENTITY, amount bigint);
            CREATE FUNCTION recorded() RETURNS trigger LANGUAGE plpgsql AS $$
            BEGIN INSERT INTO history(amount) VALUES (NEW."Amount"); RETURN NEW; END; $$;
            CREATE TRIGGER capture AFTER INSERT OR UPDATE ON accounts FOR EACH ROW EXECUTE FUNCTION recorded();
            """);
        _ = await observe.ExecuteNonQueryAsync(token);
        async Task<(long Bid, Option<Account> Old, Account New)> WriteAsync(long bid) {
            (Option<Account> old, Account current) = Assert.Single(await store.Run(PostgresAddress.UpsertReturning(
                Seq(new Account("cash", bid)), [ColumnRef.Of(static (Account account) => account.Name)], action)).RunAsync(token));
            return (bid, old, current);
        }

        (long Bid, Option<Account> Old, Account New)[] attempts = await Fixtures.TogetherAsync(() => WriteAsync(13), () => WriteAsync(21));
        await using NpgsqlCommand history = db.CreateCommand("SELECT array_agg(amount ORDER BY position) FROM history");
        long[] amounts = Assert.IsType<long[]>(await history.ExecuteScalarAsync(token));
        Account first = new("cash", amounts[0]);
        (long _, Option<Account> insertedOld, Account inserted) = Assert.Single(attempts, attempt => attempt.Bid == first.Amount);
        (long otherBid, Option<Account> otherOld, Account other) = Assert.Single(attempts, attempt => attempt.Bid != first.Amount);
        Assert.Equal((Option<Account>.None, first), (insertedOld, inserted));
        Assert.Equal(Some(first), otherOld);
        long[] expected = action switch {
            ConflictAction.Select => [first.Amount],
            ConflictAction.Update => [first.Amount, otherBid],
        };
        Assert.Equal(expected, amounts);
        Assert.Equal(new Account("cash", expected[^1]), other);
    }

    [Fact]
    public async Task FilteredCopyCountsJsonRecordsAcrossBufferBoundariesEvenWithEmbeddedLineBreaks() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (string direct, PostgresAddress address) = await cluster.Primary.DatabaseAsync(token, s_accounts);
        await using Store store = await address.Open(PostgresServer.Now).RunAsync(token);
        _ = await store.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        await using NpgsqlDataSource db = NpgsqlDataSource.Create(direct);
        await using NpgsqlCommand seed = db.CreateCommand("""
            INSERT INTO accounts ("Name","Amount") VALUES (repeat('آ', 90000) || chr(10) || '"', 3), ('other', -1), ('cash', 7)
            """);
        _ = await seed.ExecuteNonQueryAsync(token);
        await using MemoryStream copy = new();
        long count = await store.Run(PostgresCopy.CopyJson<Account>(copy, Filter.Compare((Account row) => row.Amount, 0L, CompareOp.Gt))).RunAsync(token);
        copy.Position = 0;
        Account?[] rows = await JsonSerializer.DeserializeAsyncEnumerable<Account>(copy, topLevelValues: true, cancellationToken: token).ToArrayAsync(token);
        Assert.Equal(rows.LongLength, count);
        Assert.Equivalent(new Account[] { new(new string('آ', 90000) + "\n\"", 3), new("cash", 7) }, rows, strict: true);
    }

    [Fact(Timeout = 60_000)]
    public async Task ACommittedEventCannotAdvanceTheLogPastAnEarlierUncommittedSequence() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (string direct, PostgresAddress address) = await cluster.Primary.DatabaseAsync(token);
        PostgresAddress projected = address with {
            StreamIdentity = StreamIdentity.AsGuid,
            EventTypes = [typeof(Posted)],
            Projections = [(new StatementProjection(), ProjectionLifecycle.Async)],
        };
        await using (Store setup = await projected.Open(PostgresServer.Now).RunAsync(token))
            _ = await setup.Run(StoreSchema.Reconcile(SchemaMode.ApplyAllowRebuild)).RunAsync(token);

        await using Store store = await (projected with { Daemon = DaemonMode.Solo }).Open(PostgresServer.Now).RunAsync(token);
        Guid first = Guid.NewGuid();
        Guid other = Guid.NewGuid();
        Guid second = Guid.NewGuid();
        (StreamReceipt held, StreamReceipt intervening, Seq<RecordedEvent<Posted>> during) = await store.Run(Operation.Transaction(inner =>
            from earlier in inner.Run(Events.Append(new StreamKey(first), Seq(new Posted(first, 7)), tags: [("book", "west")]))
            from unrelated in store.Run(Events.Append(new StreamKey(other), Seq(new Posted(other, 100)), tags: [("book", "east")]))
            from visible in store.Run(Events.Read<Posted>())
            select (earlier, unrelated, visible))).RunAsync(token);
        Assert.True(held.LastSequence < intervening.LastSequence);
        Assert.Empty(during);
        StreamReceipt last = await store.Run(Events.Append(new StreamKey(second), Seq(new Posted(second, 3)), tags: [("book", "west")])).RunAsync(token);
        Assert.True(intervening.LastSequence < last.LastSequence);
        _ = await store.Run(PostgresAddress.WaitForProjections(last.LastSequence, NodaTime.Duration.FromSeconds(20))).RunAsync(token);
        Seq<RecordedEvent<Posted>> committed = await store.Run(Events.Read<Posted>(tags: [("book", "west")])).RunAsync(token);
        Assert.Equal([first, second], committed.Select(static e => e.Data.Account));
        Assert.All(committed, static entry => Assert.Equal(("book", "west"), Assert.Single(entry.Tags)));
        await using NpgsqlDataSource db = NpgsqlDataSource.Create(direct);
        await using NpgsqlCommand projectedRows = db.CreateCommand("SELECT count(*) FROM store.mt_doc_statement");
        Assert.Equal(3L, await projectedRows.ExecuteScalarAsync(token));
    }

    [Fact]
    public async Task AStringStreamPageFiltersByEventTypeTagsAndCursorBeforeTakingItsLimit() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (string _, PostgresAddress address) = await cluster.Primary.DatabaseAsync(token);
        await using Store store = await (address with { StreamIdentity = StreamIdentity.AsString, EventTypes = [typeof(Posted), typeof(MemoAdded)] })
            .Open(PostgresServer.Now).RunAsync(token);
        _ = await store.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        StreamKey stream = new("cash");
        Guid id = Guid.NewGuid();
        Seq<(string Kind, string Value)> tags = [("book", "west\u001fbranch"), ("year", "2026")];
        StreamReceipt start = await store.Run(Events.Append(stream, Seq(new Posted(id, 1)), tags: tags)).RunAsync(token);
        _ = await store.Run(Events.Append(stream, Seq(new Posted(id, 2)), tags: [tags[0]])).RunAsync(token);
        _ = await store.Run(Events.Append(new StreamKey("savings"), Seq(new Posted(id, 3)), tags: tags)).RunAsync(token);
        _ = await store.Run(Events.Append(stream, Seq(new MemoAdded(id, "reconciled")), tags: tags)).RunAsync(token);
        _ = await store.Run(Events.Append(stream, Seq(new Posted(id, 4), new Posted(id, 5)), tags: tags)).RunAsync(token);
        RecordedEvent<Posted> hit = Assert.Single(await store.Run(Events.Read<Posted>(stream, tags, start.LastSequence, 1)).RunAsync(token));
        Assert.Equal((stream, 4L, 4L), (hit.Stream, hit.Version, hit.Data.Amount));
        Assert.Equivalent(tags.ToArray(), hit.Tags.ToArray(), strict: true);
    }

    public static TheoryData<Operation<StreamReceipt>> InvalidAppends {
        get {
            Guid id = Guid.NewGuid();
            Seq<Posted> post = [new(id, 7)];
            return [
                Events.Append(new StreamKey("cash"), post),
                Events.Append(new StreamKey(id), post, tags: [("bad\u001fkind", "west")]),
                Events.Append<Posted>(new StreamKey(id), []),
            ];
        }
    }

    [Theory]
    [MemberData(nameof(InvalidAppends), DisableDiscoveryEnumeration = true)]
    public async Task AnInvalidEventBatchIsRefusedBeforeOpeningAWriteSession(Operation<StreamReceipt> append) {
        CancellationToken token = TestContext.Current.CancellationToken;
        (string _, PostgresAddress address) = await cluster.Primary.DatabaseAsync(token);
        await using Store store = await (address with { StreamIdentity = StreamIdentity.AsGuid, EventTypes = [typeof(Posted)] })
            .Open(PostgresServer.Now).RunAsync(token);
        _ = Expect.FailedReason(store.Check(append), StorageReason.Invalid);
    }

    [Fact]
    public async Task AStreamCanBeReadWithoutADaemonButItsGlobalPositionCannotBePromised() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (string _, PostgresAddress address) = await cluster.Primary.DatabaseAsync(token);
        await using Store store = await (address with { StreamIdentity = StreamIdentity.AsGuid, EventTypes = [typeof(Posted)] })
            .Open(PostgresServer.Now).RunAsync(token);
        _ = await store.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        Guid id = Guid.NewGuid();
        StreamKey stream = new(id);
        _ = await Expect.FailReasonAsync(store.Run(Events.Append(stream, Seq(new Posted(id, 5)), new Precondition.Exists())), StorageReason.NotFound);
        _ = await store.Run(Events.Append(stream, Seq(new Posted(id, 2)), new Precondition.Absent())).RunAsync(token);
        _ = Expect.FailedReason(store.Check(Events.Read<Posted>()), StorageReason.Unsupported);
        Assert.Equal(1L, Assert.Single(await store.Run(Events.Read<Posted>(stream)).RunAsync(token)).Version);
    }

    [Fact]
    public async Task ADecisionUsesTheLatestBalanceWithoutRewritingHistoricalAggregates() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (string direct, PostgresAddress address) = await cluster.Primary.DatabaseAsync(token);
        await using Store store = await (address with {
            StreamIdentity = StreamIdentity.AsGuid,
            EventTypes = [typeof(Posted)],
            Projections = [(new StatementProjection(), ProjectionLifecycle.Inline)],
        }).Open(PostgresServer.Now).RunAsync(token);
        _ = await store.Run(StoreSchema.Reconcile(SchemaMode.ApplyAllowRebuild)).RunAsync(token);
        Guid id = Guid.NewGuid();
        StreamKey stream = new(id);
        _ = await store.Run(Events.Append(stream, Seq(new Posted(id, 7), new Posted(id, -2)))).RunAsync(token);
        Operation<Option<StreamReceipt>> close = PostgresAddress.Decide<Statement, Posted>(stream, state => state.Map(statement => new Posted(id, -statement.Total))
            .Filter(static posting => posting.Amount != 0).ToSeq());
        StreamReceipt receipt = Assert.Single((await store.Run(close).RunAsync(token)).ToSeq());
        Assert.Equal(3L, receipt.Version);
        Assert.True((await store.Run(close).RunAsync(token)).IsNone);
        Assert.Equal(Some(new Statement(id, 7)), await store.Run(PostgresAddress.Aggregate<Statement>(stream, 1L)).RunAsync(token));
        Assert.Equal(Some(new Statement(id, 0)), await store.Run(PostgresAddress.Aggregate<Statement>(stream)).RunAsync(token));
        await using NpgsqlDataSource db = NpgsqlDataSource.Create(direct);
        await using NpgsqlCommand versions = db.CreateCommand("SELECT array_agg(version ORDER BY version) FROM store.mt_events");
        long[] actual = Assert.IsType<long[]>(await versions.ExecuteScalarAsync(token));
        Assert.Equal([1L, 2L, 3L], actual);
    }

    [Fact]
    public async Task ARefusedTagDecisionPreservesTheDomainFailureAndAppendsNothing() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (string direct, PostgresAddress address) = await cluster.Primary.DatabaseAsync(token);
        await using Store store = await (address with {
            StreamIdentity = StreamIdentity.AsGuid,
            EventTypes = [typeof(Posted)],
            EventTagTypes = [static options => options.RegisterTagType<BookTag, Guid>(static tag => tag.Id, "book")],
            Projections = [(new StatementProjection(), ProjectionLifecycle.Live)],
        }).Open(PostgresServer.Now).RunAsync(token);
        _ = await store.Run(StoreSchema.Reconcile(SchemaMode.ApplyAllowRebuild)).RunAsync(token);
        Guid id = Guid.NewGuid();
        _ = await store.Run(Events.Append(new StreamKey(id), Seq(new Posted(id, 7)))).RunAsync(token);
        Error denied = Error.New("No entries for this book");
        EventTagQuery book = EventTagQuery.For(new BookTag(id)).AndEventsOfType<Posted>();
        Operation<Option<StreamReceipt>> decision = PostgresAddress.Decide<Statement, Posted>(book, state => state.IsNone ? denied : Seq(new Posted(id, 3)));
        Assert.True((await store.Run(decision).RequireFailureAsync()).Is(denied));
        await using NpgsqlDataSource db = NpgsqlDataSource.Create(direct);
        await using NpgsqlCommand count = db.CreateCommand("SELECT count(*) FROM store.mt_events");
        Assert.Equal(1L, await count.ExecuteScalarAsync(token));
    }

    [Fact]
    public async Task AProjectionRebuildRestoresDeletedStateWithoutDuplicatingHistory() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (string direct, PostgresAddress address) = await cluster.Primary.DatabaseAsync(token);
        await using Store store = await (address with {
            StreamIdentity = StreamIdentity.AsGuid,
            EventTypes = [typeof(Posted)],
            Projections = [(new StatementProjection(), ProjectionLifecycle.Async)],
        }).Open(PostgresServer.Now).RunAsync(token);
        _ = await store.Run(StoreSchema.Reconcile(SchemaMode.ApplyAllowRebuild)).RunAsync(token);
        Guid id = Guid.NewGuid();
        _ = await store.Run(Events.Append(new StreamKey(id), Seq(new Posted(id, 7), new Posted(id, -2)))).RunAsync(token);
        await using NpgsqlDataSource db = NpgsqlDataSource.Create(direct);
        await using NpgsqlCommand state = db.CreateCommand("SELECT data::text, (SELECT count(*) FROM store.mt_events) FROM store.mt_doc_statement");
        _ = await store.Run(PostgresAddress.RebuildProjection<StatementProjection>()).RunAsync(token);
        await using NpgsqlCommand remove = db.CreateCommand("DELETE FROM store.mt_doc_statement");
        Assert.Equal(1, await remove.ExecuteNonQueryAsync(token));
        _ = await store.Run(PostgresAddress.RebuildProjection<StatementProjection>()).RunAsync(token);
        await using NpgsqlDataReader rows = await state.ExecuteReaderAsync(token);
        Assert.True(await rows.ReadAsync(token));
        Assert.Equal(new Statement(id, 5), JsonSerializer.Deserialize<Statement>(rows.GetString(0), JsonSerializerOptions.Web));
        Assert.Equal(2L, rows.GetInt64(1));
        Assert.False(await rows.ReadAsync(token));
    }

    [Fact]
    public async Task ARejectedDocumentChangeRollsBackItsEventAndLeavesTheExpectedVersionReusable() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (string _, PostgresAddress address) = await cluster.Primary.DatabaseAsync(token);
        await using Store store = await (address with {
            StreamIdentity = StreamIdentity.AsGuid,
            EventTypes = [typeof(Posted)],
        }).Open(PostgresServer.Now).RunAsync(token);
        _ = await store.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        Guid id = Guid.NewGuid();
        StreamKey stream = new(id);
        _ = await store.Run(Events.Append(stream, Seq(new Posted(id, 10)))).RunAsync(token);
        Precondition version = new Precondition.AtVersion(1);
        _ = await Expect.FailReasonAsync(store.Run(Operation.Transaction(inner =>
            inner.Run(Events.Append(stream, Seq(new Posted(id, -7)), version))
                .Bind(_ => inner.Run(Document.Delete("invoices", "unissued", new Precondition.Exists()))))), StorageReason.NotFound);
        _ = await store.Run(Events.Append(stream, Seq(new Posted(id, -2), new Posted(id, -3)), version)).RunAsync(token);
        Seq<RecordedEvent<Posted>> history = await store.Run(Events.Read<Posted>(stream)).RunAsync(token);
        Assert.Equal([1L, 2L, 3L], history.Select(static entry => entry.Version));
        Assert.Equal([10L, -2L, -3L], history.Select(static entry => entry.Data.Amount));
    }
}
