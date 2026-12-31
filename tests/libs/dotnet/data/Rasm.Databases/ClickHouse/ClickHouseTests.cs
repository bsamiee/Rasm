using System.ComponentModel;
using System.Data.Common;
using ClickHouse.Driver.ADO;
using LinqToDB.Mapping;
using NodaTime;
using Rasm.Databases.ClickHouse;
using Rasm.Storage.Records;
using Rasm.Testing;
using Rasm.Testing.Containers;
using Testcontainers.ClickHouse;
using Xunit;
using Xunit.Sdk;

namespace Rasm.Databases.Tests.ClickHouse;

// --- [FIXTURES] ------------------------------------------------------------------------

public sealed class Analytics(IMessageSink sink) : DatabaseServer<ClickHouseBuilder, ClickHouseContainer>(sink) {
    public override DbProviderFactory DbProviderFactory => ClickHouseConnectionFactory.Instance;

    protected override ClickHouseBuilder Configure() => new ClickHouseBuilder(ContainerImages.Pinned("clickhouse")).WithTmpfsMount("/var/lib/clickhouse");
}

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ClickHouseTests(Analytics server) : IClassFixture<Analytics> {
    private sealed record Sample(int Id, ulong Version, long Value, Instant At);
    private sealed record Charge(int Id, long Amount);

    private static readonly ColumnRef<Sample> s_id = ColumnRef.Of(static (Sample row) => row.Id);
    private static readonly MergeEngine<Sample> s_replacing = new MergeEngine<Sample>.Replacing(ColumnRef.Of(static (Sample row) => row.Version));
    private static readonly Instant s_at = Instant.FromUtc(2026, 1, 1, 12, 0) + NodaTime.Duration.FromTicks(1_234_567);
    private static readonly IO<Instant> s_now = IO.pure(s_at);

    private static readonly StoreSchema s_samples = StoreSchema.Empty.Entity<Sample>(static map => map
        .HasAttribute(new TableAttribute("samples") { IsColumnAttributeRequired = false }).HasPrimaryKey(static row => row.Id));

    private static ClickHouseAddress Address(string connection, MergeEngine<Sample> engine) => new ClickHouseAddress(connection, s_samples).WithTable(new TableStorage<Sample>(engine, [s_id]));

    // --- [SCHEMA]

    [Fact]
    public async Task ChangingEnginesRequiresConsentAndExchangesTheTableWithoutTruncatingFractionalSeconds() {
        CancellationToken token = TestContext.Current.CancellationToken;
        string connection = await server.CreateDatabaseAsync(token);
        await using ClickHouseDataSource raw = new(new ClickHouseClientSettings(connection));
        await using DbCommand create = raw.CreateCommand("""
            CREATE TABLE samples (Id Int32, Version UInt64, Value Int64, At DateTime64(7, 'UTC')) ENGINE = MergeTree ORDER BY Id
            """);
        _ = await create.ExecuteNonQueryAsync(token);
        await using DbCommand seed = raw.CreateCommand("INSERT INTO samples VALUES (1, 1, 7, '2026-01-01 12:00:00.1234567')");
        _ = await seed.ExecuteNonQueryAsync(token);
        await using Store store = await Address(connection, s_replacing).Open(s_now).RunAsync(token);
        await using DbCommand identity = raw.CreateCommand("SELECT uuid FROM system.tables WHERE database = currentDatabase() AND name = 'samples'");
        Guid original = Assert.IsType<Guid>(await identity.ExecuteScalarAsync(token));
        _ = await Expect.FailReasonAsync(store.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)), StorageReason.SchemaBlocked);
        Assert.Equal(original, await identity.ExecuteScalarAsync(token));
        _ = await store.Run(ClickHouseAddress.ReconcileWithWritesPaused(static work => work)).RunAsync(token);
        Assert.NotEqual(original, Assert.IsType<Guid>(await identity.ExecuteScalarAsync(token)));
        await using DbCommand time = raw.CreateCommand("SELECT toUnixTimestamp64Nano(At) FROM samples FINAL");
        Assert.Equal(s_at.ToUnixTimeTicks() * 100, await time.ExecuteScalarAsync(token));
        Assert.Empty(await store.Run(StoreSchema.Reconcile(SchemaMode.PlanOnly)).RunAsync(token));
    }

    [Fact]
    public async Task ARebuildThatCarriesNoColumnIsBlockedEvenWithConsentAndKeepsTheRows() {
        CancellationToken token = TestContext.Current.CancellationToken;
        string connection = await server.CreateDatabaseAsync(token);
        await using ClickHouseDataSource raw = new(new ClickHouseClientSettings(connection));
        await using DbCommand create = raw.CreateCommand("CREATE TABLE samples (Legacy Int64) ENGINE = MergeTree ORDER BY tuple()");
        _ = await create.ExecuteNonQueryAsync(token);
        await using DbCommand seed = raw.CreateCommand("INSERT INTO samples VALUES (5), (8)");
        _ = await seed.ExecuteNonQueryAsync(token);
        StoreSchema retiring = StoreSchema.Empty.Entity(
            static map => map.HasAttribute(new TableAttribute("samples") { IsColumnAttributeRequired = false }).HasPrimaryKey(static row => row.Id),
            retirements: [new Retirement<Sample>.DroppedColumn("Legacy")]);
        ClickHouseAddress address = new ClickHouseAddress(connection, retiring).WithTable(new TableStorage<Sample>(s_replacing, [s_id]));
        await using Store store = await address.Open(s_now).RunAsync(token);
        _ = await Expect.FailReasonAsync(store.Run(ClickHouseAddress.ReconcileWithWritesPaused(static work => work)), StorageReason.SchemaBlocked);
        await using DbCommand remaining = raw.CreateCommand("SELECT Legacy FROM samples ORDER BY Legacy");
        await using DbDataReader rows = await remaining.ExecuteReaderAsync(token);
        Assert.True(await rows.ReadAsync(token));
        Assert.Equal(5L, rows.GetInt64(0));
        Assert.True(await rows.ReadAsync(token));
        Assert.Equal(8L, rows.GetInt64(0));
        Assert.False(await rows.ReadAsync(token));
    }

    // --- [REPLACEMENTS]

    public static TheoryData<WriteMode> Replacements => [WriteMode.Update, WriteMode.Upsert, WriteMode.Merge];

    [Theory]
    [MemberData(nameof(Replacements))]
    public async Task APlainMergeTreeRejectsReplacementWhenPlanning(WriteMode mode) {
        ClickHouseAddress address = Address(server.ConnectionString, new MergeEngine<Sample>.MergeTree());
        await using Store store = await address.Open(s_now).RunAsync(TestContext.Current.CancellationToken);
        _ = Expect.FailedReason(store.Check(Tables.Write(mode, [new Sample(1, 2, 9, s_at)])), StorageReason.Unsupported);
    }

    [Theory]
    [MemberData(nameof(Replacements))]
    public async Task AReplacingSortKeyCannotSubstituteForAMissingPrimaryKey(WriteMode mode) {
        StoreSchema unkeyed = StoreSchema.Empty.Entity<Sample>(static map => map.HasAttribute(new TableAttribute("samples") { IsColumnAttributeRequired = false }));
        ClickHouseAddress address = new ClickHouseAddress(server.ConnectionString, unkeyed).WithTable(new TableStorage<Sample>(s_replacing, [s_id]));
        await using Store store = await address.Open(s_now).RunAsync(TestContext.Current.CancellationToken);
        _ = Expect.FailedReason(store.Check(Tables.Write(mode, Seq(new Sample(1, 2, 9, s_at)))), StorageReason.Invalid);
    }

    [Theory]
    [InlineData(WriteMode.Upsert)]
    [InlineData(WriteMode.Merge)]
    public async Task AStaleReplacementCannotEraseANewerVersionEvenAfterFinalCompaction(WriteMode mode) {
        CancellationToken token = TestContext.Current.CancellationToken;
        string connection = await server.CreateDatabaseAsync(token);
        await using Store store = await Address(connection, s_replacing).Open(s_now).RunAsync(token);
        _ = await store.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        await using ClickHouseDataSource raw = new(new ClickHouseClientSettings(connection));
        await using DbCommand seed = raw.CreateCommand("INSERT INTO samples VALUES (1, 9, 27, now())");
        _ = await seed.ExecuteNonQueryAsync(token);
        _ = await store.Run(Tables.Write(mode, Seq(new Sample(1, 2, 6, s_at), new Sample(2, 1, 3, s_at)))).RunAsync(token);
        _ = await store.Run(ClickHouseAddress.Optimize<Sample>(OptimizeMode.Final)).RunAsync(token);
        await using DbCommand rows = raw.CreateCommand("SELECT Id, Value FROM samples ORDER BY Id");
        await using DbDataReader reader = await rows.ExecuteReaderAsync(token);
        Assert.True(await reader.ReadAsync(token));
        Assert.Equal((1, 27L), (reader.GetInt32(0), reader.GetInt64(1)));
        Assert.True(await reader.ReadAsync(token));
        Assert.Equal((2, 3L), (reader.GetInt32(0), reader.GetInt64(1)));
        Assert.False(await reader.ReadAsync(token));
    }

    [Theory]
    [MemberData(nameof(Replacements))]
    public async Task ARejectedReplacementLeavesTheLastGoodVersionReadable(WriteMode mode) {
        CancellationToken token = TestContext.Current.CancellationToken;
        string connection = await server.CreateDatabaseAsync(token);
        await using ClickHouseDataSource raw = new(new ClickHouseClientSettings(connection));
        await using DbCommand create = raw.CreateCommand("""
            CREATE TABLE samples (Id Int32, Version UInt64, Value Int64, At DateTime64(7, 'UTC'), CONSTRAINT positive CHECK Value > 0)
            ENGINE = ReplacingMergeTree(Version) ORDER BY Id
            """);
        _ = await create.ExecuteNonQueryAsync(token);
        await using DbCommand seed = raw.CreateCommand("INSERT INTO samples VALUES (1, 1, 7, now())");
        _ = await seed.ExecuteNonQueryAsync(token);
        await using Store store = await Address(connection, s_replacing).Open(s_now).RunAsync(token);
        _ = await Expect.FailReasonAsync(store.Run(Tables.Write(mode, [new Sample(1, 2, -1, s_at)])), StorageReason.Invalid);
        await using DbCommand remaining = raw.CreateCommand("SELECT Value FROM samples FINAL WHERE Id = 1");
        Assert.Equal(7L, await remaining.ExecuteScalarAsync(token));
    }

    // --- [MUTATIONS]

    [Fact]
    public async Task UpdatingDuplicateKeysKeepsTheLastInputOnlyForRowsThatExist() {
        CancellationToken token = TestContext.Current.CancellationToken;
        string connection = await server.CreateDatabaseAsync(token);
        ClickHouseAddress address = Address(connection, s_replacing) with { KeyBatchSize = 2 };
        await using Store store = await address.Open(s_now).RunAsync(token);
        _ = await store.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        await using ClickHouseDataSource raw = new(new ClickHouseClientSettings(connection));
        await using DbCommand seed = raw.CreateCommand("INSERT INTO samples VALUES (1, 1, 7, now()), (3, 1, 13, now())");
        _ = await seed.ExecuteNonQueryAsync(token);
        Seq<Sample> updates = [new(1, 4, 33, s_at), new(4, 1, 100, s_at), new(5, 1, 100, s_at), new(1, 3, 25, s_at)];
        long changed = await store.Run(Tables.Write(WriteMode.Update, updates)).RunAsync(token);
        Assert.Equal(1L, changed);
        await using DbCommand result = raw.CreateCommand("""
            SELECT count(), countIf(Id = 1 AND Version = 3 AND Value = 25), countIf(Id = 3 AND Version = 1 AND Value = 13)
            FROM samples FINAL
            """);
        await using DbDataReader rows = await result.ExecuteReaderAsync(token);
        Assert.True(await rows.ReadAsync(token));
        Assert.Equal((2UL, 1UL, 1UL), (await rows.GetFieldValueAsync<ulong>(0, token), await rows.GetFieldValueAsync<ulong>(1, token),
            await rows.GetFieldValueAsync<ulong>(2, token)));
    }

    [Fact]
    public async Task AKeyedDeleteCountsOnlyExistingKeysEvenWhenPayloadsDifferAndKeysRepeat() {
        CancellationToken token = TestContext.Current.CancellationToken;
        string connection = await server.CreateDatabaseAsync(token);
        await using Store store = await Address(connection, new MergeEngine<Sample>.MergeTree()).Open(s_now).RunAsync(token);
        _ = await store.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        await using ClickHouseDataSource raw = new(new ClickHouseClientSettings(connection));
        await using DbCommand seed = raw.CreateCommand("INSERT INTO samples VALUES (1, 1, 7, now()), (3, 1, 13, now())");
        _ = await seed.ExecuteNonQueryAsync(token);
        Seq<Sample> removals = [new(1, 2, 10, s_at), new(2, 1, 13, s_at), new(1, 1, 15, s_at)];
        Assert.Equal(1L, await store.Run(Tables.Write(WriteMode.Delete, removals)).RunAsync(token));
        await using DbCommand remaining = raw.CreateCommand("SELECT Id FROM samples");
        await using DbDataReader rows = await remaining.ExecuteReaderAsync(token);
        Assert.True(await rows.ReadAsync(token));
        Assert.Equal(3, rows.GetInt32(0));
        Assert.False(await rows.ReadAsync(token));
    }

    [Fact]
    public async Task FilteredMutationsCountTheirOwnMatchesAndFinishBeforeTheNextRead() {
        CancellationToken token = TestContext.Current.CancellationToken;
        string connection = await server.CreateDatabaseAsync(token);
        await using Store store = await Address(connection, new MergeEngine<Sample>.MergeTree()).Open(s_now).RunAsync(token);
        _ = await store.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        await using ClickHouseDataSource raw = new(new ClickHouseClientSettings(connection));
        await using DbCommand seed = raw.CreateCommand("INSERT INTO samples VALUES (1, 1, 7, now()), (2, 1, 11, now()), (3, 1, 13, now())");
        _ = await seed.ExecuteNonQueryAsync(token);
        Filter<Sample> firstTwo = Filter.Of(static (Sample row) => row.Id < 3);
        Assert.Equal(2L, await store.Run(Tables.Update(firstTwo, [FieldUpdate.Set(static (Sample row) => row.Value, -1L)])).RunAsync(token));
        Operation<long> remove = Tables.Delete(Filter.Of(static (Sample row) => row.Value < 0L));
        Assert.Equal(2L, await store.Run(remove).RunAsync(token));
        Assert.Equal(0L, await store.Run(remove).RunAsync(token));
        await using DbCommand remaining = raw.CreateCommand("SELECT Id, Value FROM samples");
        await using DbDataReader rows = await remaining.ExecuteReaderAsync(token);
        Assert.True(await rows.ReadAsync(token));
        Assert.Equal((3, 13L), (rows.GetInt32(0), rows.GetInt64(1)));
        Assert.False(await rows.ReadAsync(token));
    }

    // --- [BATCHES]

    [Fact]
    public async Task ARejectedBatchFlushLeavesOnlyTheTablesBeforeTheFailureInRequestOrder() {
        CancellationToken token = TestContext.Current.CancellationToken;
        string connection = await server.CreateDatabaseAsync(token);
        StoreSchema schema = s_samples
            .Entity<Charge>(static map => map.HasAttribute(new TableAttribute("charges") { IsColumnAttributeRequired = false }).HasPrimaryKey(static row => row.Id));
        await using Store store = await new ClickHouseAddress(connection, schema).Open(s_now).RunAsync(token);
        await using ClickHouseDataSource raw = new(new ClickHouseClientSettings(connection));
        await using DbCommand samples = raw.CreateCommand("""
            CREATE TABLE samples (Id Int32, Version UInt64, Value Int64, At DateTime64(7, 'UTC')) ENGINE = MergeTree ORDER BY Id
            """);
        await using DbCommand charges = raw.CreateCommand("""
            CREATE TABLE charges (Id Int32, Amount Int64, CONSTRAINT positive CHECK Amount > 0) ENGINE = MergeTree ORDER BY Id
            """);
        _ = await samples.ExecuteNonQueryAsync(token);
        _ = await charges.ExecuteNonQueryAsync(token);
        Operation<long> rejected = Tables.Write(WriteMode.Insert, Seq(new Charge(1, -1)));
        Operation<long> earlier = Tables.Write(WriteMode.Insert, Seq(new Sample(1, 1, 7, s_at)));
        Operation<long> later = Tables.Write(WriteMode.Insert, Seq(new Sample(2, 1, 9, s_at)));
        _ = await Expect.FailReasonAsync(store.Run(Operation.Apply(earlier.Map<Func<long, long>>(x => y => x + y), rejected).As().In(new Scope.Batch())), StorageReason.Invalid);
        _ = await Expect.FailReasonAsync(store.Run(Operation.Apply(rejected.Map<Func<long, long>>(x => y => x + y), later).As().In(new Scope.Batch())), StorageReason.Invalid);
        await using DbCommand saved = raw.CreateCommand("SELECT Id FROM samples");
        await using DbDataReader rows = await saved.ExecuteReaderAsync(token);
        Assert.True(await rows.ReadAsync(token));
        Assert.Equal(1, rows.GetInt32(0));
        Assert.False(await rows.ReadAsync(token));
    }

    [Fact]
    public Task AReadPlannedBeforeTwoWritesToTheSameTableSeesBothAfterFlush() => SeesFlushedWritesAsync(Tables.Select(new RowQuery<Sample>(Order: [new(s_id, ListSortDirection.Ascending)])));

    [Fact]
    public Task AQueryPlannedBeforeTwoWritesToTheSameTableSeesBothAfterFlush()
        => SeesFlushedWritesAsync(Tables.Query(static db => LinqToDB.DataExtensions.GetTable<Sample>(db).OrderBy(static row => row.Id)));

    private async Task SeesFlushedWritesAsync(Operation<Seq<Sample>> read) {
        CancellationToken token = TestContext.Current.CancellationToken;
        string connection = await server.CreateDatabaseAsync(token);
        await using Store store = await Address(connection, s_replacing).Open(s_now).RunAsync(token);
        _ = await store.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        Seq<Sample> rows = [new Sample(1, 1, 7, s_at), new Sample(2, 1, 11, s_at)];
        K<Operation, long> writes = Operation.Apply(Tables.Write(WriteMode.Upsert, Seq(rows[0])).Map<Func<long, long>>(static x => y => x + y),
            Tables.Write(WriteMode.Merge, Seq(rows[1])));
        Operation<Seq<Sample>> batch = Operation.Apply(read.Map<Func<long, Seq<Sample>>>(static visible => _ => visible), writes).As().In(new Scope.Batch());
        Seq<Sample> visible = await store.Run(batch).RunAsync(token);
        Assert.Equal(rows, visible);
        await using ClickHouseDataSource raw = new(new ClickHouseClientSettings(connection));
        await using DbCommand saved = raw.CreateCommand("SELECT Id, Value FROM samples ORDER BY Id");
        await using DbDataReader reader = await saved.ExecuteReaderAsync(token);
        Assert.True(await reader.ReadAsync(token));
        Assert.Equal((1, 7L), (reader.GetInt32(0), reader.GetInt64(1)));
        Assert.True(await reader.ReadAsync(token));
        Assert.Equal((2, 11L), (reader.GetInt32(0), reader.GetInt64(1)));
        Assert.False(await reader.ReadAsync(token));
    }

    public static TheoryData<Operation<long>> Mutations {
        get {
            Seq<Sample> rows = [new Sample(1, 1, 7, s_at)];
            Filter<Sample> matches = Filter.Of(static (Sample row) => row.Id == 1);
            return [
                Tables.Write(WriteMode.Update, rows),
                Tables.Write(WriteMode.Delete, rows),
                Tables.Update(matches, [FieldUpdate.Set(static (Sample row) => row.Value, 0L)]),
                Tables.Delete(matches),
                ClickHouseAddress.Optimize<Sample>(OptimizeMode.Merge).Map(static _ => 0L),
            ];
        }
    }

    [Theory]
    [MemberData(nameof(Mutations), DisableDiscoveryEnumeration = true)]
    public async Task AForbiddenMutationAtTheEndOfABatchPreventsEarlierInserts(Operation<long> change) {
        CancellationToken token = TestContext.Current.CancellationToken;
        string connection = await server.CreateDatabaseAsync(token);
        await using Store store = await Address(connection, s_replacing).Open(s_now).RunAsync(token);
        _ = await store.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        Operation<long> insert = Tables.Write(WriteMode.BulkCopy, Seq(new Sample(1, 1, 7, s_at)));
        Operation<long> batch = Operation.Apply(insert.Map<Func<long, long>>(static x => y => x + y), change).As().In(new Scope.Batch());
        _ = Expect.FailedReason(store.Check(batch), StorageReason.Unsupported);
        _ = await Expect.FailReasonAsync(store.Run(batch), StorageReason.Unsupported);
        await using ClickHouseDataSource raw = new(new ClickHouseClientSettings(connection));
        await using DbCommand saved = raw.CreateCommand("SELECT count() FROM samples");
        Assert.Equal(0UL, await saved.ExecuteScalarAsync(token));
    }
}
