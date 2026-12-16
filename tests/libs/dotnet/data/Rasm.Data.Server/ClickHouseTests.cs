using System.Data.Common;
using ClickHouse.Driver;
using ClickHouse.Driver.ADO;
using LinqToDB.Mapping;
using NodaTime;
using Rasm.Data.Records;
using Rasm.Data.Server.ClickHouse;
using Rasm.Testing;
using Testcontainers.ClickHouse;
using Testcontainers.Xunit;
using Xunit;
using Xunit.Sdk;

namespace Rasm.Data.Server.Tests;

public sealed class Analytics(IMessageSink sink) : ContainerFixture<ClickHouseBuilder, ClickHouseContainer>(sink) {
    protected override ClickHouseBuilder Configure() => new("clickhouse/clickhouse-server:26.11.21.36");

    public async Task<string> DatabaseAsync(CancellationToken token) {
        string name = $"test_{Guid.NewGuid():N}";
        string connection = Container.GetConnectionString();
        await using ClickHouseDataSource admin = new(new ClickHouseClientSettings(connection));
        await using DbCommand create = admin.CreateCommand($"CREATE DATABASE {name}");
        _ = await create.ExecuteNonQueryAsync(token);
        return new DbConnectionStringBuilder { ConnectionString = connection, ["Database"] = name }.ConnectionString;
    }
}

public sealed class ClickHouseTests(Analytics server) : IClassFixture<Analytics> {
    public sealed record Sample(int Id, ulong Version, long Value, Instant At);

    private static readonly ColumnRef<Sample> s_id = ColumnRef.Of((Sample row) => row.Id);
    private static readonly MergeEngine<Sample> s_replacing = new MergeEngine<Sample>.Replacing(ColumnRef.Of((Sample row) => row.Version));
    private static readonly IO<Instant> s_now = IO.lift(SystemClock.Instance.GetCurrentInstant);
    private static readonly Instant s_at = Instant.FromUtc(2026, 1, 1, 12, 0) + NodaTime.Duration.FromTicks(1_234_567);

    private static ClickHouseAddress Address(string connection, MergeEngine<Sample> engine)
        => new ClickHouseAddress(connection, StoreSchema.Empty.Entity<Sample>(map => map
                .HasAttribute(new TableAttribute("samples") { IsColumnAttributeRequired = false }).HasPrimaryKey(row => row.Id)))
            .WithTable(new TableStorage<Sample>(engine, [s_id]));

    [Fact]
    public async Task ChangingEnginesRequiresConsentAndExchangesTheTableWithoutTruncatingFractionalSeconds() {
        CancellationToken token = TestContext.Current.CancellationToken;
        string connection = await server.DatabaseAsync(token);
        await using ClickHouseDataSource raw = new(new ClickHouseClientSettings(connection));
        await using DbCommand create = raw.CreateCommand("""
            CREATE TABLE samples (Id Int32, Version UInt64, Value Int64, At DateTime64(7, 'UTC')) ENGINE = MergeTree ORDER BY Id
            """);
        _ = await create.ExecuteNonQueryAsync(token);
        await using DbCommand seed = raw.CreateCommand("INSERT INTO samples VALUES (1, 1, 7, '2026-01-01 12:00:00.1234567')");
        _ = await seed.ExecuteNonQueryAsync(token);
        await using Store store = await Address(connection, s_replacing).Open(s_now).RunAsync(token);
        await Expect.FailReasonAsync(store.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)), DataReason.SchemaBlocked);
        await using DbCommand engine = raw.CreateCommand("SELECT engine FROM system.tables WHERE database = currentDatabase() AND name = 'samples'");
        Assert.Equal("MergeTree", await engine.ExecuteScalarAsync(token));
        _ = await store.Run(StoreSchema.Reconcile(SchemaMode.ApplyAllowRebuild)).RunAsync(token);
        Assert.Equal("ReplacingMergeTree", await engine.ExecuteScalarAsync(token));
        await using DbCommand time = raw.CreateCommand("SELECT toUnixTimestamp64Nano(At) FROM samples FINAL");
        Assert.Equal(s_at.ToUnixTimeTicks() * 100, await time.ExecuteScalarAsync(token));
        Assert.Empty(await store.Run(StoreSchema.Reconcile(SchemaMode.PlanOnly)).RunAsync(token));
    }

    public static TheoryData<WriteMode> Replacements => new() { WriteMode.Update, WriteMode.Upsert, WriteMode.Merge };

    [Theory]
    [MemberData(nameof(Replacements))]
    public async Task APlainMergeTreeRefusesRowReplacementBeforeItCanDeleteAnything(WriteMode mode) {
        CancellationToken token = TestContext.Current.CancellationToken;
        string connection = await server.DatabaseAsync(token);
        await using Store store = await Address(connection, new MergeEngine<Sample>.MergeTree()).Open(s_now).RunAsync(token);
        Expect.FailedReason(store.Check(Tables.Write<Sample>(mode, [new Sample(1, 2, 9, s_at)])), DataReason.Unsupported);
    }

    [Theory]
    [MemberData(nameof(Replacements))]
    public async Task ARejectedReplacementLeavesTheLastGoodVersionReadable(WriteMode mode) {
        CancellationToken token = TestContext.Current.CancellationToken;
        string connection = await server.DatabaseAsync(token);
        await using ClickHouseDataSource raw = new(new ClickHouseClientSettings(connection));
        await using DbCommand create = raw.CreateCommand("""
            CREATE TABLE samples (Id Int32, Version UInt64, Value Int64, At DateTime64(7, 'UTC'), CONSTRAINT positive CHECK Value > 0)
            ENGINE = ReplacingMergeTree(Version) ORDER BY Id
            """);
        _ = await create.ExecuteNonQueryAsync(token);
        await using DbCommand seed = raw.CreateCommand("INSERT INTO samples VALUES (1, 1, 7, now())");
        _ = await seed.ExecuteNonQueryAsync(token);
        await using Store store = await Address(connection, s_replacing).Open(s_now).RunAsync(token);
        await Expect.FailReasonAsync(store.Run(Tables.Write<Sample>(mode, [new Sample(1, 2, -1, s_at)])), DataReason.Invalid);
        await using DbCommand remaining = raw.CreateCommand("SELECT Value FROM samples FINAL WHERE Id = 1");
        Assert.Equal(7L, await remaining.ExecuteScalarAsync(token));
    }

    [Fact]
    public async Task UpdatingDuplicateKeysKeepsTheLastInputOnlyForRowsThatExist() {
        CancellationToken token = TestContext.Current.CancellationToken;
        string connection = await server.DatabaseAsync(token);
        await using Store store = await Address(connection, s_replacing).Open(s_now).RunAsync(token);
        _ = await store.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        await using ClickHouseDataSource raw = new(new ClickHouseClientSettings(connection));
        await using DbCommand seed = raw.CreateCommand("INSERT INTO samples VALUES (1, 1, 7, now()), (3, 1, 13, now())");
        _ = await seed.ExecuteNonQueryAsync(token);
        long changed = await store.Run(Tables.Write<Sample>(WriteMode.Update, [
            new Sample(1, 4, 33, s_at), new Sample(2, 1, 100, s_at), new Sample(1, 3, 25, s_at),
        ])).RunAsync(token);
        Assert.Equal(1L, changed);
        await using DbCommand result = raw.CreateCommand("SELECT sum(Value) FROM samples FINAL");
        Assert.Equal(25L + 13, await result.ExecuteScalarAsync(token));
    }

    [Fact]
    public async Task ABufferedReadRunsAfterTheFlushAndBatchedMutationsFailAtPlanning() {
        CancellationToken token = TestContext.Current.CancellationToken;
        string connection = await server.DatabaseAsync(token);
        await using Store store = await Address(connection, s_replacing).Open(s_now).RunAsync(token);
        _ = await store.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        Seq<Sample> rows = [new Sample(1, 1, 7, s_at), new Sample(2, 1, 11, s_at)];
        Op<Seq<Sample>> batch = Op.Apply(Op.Map<Seq<Sample>, Func<long, Seq<Sample>>>(static read => _ => read,
            Tables.Select<Sample>()), Tables.Write(WriteMode.Upsert, rows)).As().In(new Scope.Batch());
        Seq<Sample> visible = await store.Run(batch).RunAsync(token);
        await using ClickHouseDataSource raw = new(new ClickHouseClientSettings(connection));
        await using DbCommand total = raw.CreateCommand("SELECT sum(Value) FROM samples");
        Assert.Equal(visible.Sum(static row => row.Value), await total.ExecuteScalarAsync(token));
        Assert.Equal(rows.Count, visible.Count);
        Filter<Sample> matches = Filter.Compare((Sample row) => row.Id, 1);
        Assert.All(new[] {
            Tables.Write(WriteMode.Update, rows), Tables.Write(WriteMode.Delete, rows),
            Tables.Update(matches, [FieldUpdate.Set((Sample row) => row.Value, 0L)]), Tables.Delete(matches),
        }, operation => Expect.FailedReason(store.Check(operation.In(new Scope.Batch())), DataReason.Unsupported));
    }
}
