using LinqToDB.Mapping;
using NodaTime;
using NodaTime.Testing;
using Npgsql;
using Rasm.Data.Records;
using Rasm.Data.Server.Postgres;
using Rasm.Testing;
using Xunit;

namespace Rasm.Data.Server.Tests;

[Collection(typeof(PostgresCollection))]
public sealed class UpkeepTests(PostgresCluster cluster) {
    public sealed record Reading(int Id, Instant CapturedAt, string Sensor);

    private static StoreSchema Readings(Seq<SchemaSpec<Reading>> specs, Seq<Retirement<Reading>> retirements = default)
        => StoreSchema.Empty.Entity<Reading>(map => map.HasAttribute(new TableAttribute("readings") { IsColumnAttributeRequired = false })
            .HasPrimaryKey(row => row.Id, 0).HasPrimaryKey(row => row.CapturedAt, 1), specs, retirements);

    [Fact]
    public async Task ATypeModifierHazardBlocksEvenAnAuthorizedRenameAndTableRetirement() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreSchema requested = Readings([], [new Retirement<Reading>.RenamedColumn("Device", ColumnRef.Of((Reading row) => row.Sensor))])
            .RetireTable("public.obsolete");
        var (direct, address) = await cluster.DatabaseAsync(token, requested);
        await using NpgsqlDataSource db = NpgsqlDataSource.Create(direct);
        await using NpgsqlCommand seed = db.CreateCommand("""
            CREATE TABLE obsolete (id integer);
            CREATE TABLE readings ("Id" integer, "CapturedAt" timestamptz(2), "Device" text NOT NULL, PRIMARY KEY ("Id","CapturedAt"));
            INSERT INTO readings VALUES (1, now(), 'unexported');
            """);
        _ = await seed.ExecuteNonQueryAsync(token);
        await using Store store = await address.Open(PostgresCluster.Now).RunAsync(token);
        Seq<SchemaStep> plan = await store.Run(StoreSchema.Reconcile(SchemaMode.PlanOnly)).RunAsync(token);
        Assert.Contains(plan, static step => step is SchemaStep.Hazard);
        await Expect.FailReasonAsync(store.Run(StoreSchema.Reconcile(SchemaMode.ApplyAllowRebuild)), DataReason.SchemaBlocked);
        await using NpgsqlCommand untouched = db.CreateCommand("""
            SELECT "Device" FROM readings WHERE to_regclass('obsolete') IS NOT NULL AND to_regclass('store.documents') IS NULL
            """);
        Assert.Equal("unexported", await untouched.ExecuteScalarAsync(token));
    }

    [Fact]
    public async Task RotationMovesLateRowsOutOfOverflowAndRetainsExactlyTheWindowIncludingItsLowerBoundary() {
        CancellationToken token = TestContext.Current.CancellationToken;
        FakeClock clock = FakeClock.FromUtc(2026, 1, 1);
        StoreSchema schema = Readings([
            new SchemaSpec<Reading>.Partitioned(ColumnRef.Of((Reading row) => row.CapturedAt), PeriodUnits.Days, 2, 3),
            new SchemaSpec<Reading>.Index("by_sensor", IndexKind.BTree, [ColumnRef.Of((Reading row) => row.Sensor)]),
        ]);
        var (direct, address) = await cluster.DatabaseAsync(token, schema);
        await using Store store = await address.Open(IO.lift(clock.GetCurrentInstant)).RunAsync(token);
        _ = await store.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        Instant start = clock.GetCurrentInstant();
        int[] days = [-1, 0, 6, 7, 9, 10, 12, 14];
        _ = await store.Run(Tables.Write(WriteMode.Insert, toSeq(days.Select(day => new Reading(day, start + NodaTime.Duration.FromDays(day), "west"))))).RunAsync(token);
        clock.AdvanceDays(10);
        Seq<MaintenanceStep> plan = await store.Run(Maintenance.Run(MaintenanceMode.Inspect, new Retention())).RunAsync(token);
        Assert.Contains(plan, static step => step is MaintenanceStep.Removed);
        await using NpgsqlDataSource db = NpgsqlDataSource.Create(direct);
        await using NpgsqlCommand ids = db.CreateCommand("""SELECT array_agg("Id" ORDER BY "Id") FROM readings""");
        Assert.Equal(days, Assert.IsType<int[]>(await ids.ExecuteScalarAsync(token)));
        _ = await store.Run(Maintenance.Run(MaintenanceMode.Apply, new Retention())).RunAsync(token);
        Assert.Equal(days.Where(static day => day >= 7), Assert.IsType<int[]>(await ids.ExecuteScalarAsync(token)));
        await using NpgsqlCommand overflow = db.CreateCommand("""SELECT array_agg("Id") FROM readings_default""");
        Assert.Equal([14], Assert.IsType<int[]>(await overflow.ExecuteScalarAsync(token)));
        await using NpgsqlCommand indexed = db.CreateCommand("""
            SELECT count(*) FROM pg_partition_tree('readings') t WHERE t.isleaf AND NOT EXISTS (
                SELECT FROM pg_partition_tree('by_sensor') i JOIN pg_index x ON x.indexrelid = i.relid
                WHERE i.isleaf AND x.indrelid = t.relid AND x.indisvalid)
            """);
        Assert.Equal(0L, await indexed.ExecuteScalarAsync(token));
    }

    [Fact]
    public async Task RepartitioningRequiresConsentAndRepackingRewritesEveryPopulatedLeafWithoutLosingRows() {
        CancellationToken token = TestContext.Current.CancellationToken;
        var (direct, address) = await cluster.DatabaseAsync(token, Readings([]));
        FakeClock clock = FakeClock.FromUtc(2026, 1, 1);
        IO<Instant> now = IO.lift(clock.GetCurrentInstant);
        await using (Store original = await address.Open(now).RunAsync(token)) {
            _ = await original.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
            _ = await original.Run(Tables.Write(WriteMode.Insert, Seq(
                new Reading(1, clock.GetCurrentInstant(), "one"),
                new Reading(2, clock.GetCurrentInstant() + NodaTime.Duration.FromDays(10), "two")))).RunAsync(token);
        }
        await using Store split = await (address with {
            Schema = Readings([new SchemaSpec<Reading>.Partitioned(ColumnRef.Of((Reading row) => row.CapturedAt), PeriodUnits.Days, 1, 1)]),
        }).Open(now).RunAsync(token);
        await Expect.FailReasonAsync(split.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)), DataReason.SchemaBlocked);
        await using NpgsqlDataSource db = NpgsqlDataSource.Create(direct);
        await using NpgsqlCommand unchanged = db.CreateCommand("SELECT relkind::text FROM pg_class WHERE oid = 'readings'::regclass");
        Assert.Equal("r", await unchanged.ExecuteScalarAsync(token));
        _ = await split.Run(StoreSchema.Reconcile(SchemaMode.ApplyAllowRebuild)).RunAsync(token);
        await using NpgsqlCommand files = db.CreateCommand("SELECT array_agg(DISTINCT pg_relation_filenode(tableoid)) FROM readings");
        uint[] before = Assert.IsType<uint[]>(await files.ExecuteScalarAsync(token));
        Assert.Equal(2, before.Length);
        _ = await split.Run(PostgresAddress.Repack<Reading>(RepackMode.Exclusive)).RunAsync(token);
        Assert.Empty(before.Intersect(Assert.IsType<uint[]>(await files.ExecuteScalarAsync(token))));
        await using NpgsqlCommand rows = db.CreateCommand("""SELECT array_agg("Sensor" ORDER BY "Id") FROM readings""");
        Assert.Equal(["one", "two"], Assert.IsType<string[]>(await rows.ExecuteScalarAsync(token)));
    }

    [Fact(Timeout = 60_000)]
    public async Task UpkeepSkipsLockedExpiredKeysWithoutCountingThemOrDeletingLiveKeys() {
        CancellationToken token = TestContext.Current.CancellationToken;
        var (direct, address) = await cluster.DatabaseAsync(token);
        FakeClock clock = FakeClock.FromUtc(2026, 1, 1);
        await using Store store = await address.Open(IO.lift(clock.GetCurrentInstant)).RunAsync(token);
        _ = await store.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        StoreCodec<int> number = new StoreCodec<int>.MsgPack();
        _ = await store.Run(KeyValue.Set("frames", "held", 1, number, expiry: NodaTime.Duration.FromHours(1))).RunAsync(token);
        _ = await store.Run(KeyValue.Set("frames", "expired", 2, number, expiry: NodaTime.Duration.FromHours(1))).RunAsync(token);
        _ = await store.Run(KeyValue.Set("frames", "live", 3, number, expiry: NodaTime.Duration.FromDays(1))).RunAsync(token);
        clock.AdvanceHours(2);
        await using NpgsqlDataSource db = NpgsqlDataSource.Create(direct);
        await using NpgsqlConnection open = await db.OpenConnectionAsync(token);
        await using NpgsqlTransaction held = await open.BeginTransactionAsync(token);
        await using NpgsqlCommand lockRow = new("""SELECT 1 FROM store.values WHERE "Key" = 'held' FOR UPDATE""", open, held);
        _ = await lockRow.ExecuteNonQueryAsync(token);
        Seq<MaintenanceStep> changes = await store.Run(Maintenance.Run(MaintenanceMode.Apply, new Retention())).RunAsync(token);
        Assert.Contains(new MaintenanceStep.Removed("store.values", 1), changes);
        await using NpgsqlCommand keys = db.CreateCommand("""SELECT array_agg("Key"::text ORDER BY "Key") FROM store.values""");
        Assert.Equal(["held", "live"], Assert.IsType<string[]>(await keys.ExecuteScalarAsync(token)));
        await held.RollbackAsync(token);
        _ = await store.Run(Maintenance.Run(MaintenanceMode.Apply, new Retention())).RunAsync(token);
        Assert.Equal(["live"], Assert.IsType<string[]>(await keys.ExecuteScalarAsync(token)));
    }
}
