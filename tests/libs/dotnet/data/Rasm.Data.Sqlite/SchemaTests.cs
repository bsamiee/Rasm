using LinqToDB.Mapping;
using Microsoft.Data.Sqlite;
using NodaTime;
using Rasm.Data.Files;
using Rasm.Data.Records;
using Rasm.Testing;
using Xunit;

namespace Rasm.Data.Sqlite.Tests;

public sealed class SchemaTests(Fixtures fixtures) {
    public sealed record Invoice(int Id, string Reference, decimal Amount);
    public sealed record Summary(int Id, decimal Amount);
    public sealed record Legacy(int Id, long Amount);

    private static readonly IO<Instant> s_now = IO.pure(Instant.FromUnixTimeSeconds(1));
    private static readonly StoreSchema s_invoices = StoreSchema.Empty.Entity<Invoice>(static map => map
        .HasAttribute(new TableAttribute("invoices") { IsColumnAttributeRequired = false }).HasPrimaryKey(static row => row.Id));

    [Fact]
    public async Task BackupIncludesCommittedWalPagesAndRemainsIndependentAfterTruncation() {
        CancellationToken token = TestContext.Current.CancellationToken;
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        FilePath path = FilePath.From(Path.Join(folder.FullName, "live.db")).ThrowIfFail();
        FilePath snapshot = FilePath.From(Path.Join(folder.FullName, "copy.db")).ThrowIfFail();
        SqliteAddress database = new(path, s_invoices);
        await using (Store store = await database.Open(s_now).RunAsync(token)) {
            _ = await store.Run(Tables.Write<Invoice>(WriteMode.Insert, [new(1, "first", 9007199254740993.01m), new(2, "second", -0.01m)])).RunAsync(token);
            _ = await store.Run(SqliteAddress.Backup(snapshot)).RunAsync(token);
            _ = await store.Run(Tables.Delete(Filter.Compare(static (Invoice row) => row.Id, 1))).RunAsync(token);
            _ = await store.Run(SqliteAddress.Checkpoint(SqliteCheckpoint.Truncate)).RunAsync(token);
            Assert.Equal(0, new FileInfo(path.To() + "-wal").Length);
        }

        await using SqliteConnection copy = new(new SqliteConnectionStringBuilder { DataSource = snapshot.To(), Mode = SqliteOpenMode.ReadOnly, Pooling = false }.ConnectionString);
        await copy.OpenAsync(token);
        await using SqliteCommand query = new("SELECT Amount FROM invoices ORDER BY Id", copy);
        await using SqliteDataReader reader = await query.ExecuteReaderAsync(token);
        Assert.True(await reader.ReadAsync(token));
        decimal first = reader.GetDecimal(0);
        Assert.True(await reader.ReadAsync(token));
        Assert.Equal(9007199254740993m, first + reader.GetDecimal(0));
        Assert.False(await reader.ReadAsync(token));
        await using Store reopened = await database.Open(s_now).RunAsync(token);
        Assert.Equal(2, Assert.Single(await reopened.Run(Tables.Select<Invoice>()).RunAsync(token)).Id);
    }

    [Fact]
    public async Task EvenRebuildPermissionCannotRetireAnUndeclaredColumnOrApplyOtherPendingChanges() {
        CancellationToken token = TestContext.Current.CancellationToken;
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        FilePath path = FilePath.From(Path.Join(folder.FullName, "ledger.db")).ThrowIfFail();
        await using (Store seed = await new SqliteAddress(path, s_invoices).Open(s_now).RunAsync(token)) {
            _ = await seed.Run(Tables.Write<Invoice>(WriteMode.Insert, [new(1, "unpaid", 50m)])).RunAsync(token);
        }
        StoreSchema partial = StoreSchema.Empty.Entity<Summary>(static map => map
            .HasAttribute(new TableAttribute("invoices") { IsColumnAttributeRequired = false }).HasPrimaryKey(static row => row.Id),
            [new SchemaSpec<Summary>.Index("by_amount", IndexKind.BTree, [ColumnRef.Of(static (Summary row) => row.Amount)])]);
        await using (Store changed = await new SqliteAddress(path, partial).Open(s_now).RunAsync(token)) {
            Seq<SchemaStep> plan = await changed.Run(StoreSchema.Reconcile(SchemaMode.PlanOnly)).RunAsync(token);
            Assert.Contains(plan, static step => step is SchemaStep.Hazard && step.ObjectName.EndsWith(nameof(Invoice.Reference), StringComparison.Ordinal));
            _ = await Expect.FailReasonAsync(changed.Run(StoreSchema.Reconcile(SchemaMode.ApplyAllowRebuild)), DataReason.SchemaBlocked);
        }

        await using SqliteConnection db = new(new SqliteConnectionStringBuilder { DataSource = path.To(), Mode = SqliteOpenMode.ReadOnly, Pooling = false }.ConnectionString);
        await db.OpenAsync(token);
        await using SqliteCommand query = new("SELECT Reference FROM invoices WHERE NOT EXISTS (SELECT 1 FROM sqlite_schema WHERE name = 'by_amount')", db);
        Assert.Equal("unpaid", await query.ExecuteScalarAsync(token));
    }

    [Fact]
    public async Task AnExplicitRetypeRequiresRebuildPermissionAndConvergesWithoutRounding() {
        CancellationToken token = TestContext.Current.CancellationToken;
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        FilePath path = FilePath.From(Path.Join(folder.FullName, "ledger.db")).ThrowIfFail();
        StoreSchema original = StoreSchema.Empty.Entity<Legacy>(static map => map
            .HasAttribute(new TableAttribute("invoices") { IsColumnAttributeRequired = false }).HasPrimaryKey(static row => row.Id));
        await using (Store seed = await new SqliteAddress(path, original).Open(s_now).RunAsync(token)) {
            _ = await seed.Run(Tables.Write<Legacy>(WriteMode.Insert, [new(1, long.MaxValue), new(2, long.MinValue)])).RunAsync(token);
        }

        StoreSchema revised = StoreSchema.Empty.Entity<Summary>(static map => map
            .HasAttribute(new TableAttribute("invoices") { IsColumnAttributeRequired = false }).HasPrimaryKey(static row => row.Id),
            retirements: [new Retirement<Summary>.RetypedColumn(ColumnRef.Of(static (Summary row) => row.Amount))]);
        SqliteAddress database = new(path, revised);
        await using (Store changed = await database.Open(s_now).RunAsync(token)) {
            _ = await Expect.FailReasonAsync(changed.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)), DataReason.SchemaBlocked);
            Assert.Contains(await changed.Run(StoreSchema.Reconcile(SchemaMode.ApplyAllowRebuild)).RunAsync(token), static step => step is SchemaStep.Rebuild);
        }
        await using Store reopened = await database.Open(s_now).RunAsync(token);
        Seq<Summary> rows = await reopened.Run(Tables.Select<Summary>()).RunAsync(token);
        Assert.Equal(new[] { (decimal)long.MinValue, long.MaxValue }, rows.Map(static row => row.Amount).Order().ToArray());
        Assert.Empty(await reopened.Run(StoreSchema.Reconcile(SchemaMode.PlanOnly)).RunAsync(token));
    }

    [Fact]
    public async Task TextBackedMoneyCannotBeComparedLexicographicallyInEitherRowsOrConstraints() {
        CancellationToken token = TestContext.Current.CancellationToken;
        Filter<Invoice> expensive = Filter.Compare(static (Invoice row) => row.Amount, 9m, CompareOp.Gt);
        await using Store store = await new SqliteAddress(Schema: s_invoices).Open(s_now).RunAsync(token);
        _ = Expect.FailedReason(store.Check(Tables.Select<Invoice>(expensive)), DataReason.Unsupported);
        StoreSchema constrained = StoreSchema.Empty.Entity<Invoice>(static map => map
            .HasAttribute(new TableAttribute("invoices") { IsColumnAttributeRequired = false }).HasPrimaryKey(static row => row.Id),
            [new SchemaSpec<Invoice>.Check("minimum", expensive)]);
        _ = await Expect.FailReasonAsync(new SqliteAddress(Schema: constrained).Open(s_now), DataReason.Unsupported);
    }

    [Fact]
    public async Task APartialUniqueIndexTreatsQuotesAndWildcardsAsLiteralSuffixCharacters() {
        CancellationToken token = TestContext.Current.CancellationToken;
        Filter<Invoice> selected = Filter.Compare(static (Invoice row) => row.Reference, "'%_", CompareOp.EndsWith);
        StoreSchema schema = StoreSchema.Empty.Entity<Invoice>(static map => map
            .HasAttribute(new TableAttribute("invoices") { IsColumnAttributeRequired = false }).HasPrimaryKey(static row => row.Id),
            [new SchemaSpec<Invoice>.Index("by_amount", IndexKind.Unique, [ColumnRef.Of(static (Invoice row) => row.Amount)], selected)]);
        await using Store store = await new SqliteAddress(Schema: schema).Open(s_now).RunAsync(token);
        _ = await store.Run(Tables.Write<Invoice>(WriteMode.Insert, [new(1, "A'xx", 5m), new(2, "B'%_x", 5m), new(3, "𐐀'%_", 5m)])).RunAsync(token);
        _ = await Expect.FailReasonAsync(store.Run(Tables.Write<Invoice>(WriteMode.Insert, [new(4, "C'%_", 5m)])), DataReason.Taken);
        Assert.Equal(3, Assert.Single(await store.Run(Tables.Select<Invoice>(selected)).RunAsync(token)).Id);
    }
}
