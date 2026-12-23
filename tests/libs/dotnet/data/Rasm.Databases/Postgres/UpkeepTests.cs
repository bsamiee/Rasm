using DotNet.Testcontainers.Configurations;
using LinqToDB.Mapping;
using NodaTime;
using NodaTime.Testing;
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
public sealed class UpkeepTests(PostgresCluster cluster) {
    private sealed record Reading(int Id, Instant CapturedAt, string Sensor);
    private sealed record Coverage(int Id, int Room, Interval During);
    private sealed record Reservation(int Id, int Room, Interval During);

    private static StoreSchema Readings(Seq<SchemaSpec<Reading>> specs, Seq<Retirement<Reading>> retirements = default)
        => StoreSchema.Empty.Entity(static map => map.HasAttribute(new TableAttribute("readings") { IsColumnAttributeRequired = false })
            .HasPrimaryKey(static row => row.Id, 0).HasPrimaryKey(static row => row.CapturedAt, 1), specs, retirements);

    [Fact]
    public async Task AReservationMaySpanAdjacentPeriodsButCannotOutliveEvenOneMicrosecondOfCoverage() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreSchema schema = StoreSchema.Empty
            .Entity(map => map.HasAttribute(new TableAttribute("coverage") { IsColumnAttributeRequired = false }).HasPrimaryKey(row => row.Id), [
                new SchemaSpec<Coverage>.TemporalUnique("room_hours", [ColumnRef.Of((Coverage row) => row.Room)], ColumnRef.Of((Coverage row) => row.During)),
            ])
            .Entity(map => map.HasAttribute(new TableAttribute("reservations") { IsColumnAttributeRequired = false }).HasPrimaryKey(row => row.Id), [
                SchemaSpec.ForeignKey("reserved_hours",
                    [(ColumnRef.Of((Reservation row) => row.Room), ColumnRef.Of((Coverage row) => row.Room))], DeleteAction.NoAction,
                    (ColumnRef.Of((Reservation row) => row.During), ColumnRef.Of((Coverage row) => row.During))),
            ]);
        (string direct, PostgresAddress address) = await cluster.Primary.DatabaseAsync(token, schema);
        await using Store store = await address.Open(PostgresServer.Now).RunAsync(token);
        _ = await store.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        Instant noon = Instant.FromUtc(2026, 1, 1, 12, 0);
        NodaTime.Duration hour = NodaTime.Duration.FromHours(1);
        _ = await store.Run(Tables.Write(WriteMode.Insert, Seq(
            new Coverage(1, 1, new Interval(noon - hour, noon)),
            new Coverage(2, 1, new Interval(noon, noon + hour)),
            new Coverage(3, 2, new Interval(noon, noon + hour + hour))))).RunAsync(token);
        Reservation valid = new(1, 1, new Interval(noon - hour, noon + hour));
        _ = await store.Run(Tables.Write(WriteMode.Insert, Seq(valid))).RunAsync(token);
        Reservation excess = valid with { Id = 2, During = new Interval(noon, noon + hour + NodaTime.Duration.FromTicks(10)) };
        _ = await Expect.FailReasonAsync(store.Run(Tables.Write(WriteMode.Insert, Seq(excess))), StorageReason.PreconditionFailed);
        _ = await Expect.FailReasonAsync(store.Run(Tables.Delete(Filter.Compare((Coverage row) => row.Id, 2))), StorageReason.PreconditionFailed);
        await using NpgsqlDataSource db = NpgsqlDataSource.Create(direct);
        await using NpgsqlCommand retained = db.CreateCommand("SELECT (SELECT count(*) FROM reservations), (SELECT count(*) FROM coverage)");
        await using NpgsqlDataReader counts = await retained.ExecuteReaderAsync(token);
        Assert.True(await counts.ReadAsync(token));
        Assert.Equal((1L, 3L), (counts.GetInt64(0), counts.GetInt64(1)));
    }

    [Fact]
    public async Task ATypeModifierHazardBlocksEvenAnAuthorizedRenameAndTableRetirement() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreSchema requested = Readings([], [new Retirement<Reading>.RenamedColumn("Device", ColumnRef.Of((Reading row) => row.Sensor))])
            .RetireTable("public.obsolete");
        (string direct, PostgresAddress address) = await cluster.Primary.DatabaseAsync(token, requested);
        await using NpgsqlDataSource db = NpgsqlDataSource.Create(direct);
        await using NpgsqlCommand seed = db.CreateCommand("""
            CREATE TABLE obsolete (id integer);
            CREATE TABLE readings ("Id" integer, "CapturedAt" timestamptz(2), "Device" text NOT NULL, PRIMARY KEY ("Id","CapturedAt"));
            INSERT INTO readings VALUES (1, now(), 'unexported');
            """);
        _ = await seed.ExecuteNonQueryAsync(token);
        await using Store store = await address.Open(PostgresServer.Now).RunAsync(token);
        Seq<SchemaStep> plan = await store.Run(StoreSchema.Reconcile(SchemaMode.PlanOnly)).RunAsync(token);
        Assert.Contains(plan, static step => step is SchemaStep.Hazard);
        _ = await Expect.FailReasonAsync(store.Run(StoreSchema.Reconcile(SchemaMode.ApplyAllowRebuild)), StorageReason.SchemaBlocked);
        await using NpgsqlCommand untouched = db.CreateCommand("""
            SELECT "Device" FROM readings WHERE to_regclass('obsolete') IS NOT NULL AND to_regclass('store.documents') IS NULL
            """);
        Assert.Equal("unexported", await untouched.ExecuteScalarAsync(token));
    }

    [Fact]
    public async Task RetiringAFilteredUniqueIndexLeavesAnUnmanagedIndexOnTheSameColumnAlone() {
        CancellationToken token = TestContext.Current.CancellationToken;
        ColumnRef<Reading> sensor = ColumnRef.Of((Reading row) => row.Sensor);
        (string direct, PostgresAddress address) = await cluster.Primary.DatabaseAsync(token, Readings([
            new SchemaSpec<Reading>.Index("active_sensor", IndexKind.Unique, [sensor], Filter.Compare((Reading row) => row.Id, 0, CompareOp.Gt)),
        ]));
        await using NpgsqlDataSource db = NpgsqlDataSource.Create(direct);
        await using (Store managed = await address.Open(PostgresServer.Now).RunAsync(token))
            _ = await managed.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);

        await using NpgsqlCommand seed = db.CreateCommand("""
            CREATE INDEX external_sensor ON readings ("Sensor");
            INSERT INTO readings ("Id", "CapturedAt", "Sensor") VALUES (0, now(), 'north'), (1, now(), 'north')
            """);
        _ = await seed.ExecuteNonQueryAsync(token);
        await using NpgsqlCommand duplicate = db.CreateCommand("""
            INSERT INTO readings ("Id", "CapturedAt", "Sensor") VALUES (2, now(), 'north')
            """);
        PostgresException conflict = await Assert.ThrowsAsync<PostgresException>(() => duplicate.ExecuteNonQueryAsync(token));
        Assert.Equal(PostgresErrorCodes.UniqueViolation, conflict.SqlState);
        await using NpgsqlCommand external = db.CreateCommand("SELECT 'external_sensor'::regclass::oid");
        uint before = Assert.IsType<uint>(await external.ExecuteScalarAsync(token));
        await using Store retired = await (address with { Schema = Readings([]) }).Open(PostgresServer.Now).RunAsync(token);
        _ = await retired.Run(StoreSchema.Reconcile(SchemaMode.ApplyAllowRebuild)).RunAsync(token);
        Assert.Equal(1, await duplicate.ExecuteNonQueryAsync(token));
        Assert.Equal(before, await external.ExecuteScalarAsync(token));
        Assert.Empty(await retired.Run(StoreSchema.Reconcile(SchemaMode.PlanOnly)).RunAsync(token));
    }

    [Fact]
    public async Task LosingSchemaUsageAloneRequiresRepairWithoutGrantingTheApplicationDdlRights() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (string direct, PostgresAddress address) = await cluster.Primary.DatabaseAsync(token);
        string role = $"worker_{Guid.NewGuid():N}";
        await using NpgsqlDataSource db = NpgsqlDataSource.Create(direct);
        await using NpgsqlCommand create = db.CreateCommand($"CREATE ROLE {role}");
        _ = await create.ExecuteNonQueryAsync(token);
        await using Store store = await (address with { ApplicationRole = role }).Open(PostgresServer.Now).RunAsync(token);
        _ = await store.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        await using NpgsqlCommand lose = db.CreateCommand($"REVOKE USAGE ON SCHEMA store FROM {role}");
        _ = await lose.ExecuteNonQueryAsync(token);
        _ = await store.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        await using NpgsqlCommand access = db.CreateCommand($"""
            SELECT has_schema_privilege('{role}', 'store', 'USAGE')
               AND has_table_privilege('{role}', 'store.work', 'UPDATE')
               AND NOT has_schema_privilege('{role}', 'store', 'CREATE')
               AND NOT has_table_privilege('{role}', 'store.work', 'TRUNCATE')
               AND EXISTS (SELECT 1 FROM pg_db_role_setting AS settings
                             JOIN pg_roles AS principal ON principal.oid = settings.setrole
                             JOIN pg_database AS db ON db.oid = settings.setdatabase
                           WHERE principal.rolname = '{role}' AND principal.rolconfig IS NULL
                             AND db.datname = current_database())
            """);
        Assert.True(Assert.IsType<bool>(await access.ExecuteScalarAsync(token)));
    }

    [Theory(Timeout = 60_000)]
    [InlineData(true)]
    [InlineData(false)]
    public async Task RetentionDropsOnlyItsOwnSubscriberAcrossDatabasesAndOverlappingSchemas(bool sameDatabase) {
        CancellationToken token = TestContext.Current.CancellationToken;
        (string direct, PostgresAddress address) = await cluster.Primary.DatabaseAsync(token);
        (string other, PostgresAddress neighbor) = sameDatabase ? (direct, address) : await cluster.Primary.DatabaseAsync(token);
        PostgresAddress owner = address with { DatabaseSchema = $"sales_{Guid.NewGuid():N}" };
        PostgresAddress foreign = neighbor with { DatabaseSchema = sameDatabase ? $"{owner.DatabaseSchema}_east" : owner.DatabaseSchema };

        async Task SubscribeAsync(PostgresAddress target) {
            await using Store store = await target.Open(PostgresServer.Now).RunAsync(token);
            _ = await store.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
            Source<ChangeNotice> feed = await store.Run(ChangeNotice.Follow("sync", ["edits"])).RunAsync(token);
            _ = await feed.ReduceIO(unit, static (_, _) => Reduced.DoneIO(unit)).RunAsync(token);
        }

        await using NpgsqlDataSource db = NpgsqlDataSource.Create(direct);
        await using NpgsqlCommand slots = db.CreateCommand("""
            SELECT array_agg(slot_name::text) FROM pg_replication_slots WHERE database IN (current_database(), @other)
            """);
        _ = slots.Parameters.AddWithValue("other", Assert.IsType<string>(new NpgsqlConnectionStringBuilder(other).Database));
        await SubscribeAsync(foreign);
        string retained = Assert.Single(Assert.IsType<string[]>(await slots.ExecuteScalarAsync(token)));
        await SubscribeAsync(owner);
        string[] subscribers = Assert.IsType<string[]>(await slots.ExecuteScalarAsync(token));
        Assert.Contains(retained, subscribers, StringComparer.Ordinal);
        _ = Assert.Single(subscribers, name => !string.Equals(name, retained, StringComparison.Ordinal));

        await using NpgsqlCommand inactive = db.CreateCommand("""
            SELECT count(*) = cardinality(@names) AND bool_and(NOT active AND inactive_since IS NOT NULL)
            FROM pg_replication_slots WHERE slot_name::text = ANY(@names)
            """);
        _ = inactive.Parameters.AddWithValue("names", subscribers);
        await WaitStrategy.WaitUntilAsync(async () => await inactive.ExecuteScalarAsync(token) is true,
            TimeSpan.FromMilliseconds(25), TimeSpan.FromSeconds(10), ct: token);

        await using Store managed = await owner.Open(PostgresServer.Now.Map(static at => at + NodaTime.Duration.FromDays(2))).RunAsync(token);
        _ = await managed.Run(Maintenance.Run(MaintenanceMode.Apply, new Retention(SilentSubscribers: NodaTime.Duration.FromDays(1)))).RunAsync(token);
        Assert.Equal([retained], Assert.IsType<string[]>(await slots.ExecuteScalarAsync(token)));
    }

    [Fact]
    public async Task InspectionReportsSlotExhaustionOnlyWhileTheLastSlotIsOccupied() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (string direct, PostgresAddress address) = await cluster.Primary.DatabaseAsync(token);
        await using Store store = await address.Open(PostgresServer.Now).RunAsync(token);
        _ = await store.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        await using NpgsqlConnection session = new(new NpgsqlConnectionStringBuilder(direct) { Pooling = false }.ConnectionString);
        await session.OpenAsync(token);
        await using NpgsqlCommand occupy = new("""
            SELECT pg_create_physical_replication_slot('capacity_' || n, false, true)
            FROM generate_series(1, (SELECT current_setting('max_replication_slots')::int - count(*) FROM pg_replication_slots)) AS n
            """, session);
        _ = await occupy.ExecuteNonQueryAsync(token);
        Operation<Seq<MaintenanceStep>> inspect = Maintenance.Run(MaintenanceMode.Inspect, new Retention());
        Seq<MaintenanceStep> full = await store.Run(inspect).RunAsync(token);
        MaintenanceStep.Finding warning = Assert.Single(full.OfType<MaintenanceStep.Finding>(), static item => item.Subject is "max_replication_slots");
        Assert.True(warning.Remedy.IsSome);
        await using NpgsqlCommand release = new("SELECT pg_drop_replication_slot('capacity_1')", session);
        _ = await release.ExecuteNonQueryAsync(token);
        Seq<MaintenanceStep> available = await store.Run(inspect).RunAsync(token);
        Assert.DoesNotContain(available.OfType<MaintenanceStep.Finding>(), item => string.Equals(item.Subject, warning.Subject, StringComparison.Ordinal));
    }

    [Fact]
    public async Task AFailedConcurrentIndexBuildIsRepairedEvenWithoutBloatStatistics() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (string direct, PostgresAddress address) = await cluster.Primary.DatabaseAsync(token, Readings([]));
        await using Store store = await address.Open(PostgresServer.Now).RunAsync(token);
        _ = await store.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        await using NpgsqlDataSource db = NpgsqlDataSource.Create(direct);
        await using NpgsqlCommand seed = db.CreateCommand("INSERT INTO readings VALUES (1, now(), 'north'), (2, now(), 'north')");
        _ = await seed.ExecuteNonQueryAsync(token);
        await using NpgsqlCommand build = db.CreateCommand("""CREATE UNIQUE INDEX CONCURRENTLY sensor_key ON readings ("Sensor")""");
        PostgresException duplicate = await Assert.ThrowsAsync<PostgresException>(() => build.ExecuteNonQueryAsync(token));
        Assert.Equal(PostgresErrorCodes.UniqueViolation, duplicate.SqlState);
        await using NpgsqlCommand resolve = db.CreateCommand("""UPDATE readings SET "Sensor" = 'south' WHERE "Id" = 2""");
        _ = await resolve.ExecuteNonQueryAsync(token);

        Seq<MaintenanceStep> steps = await store.Run(Maintenance.Run(MaintenanceMode.Apply, new Retention())).RunAsync(token);
        MaintenanceStep.Finding finding = Assert.Single(steps.OfType<MaintenanceStep.Finding>(), static item => item.Subject is "pgstattuple");
        Assert.True(finding.Remedy.IsSome);
        await using NpgsqlCommand repaired = db.CreateCommand("""
            SELECT indisvalid AND indisunique AND NOT EXISTS (SELECT FROM pg_extension WHERE extname = 'pgstattuple')
            FROM pg_index WHERE indexrelid = 'sensor_key'::regclass AND indrelid = 'readings'::regclass
            """);
        Assert.True(Assert.IsType<bool>(await repaired.ExecuteScalarAsync(token)));
    }

    [Fact]
    public async Task RotationMovesLateRowsOutOfOverflowAndRetainsExactlyTheWindowIncludingItsLowerBoundary() {
        CancellationToken token = TestContext.Current.CancellationToken;
        FakeClock clock = FakeClock.FromUtc(2026, 1, 1);
        StoreSchema schema = Readings([
            new SchemaSpec<Reading>.Partitioned(ColumnRef.Of((Reading row) => row.CapturedAt), PeriodUnits.Days, 2, 3),
            new SchemaSpec<Reading>.Index("by_sensor", IndexKind.BTree, [ColumnRef.Of((Reading row) => row.Sensor)]),
        ]);
        (string direct, PostgresAddress address) = await cluster.Primary.DatabaseAsync(token, schema);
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
        int[] remaining = Assert.IsType<int[]>(await overflow.ExecuteScalarAsync(token));
        Assert.Equal([14], remaining);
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
        (string direct, PostgresAddress address) = await cluster.Primary.DatabaseAsync(token, Readings([]));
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
        _ = await Expect.FailReasonAsync(split.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)), StorageReason.SchemaBlocked);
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
        (string direct, PostgresAddress address) = await cluster.Primary.DatabaseAsync(token);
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
        Assert.Equal(1, await lockRow.ExecuteScalarAsync(token));
        Seq<MaintenanceStep> changes = await store.Run(Maintenance.Run(MaintenanceMode.Apply, new Retention())).RunAsync(token);
        Assert.Equal(1L, Assert.Single(changes.OfType<MaintenanceStep.Removed>()).Count);
        await using NpgsqlCommand keys = db.CreateCommand("""SELECT array_agg("Key"::text ORDER BY "Key") FROM store.values""");
        Assert.Equal(["held", "live"], Assert.IsType<string[]>(await keys.ExecuteScalarAsync(token)));
        await held.RollbackAsync(token);
        _ = await store.Run(Maintenance.Run(MaintenanceMode.Apply, new Retention())).RunAsync(token);
        Assert.Equal(["live"], Assert.IsType<string[]>(await keys.ExecuteScalarAsync(token)));
    }
}
