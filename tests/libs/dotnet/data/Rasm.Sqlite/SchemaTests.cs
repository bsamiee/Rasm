using System.Linq.Expressions;
using LinqToDB;
using LinqToDB.Mapping;
using Microsoft.Data.Sqlite;
using NodaTime;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Rasm.Storage.Remote;
using Rasm.Storage.Tests.Contracts;
using Rasm.Testing;
using Xunit;

namespace Rasm.Sqlite.Tests;

// --- [FIXTURES] ------------------------------------------------------------------------

internal static class Databases {
    extension(Fixtures fixtures) {
        internal async ValueTask<FilePath> DatabaseAsync(string name) => FilePath.From(await fixtures.PathAsync(name)).ThrowIfFail();
        internal async ValueTask<StoreAddress> RemoteAsync(IO<Instant> now) => await Wire.ServeAsync(fixtures, new SqliteAddress(), now, RemoteCatalog.Empty);
    }

    extension(FilePath path) {
        internal SqliteConnection Connection(SqliteOpenMode mode = SqliteOpenMode.ReadWriteCreate)
            => new(new SqliteConnectionStringBuilder { DataSource = path.To(), Mode = mode, Pooling = false }.ConnectionString);
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class SchemaTests(Fixtures fixtures) {
    private sealed record Balance(int Id, Option<decimal> Price, ulong? Serial);
    private sealed record Charge(int Id, int InvoiceId);
    private sealed record Due(int Id, LocalDate Day);
    private sealed record Grant(int Id, Permission Mask, Option<Permission> Inherited);
    private sealed record Invoice(int Id, string Reference, decimal Amount);
    private sealed record Legacy(int Id, long Amount);
    private sealed record Payment(int Id, string Memo, decimal Amount);
    private sealed record Summary(int Id, decimal Amount);

    private enum Permission : ulong {
        High = 1UL << 63,
        All = ulong.MaxValue,
    }

    private static readonly StoreSchema s_invoices = Invoices();
    private static readonly StoreSchema s_payments = StoreSchema.Empty.Table("payments", static row => row.Id,
        retirements: [
            new Retirement<Payment>.RenamedTable("invoices"),
            new Retirement<Payment>.RenamedColumn(nameof(Invoice.Reference), ColumnRef.Of(static (Payment row) => row.Memo)),
        ]);

    private static StoreSchema Invoices(params Seq<SchemaSpec<Invoice>> rules) => StoreSchema.Empty.Table("invoices", static row => row.Id, rules);

    private async ValueTask<FilePath> SeedAsync<T>(StoreSchema schema, params Seq<T> rows) where T : class {
        FilePath path = await fixtures.DatabaseAsync("ledger.db");
        await using Store store = await new SqliteAddress(path, schema).Open(StoreTests.FixedTime).RunTestAsync();
        _ = await store.Run(Tables.Write(WriteMode.Insert, rows)).RunTestAsync();
        return path;
    }

    // --- [BACKUPS]

    [Fact]
    public async Task BackupIncludesCommittedWalPagesAndRemainsIndependentAfterTruncation() {
        CancellationToken token = TestContext.Current.CancellationToken;
        FilePath path = await fixtures.DatabaseAsync("live.db");
        FilePath snapshot = await fixtures.DatabaseAsync("copy.db");
        SqliteAddress database = new(path, s_invoices);
        await using (Store store = await database.Open(StoreTests.FixedTime).RunAsync(token)) {
            _ = await store.Run(Tables.Write<Invoice>(WriteMode.Insert, [new(1, "first", 9007199254740993.01m), new(2, "second", -0.01m)])).RunAsync(token);
            string wal = path.To() + "-wal";
            long length = new FileInfo(wal).Length;
            Assert.True(length > 0);
            (int log, int checkpointed) = await store.Run(SqliteAddress.Checkpoint(SqliteCheckpoint.Noop)).RunAsync(token);
            Assert.True(log > 0);
            Assert.InRange(checkpointed, 0, log);
            Assert.Equal(length, new FileInfo(wal).Length);
            _ = await store.Run(SqliteAddress.Backup(snapshot, TimeProvider.System)).RunAsync(token);
            _ = await store.Run(Tables.Delete(Filter.Of(static (Invoice row) => row.Id == 1))).RunAsync(token);
            _ = await store.Run(SqliteAddress.Checkpoint(SqliteCheckpoint.Truncate)).RunAsync(token);
            Assert.Equal(0, new FileInfo(wal).Length);
        }

        await using SqliteConnection copy = snapshot.Connection(SqliteOpenMode.ReadOnly);
        await copy.OpenAsync(token);
        await using SqliteCommand query = new("SELECT Id, Amount FROM invoices ORDER BY Id", copy);
        await using SqliteDataReader reader = await query.ExecuteReaderAsync(token);
        Assert.True(await reader.ReadAsync(token));
        Assert.Equal((1, 9007199254740993.01m), (reader.GetInt32(0), reader.GetDecimal(1)));
        Assert.True(await reader.ReadAsync(token));
        Assert.Equal((2, -0.01m), (reader.GetInt32(0), reader.GetDecimal(1)));
        Assert.False(await reader.ReadAsync(token));
        await using Store reopened = await database.Open(StoreTests.FixedTime).RunAsync(token);
        Assert.Equal(2, Assert.Single(await reopened.Run(Tables.Query(static db => db.GetTable<Invoice>().Select(static row => row.Id))).RunAsync(token)));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task BackupRefusesTheLiveDatabaseThroughEitherAFileOrDirectoryLink(bool fileLink) {
        FilePath path = await fixtures.DatabaseAsync("live.db");
        SqliteAddress database = new(path, s_invoices);
        await using (Store store = await database.Open(StoreTests.FixedTime).RunTestAsync()) {
            _ = await store.Run(Tables.Write<Invoice>(WriteMode.Insert, [new(1, "first", 5m)])).RunTestAsync();
            string link = await fixtures.PathAsync("linked");
            FilePath alias = FilePath.From(fileLink
                ? File.CreateSymbolicLink(link, path.To()).FullName
                : Path.Join(Directory.CreateSymbolicLink(link, path.Folder.To()).FullName, Path.GetFileName(path.To()))).ThrowIfFail();
            _ = await Expect.FailReasonAsync(store.Run(SqliteAddress.Backup(alias, TimeProvider.System)), StorageReason.Invalid);
            _ = await store.Run(Tables.Write<Invoice>(WriteMode.Insert, [new(2, "second", 7m)])).RunTestAsync();
        }

        await using Store reopened = await database.Open(StoreTests.FixedTime).RunTestAsync();
        Seq<Invoice> rows = await reopened.Run(Tables.Select(new RowQuery<Invoice>(Order: [RowSort.Asc(static (Invoice row) => row.Id)]))).RunTestAsync();
        Assert.Equal(Seq(new Invoice(1, "first", 5m), new Invoice(2, "second", 7m)), rows);
    }

    // --- [REBUILDS]

    [Fact]
    public async Task RebuildingAnAutoincrementTableNeverReissuesTheIdentifierOfADeletedRow() {
        FilePath path = await fixtures.DatabaseAsync("ledger.db");
        StoreSchema original = StoreSchema.Empty.Entity<Legacy>(static map => map
            .HasAttribute(new TableAttribute("invoices") { IsColumnAttributeRequired = false }).HasPrimaryKey(static row => row.Id).HasIdentity(static row => row.Id));
        await using (Store seed = await new SqliteAddress(path, original).Open(StoreTests.FixedTime).RunTestAsync()) {
            _ = await seed.Run(Tables.Write<Legacy>(WriteMode.Insert, [new(0, 5), new(0, 7)])).RunTestAsync();
            _ = await seed.Run(Tables.Delete(Filter.Of(static (Legacy row) => row.Id == 2))).RunTestAsync();
        }

        StoreSchema revised = StoreSchema.Empty.Entity(static map => map
            .HasAttribute(new TableAttribute("invoices") { IsColumnAttributeRequired = false }).HasPrimaryKey(static row => row.Id).HasIdentity(static row => row.Id),
            retirements: [new Retirement<Summary>.RetypedColumn(ColumnRef.Of(static (Summary row) => row.Amount))]);
        await using Store changed = await new SqliteAddress(path, revised).Open(StoreTests.FixedTime).RunTestAsync();
        Assert.Contains(await changed.Run(StoreSchema.Reconcile(SchemaMode.ApplyAllowRebuild)).RunTestAsync(), static step => step is SchemaStep.Rebuild);
        _ = await changed.Run(Tables.Write<Summary>(WriteMode.Insert, [new(0, 9m)])).RunTestAsync();
        Seq<Summary> rows = await changed.Run(Tables.Select(new RowQuery<Summary>(Order: [RowSort.Asc(static (Summary row) => row.Id)]))).RunTestAsync();
        Assert.Equal(Seq(new Summary(1, 5m), new Summary(3, 9m)), rows);
    }

    [Fact]
    public async Task RenamingTheTableAndOneColumnKeepsEachAmountAttachedToItsOriginalInvoice() {
        FilePath path = await SeedAsync(s_invoices, new Invoice(2, "debit", -0.01m), new Invoice(1, "credit", 0.19m));
        SqliteAddress database = new(path, s_payments);
        await using (Store changed = await database.Open(StoreTests.FixedTime).RunTestAsync())
            _ = await changed.Run(StoreSchema.Reconcile(SchemaMode.ApplyAllowRebuild)).RunTestAsync();

        await using Store reopened = await database.Open(StoreTests.FixedTime).RunTestAsync();
        Assert.Empty(await reopened.Run(StoreSchema.Reconcile(SchemaMode.PlanOnly)).RunTestAsync());
        Seq<Payment> rows = await reopened.Run(Tables.Select(new RowQuery<Payment>(Order: [RowSort.Asc(static (Payment row) => row.Id)]))).RunTestAsync();
        Assert.Equal(Seq(new Payment(1, "credit", 0.19m), new Payment(2, "debit", -0.01m)), rows);
    }

    [Theory]
    [InlineData("invoices", "CREATE TABLE payments AS SELECT Id, 'reserved' AS Memo FROM invoices", "payments", "SELECT Reference, Memo FROM invoices JOIN payments USING (Id)")]
    [InlineData("payments", "ALTER TABLE payments ADD COLUMN Memo TEXT NOT NULL DEFAULT 'reserved'", "payments.Memo", "SELECT Reference, Memo FROM payments")]
    public async Task AnOccupiedRenameTargetBlocksThePlanAndLeavesBothValuesIntact(string source, string collision, string hazard, string values) {
        CancellationToken token = TestContext.Current.CancellationToken;
        FilePath path = await SeedAsync(StoreSchema.Empty.Table(source, static (Invoice row) => row.Id), new Invoice(1, "credit", 0.19m));
        await using SqliteConnection db = path.Connection();
        await db.OpenAsync(token);
        await using SqliteCommand occupy = new(collision, db);
        _ = await occupy.ExecuteNonQueryAsync(token);
        await using (Store changed = await new SqliteAddress(path, s_payments).Open(StoreTests.FixedTime).RunAsync(token)) {
            Seq<SchemaStep> plan = await changed.Run(StoreSchema.Reconcile(SchemaMode.PlanOnly)).RunAsync(token);
            Assert.Contains(plan, step => step is SchemaStep.Hazard && string.Equals(step.ObjectName, hazard, StringComparison.Ordinal));
            Assert.All(plan, static step => Assert.IsType<SchemaStep.Hazard>(step));
            _ = await Expect.FailReasonAsync(changed.Run(StoreSchema.Reconcile(SchemaMode.ApplyAllowRebuild)), StorageReason.SchemaBlocked);
        }

        await using SqliteCommand query = new(values, db);
        await using SqliteDataReader reader = await query.ExecuteReaderAsync(token);
        Assert.True(await reader.ReadAsync(token));
        Assert.Equal(("credit", "reserved"), (reader.GetString(0), reader.GetString(1)));
        Assert.False(await reader.ReadAsync(token));
    }

    [Fact]
    public async Task EvenRebuildPermissionCannotRetireAnUndeclaredColumnOrApplyOtherPendingChanges() {
        CancellationToken token = TestContext.Current.CancellationToken;
        FilePath path = await SeedAsync(s_invoices, new Invoice(1, "unpaid", 50m));
        StoreSchema partial = StoreSchema.Empty.Table("invoices", static row => row.Id,
            [new SchemaSpec<Summary>.Index("by_amount", IndexKind.BTree, [ColumnRef.Of(static (Summary row) => row.Amount)])]);
        await using (Store changed = await new SqliteAddress(path, partial).Open(StoreTests.FixedTime).RunAsync(token)) {
            Seq<SchemaStep> plan = await changed.Run(StoreSchema.Reconcile(SchemaMode.PlanOnly)).RunAsync(token);
            Assert.Contains(plan, static step => step is SchemaStep.Hazard && step.ObjectName.EndsWith(nameof(Invoice.Reference), StringComparison.Ordinal));
            _ = await Expect.FailReasonAsync(changed.Run(StoreSchema.Reconcile(SchemaMode.ApplyAllowRebuild)), StorageReason.SchemaBlocked);
        }

        await using SqliteConnection db = path.Connection(SqliteOpenMode.ReadOnly);
        await db.OpenAsync(token);
        await using SqliteCommand query = new("SELECT Reference FROM invoices WHERE NOT EXISTS (SELECT 1 FROM sqlite_schema WHERE name = 'by_amount')", db);
        Assert.Equal("unpaid", await query.ExecuteScalarAsync(token));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task AnOrphanRollsBackTheRebuildAndTheSameMigrationCanProceedAfterRepair(bool rename) {
        CancellationToken token = TestContext.Current.CancellationToken;
        string source = rename ? "unbilled" : "charges";
        FilePath path = await SeedAsync(s_invoices.Table(source, static (Charge row) => row.Id), new Charge(1, 7));
        StoreSchema linked = s_invoices.Table("charges", static row => row.Id, [SchemaSpec.ForeignKey("billed", [
            (ColumnRef.Of(static (Charge row) => row.InvoiceId), ColumnRef.Of(static (Invoice row) => row.Id)),
        ])], rename ? [new Retirement<Charge>.RenamedTable(source)] : []);
        SqliteAddress database = new(path, linked);
        Operation<Seq<SchemaStep>> rebuild = StoreSchema.Reconcile(SchemaMode.ApplyAllowRebuild);
        await using Store repaired = await database.Open(StoreTests.FixedTime).RunAsync(token);
        _ = await Expect.FailReasonAsync(repaired.Run(rebuild), StorageReason.SchemaBlocked);

        await using (SqliteConnection db = path.Connection(SqliteOpenMode.ReadOnly)) {
            await db.OpenAsync(token);
            await using SqliteCommand query = new(rename
                ? "SELECT InvoiceId FROM unbilled WHERE NOT EXISTS (SELECT 1 FROM sqlite_schema WHERE name = 'charges')"
                : "SELECT InvoiceId FROM charges WHERE NOT EXISTS (SELECT 1 FROM pragma_foreign_key_list('charges'))", db);
            Assert.Equal(7L, await query.ExecuteScalarAsync(token));
        }

        _ = await repaired.Run(Tables.Write<Invoice>(WriteMode.Insert, [new(7, "restored", 1m)])).RunAsync(token);
        Seq<SchemaStep> applied = await repaired.Run(rebuild).RunAsync(token);
        Assert.Contains(applied, static step => step is SchemaStep.Rebuild);
        Assert.Equal(rename, applied.Exists(static step => step is SchemaStep.Alter { ObjectName: "charges" }));
        Assert.Empty(await repaired.Run(StoreSchema.Reconcile(SchemaMode.PlanOnly)).RunAsync(token));
        Assert.Equal(new Charge(1, 7), Assert.Single(await repaired.Run(Tables.Select<Charge>()).RunAsync(token)));
        _ = await Expect.FailReasonAsync(repaired.Run(Tables.Delete(Filter.Of(static (Invoice row) => row.Id == 7))), StorageReason.Invalid);
    }

    [Fact]
    public async Task AnExplicitRetypeRequiresRebuildPermissionAndPreservesValuesAndExternalObjects() {
        CancellationToken token = TestContext.Current.CancellationToken;
        StoreSchema original = StoreSchema.Empty.Table("invoices", static (Legacy row) => row.Id);
        FilePath path = await SeedAsync(original, new Legacy(1, long.MaxValue), new Legacy(2, long.MinValue));

        await using SqliteConnection external = path.Connection();
        await external.OpenAsync(token);
        await using SqliteCommand invoiceChanges = new(
            """
            CREATE TABLE invoice_changes (id INTEGER PRIMARY KEY);
            CREATE INDEX amount_lookup ON invoices(Amount);
            CREATE TRIGGER capture_invoice AFTER INSERT ON invoices
            BEGIN INSERT INTO invoice_changes(id) VALUES(new.Id); END;
            """,
            external);
        _ = await invoiceChanges.ExecuteNonQueryAsync(token);

        StoreSchema revised = StoreSchema.Empty.Table("invoices", static row => row.Id,
            retirements: [new Retirement<Summary>.RetypedColumn(ColumnRef.Of(static (Summary row) => row.Amount))]);
        SqliteAddress database = new(path, revised);
        await using (Store changed = await database.Open(StoreTests.FixedTime).RunAsync(token)) {
            _ = await Expect.FailReasonAsync(changed.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)), StorageReason.SchemaBlocked);
            Assert.Contains(await changed.Run(StoreSchema.Reconcile(SchemaMode.ApplyAllowRebuild)).RunAsync(token), static step => step is SchemaStep.Rebuild);
        }

        await using Store reopened = await database.Open(StoreTests.FixedTime).RunAsync(token);
        Seq<Summary> rows = await reopened.Run(Tables.Select<Summary>()).RunAsync(token);
        Assert.Equal([new Summary(1, long.MaxValue), new Summary(2, long.MinValue)], rows.AsEnumerable().OrderBy(static row => row.Id));
        Assert.Empty(await reopened.Run(StoreSchema.Reconcile(SchemaMode.PlanOnly)).RunAsync(token));

        _ = await reopened.Run(Tables.Write<Summary>(WriteMode.Insert, [new(3, 21.5m)])).RunAsync(token);
        invoiceChanges.CommandText = """
            SELECT invoices.Amount FROM invoices INDEXED BY amount_lookup
            JOIN invoice_changes ON invoice_changes.id = invoices.Id
            """;
        Assert.Equal("21.5", Assert.IsType<string>(await invoiceChanges.ExecuteScalarAsync(token)));
    }

    // --- [SCALARS]

    [Fact]
    public async Task TextBackedMoneyCannotBeComparedLexicographicallyInEitherRowsOrConstraints() {
        Filter<Invoice> expensive = Filter.Of(static (Invoice row) => row.Amount > 9m);
        await using Store store = await new SqliteAddress(Schema: s_invoices).Open(StoreTests.FixedTime).RunTestAsync();
        _ = Expect.FailedReason(store.Check(Tables.Select(new RowQuery<Invoice>(Where: expensive))), StorageReason.Unsupported);
        StoreSchema constrained = Invoices(new SchemaSpec<Invoice>.Check("minimum", expensive));
        _ = await Expect.FailReasonAsync(new SqliteAddress(Schema: constrained).Open(StoreTests.FixedTime), StorageReason.Unsupported);
    }

    [Theory]
    [InlineData(ExpressionType.LessThan)]
    [InlineData(ExpressionType.LessThanOrEqual)]
    [InlineData(ExpressionType.GreaterThanOrEqual)]
    [InlineData(ExpressionType.GreaterThan)]
    public async Task OptionalExactNumbersCannotBypassTheTextOrderingRefusal(ExpressionType relation) {
        StoreSchema schema = StoreSchema.Empty.Table("balances", static (Balance row) => row.Id);
        await using Store store = await new SqliteAddress(Schema: schema).Open(StoreTests.FixedTime).RunTestAsync();
        _ = Expect.FailedReason(store.Check(Tables.Select(new RowQuery<Balance>(Where: Against(static row => row.Price, Some(9m))))), StorageReason.Unsupported);
        _ = Expect.FailedReason(store.Check(Tables.Delete(Against(static row => row.Serial, ulong.MaxValue))), StorageReason.Unsupported);

        Filter<Balance> Against<TValue>(Expression<Func<Balance, TValue>> member, TValue value)
            => Filter.Of(Expression.Lambda<Func<Balance, bool>>(Expression.MakeBinary(relation, member.Body, Expression.Constant(value, typeof(TValue))), member.Parameters));
    }

    [Fact]
    public async Task UnsignedEnumOrdinalsRemainExactInConstraintsFiltersAndOptionalColumns() {
        CancellationToken token = TestContext.Current.CancellationToken;
        Filter<Grant> high = Filter.Of(static (Grant row) => row.Mask == Permission.High);
        StoreSchema schema = StoreSchema.Empty.Table("grants", static row => row.Id,
            [new SchemaSpec<Grant>.Check("allowed", high | Filter.Of(static (Grant row) => row.Mask == Permission.All))]);
        FilePath path = await fixtures.DatabaseAsync("permissions.db");
        await using Store store = await new SqliteAddress(path, schema).Open(StoreTests.FixedTime).RunAsync(token);
        Grant first = new(1, Permission.High, Some(Permission.All));
        Grant second = new(2, Permission.All, None);
        _ = await store.Run(Tables.Write(WriteMode.Insert, [first, second])).RunAsync(token);
        Assert.Equal(first, Assert.Single(await store.Run(Tables.Select(new RowQuery<Grant>(Where: high))).RunAsync(token)));
        Assert.Equal(first, Assert.Single(await store.Run(Tables.Select(new RowQuery<Grant>(
            Where: Filter.Of(static (Grant row) => row.Inherited == Some(Permission.All))))).RunAsync(token)));
        Assert.Equal(second, Assert.Single(await store.Run(Tables.Select(new RowQuery<Grant>(Where: Filter.Of(static (Grant row) => row.Inherited.IsNone)))).RunAsync(token)));

        await using SqliteConnection db = path.Connection(SqliteOpenMode.ReadOnly);
        await db.OpenAsync(token);
        await using SqliteCommand raw = new("SELECT Mask, Inherited FROM grants WHERE Id = 1", db);
        await using SqliteDataReader stored = await raw.ExecuteReaderAsync(token);
        Assert.True(await stored.ReadAsync(token));
        Assert.Equal("9223372036854775808", stored.GetValue(0));
        Assert.Equal("18446744073709551615", stored.GetValue(1));
    }

    [Fact]
    public async Task ADateInAnotherCalendarIsStoredAndFoundAsTheSamePhysicalDay() {
        LocalDate julian = new(1969, 12, 19, CalendarSystem.Julian);
        Filter<Due> epoch = Filter.Of((Due row) => row.Day == julian);
        StoreSchema schema = StoreSchema.Empty.Table("dues", static row => row.Id, [new SchemaSpec<Due>.Check("epoch", epoch)]);
        await using Store store = await new SqliteAddress(Schema: schema).Open(StoreTests.FixedTime).RunTestAsync();
        _ = await store.Run(Tables.Write<Due>(WriteMode.Insert, [new(1, julian)])).RunTestAsync();
        Due found = Assert.Single(await store.Run(Tables.Select(new RowQuery<Due>(Where: epoch))).RunTestAsync());
        Assert.Equal(new LocalDate(1970, 1, 1), found.Day);
    }

    // --- [FILTERS]

    [Fact]
    public async Task NegatingAnEmptySuffixRejectsEvenNonemptyText() {
        Filter<Invoice> suffix = Filter.Of(static (Invoice row) => row.Reference.EndsWith("", StringComparison.Ordinal));
        StoreSchema schema = Invoices(new SchemaSpec<Invoice>.Check("suffix", !suffix));
        await using Store store = await new SqliteAddress(Schema: schema).Open(StoreTests.FixedTime).RunTestAsync();
        _ = await Expect.FailReasonAsync(store.Run(Tables.Write<Invoice>(WriteMode.Insert, [new(1, "present", 5m)])), StorageReason.Invalid);
        Assert.Empty(await store.Run(Tables.Select<Invoice>()).RunTestAsync());
    }

    [Fact]
    public async Task APartialUniqueIndexTreatsQuotesAndWildcardsAsLiteralSuffixCharacters() {
        Filter<Invoice> selected = Filter.Of(static (Invoice row) => row.Reference.EndsWith("'%_", StringComparison.Ordinal));
        StoreSchema schema = Invoices(new SchemaSpec<Invoice>.Index("by_amount", IndexKind.Unique, [ColumnRef.Of(static (Invoice row) => row.Amount)], selected));
        await using Store store = await new SqliteAddress(Schema: schema).Open(StoreTests.FixedTime).RunTestAsync();
        _ = await store.Run(Tables.Write<Invoice>(WriteMode.Insert, [new(1, "A'xx", 5m), new(2, "B'%_x", 5m), new(3, "𐐀'%_", 5m)])).RunTestAsync();
        _ = await Expect.FailReasonAsync(store.Run(Tables.Write<Invoice>(WriteMode.Insert, [new(4, "C'%_", 5m)])), StorageReason.Taken);
        Assert.Equal(3, Assert.Single(await store.Run(Tables.Select(new RowQuery<Invoice>(Where: selected))).RunTestAsync()).Id);
    }
}
