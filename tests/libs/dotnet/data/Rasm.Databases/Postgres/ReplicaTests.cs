using System.Collections.Generic;
using System.Data;
using System.Globalization;
using LinqToDB.Mapping;
using Npgsql;
using NpgsqlTypes;
using Rasm.Databases.Postgres;
using Rasm.Storage.Records;
using Rasm.Testing;
using Xunit;

namespace Rasm.Databases.Tests.Postgres;

// --- [TESTS] ---------------------------------------------------------------------------

[Collection<PostgresFixture>]
public sealed class ReplicaTests(PostgresCluster cluster) {
    private sealed record Balance(int Id, long Amount);

    private static readonly StoreSchema s_schema = StoreSchema.Empty.Entity<Balance>(static map => map
        .HasAttribute(new TableAttribute("balances") { IsColumnAttributeRequired = false }).HasPrimaryKey(static row => row.Id));

    private static readonly Operation<Seq<bool>> s_onStandby = Tables.Query(static db =>
        LinqToDB.DataExtensions.FromSql<bool>(db, """SELECT pg_is_in_recovery() AS "Value" """));

    [Fact(Timeout = 60_000)]
    public async Task ABorrowedMultiHostSourceRoutesSerializableReadsToPrimaryEvenWithTheStandbyFirst() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (string direct, PostgresAddress address) = await cluster.ReplicatedAsync(token);
        NpgsqlConnectionStringBuilder primary = new() { ConnectionString = direct };
        NpgsqlConnectionStringBuilder replica = new() { ConnectionString = cluster.Standby };
        primary.Host = string.Create(CultureInfo.InvariantCulture, $"{replica.Host}:{replica.Port},{primary.Host}:{primary.Port}");
        await using NpgsqlMultiHostDataSource source = new NpgsqlDataSourceBuilder(primary.ConnectionString).BuildMultiHost();
        await using (Store store = await (address with { Connections = new PostgresConnections(source) }).Open(PostgresServer.Now).RunAsync(token)) {
            Assert.True(Assert.Single(await store.Run(s_onStandby).RunAsync(token)));
            Assert.False(Assert.Single(await store.Run(s_onStandby.In(new Scope.ReadTransaction(IsolationLevel.Serializable))).RunAsync(token)));
        }

        await using NpgsqlConnection borrowed = await source.OpenConnectionAsync(token);
        Assert.Equal(ConnectionState.Open, borrowed.State);
    }

    [Fact(Timeout = 60_000)]
    public async Task ReconciliationAloneFencesReplicaReadsUntilTheNewSchemaHasReplayed() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (string direct, PostgresAddress address) = await cluster.ReplicatedAsync(token, s_schema);
        await using NpgsqlDataSource primary = NpgsqlDataSource.Create(direct);
        await using NpgsqlDataSource standby = NpgsqlDataSource.Create(cluster.Standby);
        await using Store store = await (address with {
            Limits = new PostgresLimits { Statement = NodaTime.Duration.FromMilliseconds(500) },
        }).Open(PostgresServer.Now).RunAsync(token);
        _ = await PostgresCluster.WithPausedReplayAsync(standby, async () => {
            _ = await store.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
            return await Expect.FailReasonAsync(store.Run(Tables.Select<Balance>()), StorageReason.Unavailable);
        }, token);

        _ = await store.Run(Tables.Write(WriteMode.Insert, Seq(new Balance(1, 25)))).RunAsync(token);
        Assert.True(Assert.Single(await store.Run(s_onStandby).RunAsync(token)));
        Balance saved = Assert.Single(await store.Run(Tables.Select<Balance>()).RunAsync(token));
        await using NpgsqlCommand amount = primary.CreateCommand("SELECT \"Amount\" FROM balances");
        Assert.Equal(Assert.IsType<long>(await amount.ExecuteScalarAsync(token)), saved.Amount);
    }

    [Fact(Timeout = 60_000)]
    public async Task AnExplicitWalFenceUsesThePrimaryPositionAndRequiresStandbyReplay() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (string direct, PostgresAddress address) = await cluster.ReplicatedAsync(token);
        await using NpgsqlDataSource primary = NpgsqlDataSource.Create(direct);
        await using NpgsqlDataSource standby = NpgsqlDataSource.Create(cluster.Standby);
        await using NpgsqlCommand position = primary.CreateCommand("SELECT pg_current_wal_insert_lsn()");
        string read = new NpgsqlConnectionStringBuilder(cluster.Standby) {
            Database = new NpgsqlConnectionStringBuilder(direct).Database,
            CommandTimeout = 1,
        }.ConnectionString;
        await using Store store = await (address with {
            Connections = address.Connections with { Read = Some<PostgresSource>(read) },
        }).Open(PostgresServer.Now).RunAsync(token);
        await using NpgsqlCommand write = primary.CreateCommand("CREATE TABLE barrier (id integer)");
        NpgsqlLogSequenceNumber fence = await PostgresCluster.WithPausedReplayAsync(standby, async () => {
            _ = await write.ExecuteNonQueryAsync(token);
            NpgsqlLogSequenceNumber lower = Assert.IsType<NpgsqlLogSequenceNumber>(await position.ExecuteScalarAsync(token));
            NpgsqlLogSequenceNumber held = await store.Run(PostgresAddress.CurrentLsn()).RunAsync(token);
            NpgsqlLogSequenceNumber upper = Assert.IsType<NpgsqlLogSequenceNumber>(await position.ExecuteScalarAsync(token));
            Assert.InRange(held, lower, upper, Comparer<NpgsqlLogSequenceNumber>.Default);
            _ = Expect.FailedReason(store.Check(PostgresAddress.WaitForLsn(held, NodaTime.Duration.FromTicks(9_999))), StorageReason.Invalid);
            _ = Expect.FailedReason(store.Check(PostgresAddress.WaitForLsn(held, NodaTime.Duration.FromMilliseconds(int.MaxValue + 1L))), StorageReason.Invalid);
            Fault<StorageReason> failure = await Expect.FailReasonAsync(
                store.Run(PostgresAddress.WaitForLsn(held, NodaTime.Duration.FromSeconds(2))), StorageReason.Unavailable);
            (NpgsqlLogSequenceNumber target, object? status) = Assert.IsType<(NpgsqlLogSequenceNumber, object?)>(failure.Subject);
            Assert.Equal(held, target);
            Assert.Equal("timeout", Assert.IsType<string>(status));
            return held;
        }, token);

        _ = await store.Run(PostgresAddress.WaitForLsn(fence, NodaTime.Duration.FromSeconds(10))).RunAsync(token);
        await using NpgsqlCommand replayed = standby.CreateCommand("SELECT pg_last_wal_replay_lsn()");
        Assert.True(Assert.IsType<NpgsqlLogSequenceNumber>(await replayed.ExecuteScalarAsync(token)) >= fence);
    }

    [Fact]
    public async Task ATransactionPoolerCannotOwnTheSessionLockForSchemaChanges() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (string direct, PostgresAddress address) = await cluster.Primary.DatabaseAsync(token, s_schema);
        PostgresSource pool = Assert.Single(cluster.Routes(direct).Pooled.ToSeq());
        await using Store store = await (address with { Connections = new PostgresConnections(pool) }).Open(PostgresServer.Now).RunAsync(token);
        _ = await Expect.FailReasonAsync(store.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)), StorageReason.Unsupported);
        await using NpgsqlDataSource db = NpgsqlDataSource.Create(direct);
        await using NpgsqlCommand created = db.CreateCommand("SELECT to_regclass('public.balances') IS NOT NULL");
        Assert.False(Assert.IsType<bool>(await created.ExecuteScalarAsync(token)));
    }

    [Fact]
    public async Task AnOpenSnapshotBlocksConcurrentRepackingWithoutChangingTheHeap() {
        CancellationToken token = TestContext.Current.CancellationToken;
        (string direct, PostgresAddress address) = await cluster.Primary.DatabaseAsync(token, s_schema);
        await using Store store = await address.Open(PostgresServer.Now).RunAsync(token);
        _ = await store.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)).RunAsync(token);
        await using NpgsqlDataSource db = NpgsqlDataSource.Create(direct);
        await using NpgsqlConnection open = await db.OpenConnectionAsync(token);
        await using NpgsqlTransaction held = await open.BeginTransactionAsync(IsolationLevel.RepeatableRead, token);
        await using NpgsqlCommand snapshot = new("SELECT pg_relation_filenode('balances')", open, held);
        uint before = Assert.IsType<uint>(await snapshot.ExecuteScalarAsync(token));
        _ = await Expect.FailReasonAsync(store.Run(PostgresAddress.Repack<Balance>(RepackMode.Concurrent)), StorageReason.Unavailable);
        await using NpgsqlCommand current = db.CreateCommand("SELECT pg_relation_filenode('balances')");
        Assert.Equal(before, await current.ExecuteScalarAsync(token));
    }
}
