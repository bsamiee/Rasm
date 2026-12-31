using System.Linq.Expressions;
using LinqToDB;
using LinqToDB.Mapping;
using Microsoft.Data.Sqlite;
using NodaTime;
using Rasm.Storage.Files;
using Rasm.Storage.Records;
using Rasm.Testing;
using Xunit;

namespace Rasm.Sqlite.Tests;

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

    private static readonly IO<Instant> s_now = IO.pure(Instant.FromUnixTimeSeconds(1));

    private static readonly StoreSchema s_invoices = StoreSchema.Empty.Entity<Invoice>(static map => map
        .HasAttribute(new TableAttribute("invoices") { IsColumnAttributeRequired = false }).HasPrimaryKey(static row => row.Id));

    // --- [BACKUPS]

    [Fact]
    public async Task BackupIncludesCommittedWalPagesAndRemainsIndependentAfterTruncation() {
        CancellationToken token = TestContext.Current.CancellationToken;
        FilePath path = FilePath.From(await fixtures.PathAsync("live.db")).ThrowIfFail();
        FilePath snapshot = FilePath.From(await fixtures.PathAsync("copy.db")).ThrowIfFail();
        SqliteAddress database = new(path, s_invoices);
        await using (Store store = await database.Open(s_now).RunAsync(token)) {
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

        await using SqliteConnection copy = new(new SqliteConnectionStringBuilder { DataSource = snapshot.To(), Mode = SqliteOpenMode.ReadOnly, Pooling = false }.ConnectionString);
        await copy.OpenAsync(token);
        await using SqliteCommand query = new("SELECT Id, Amount FROM invoices ORDER BY Id", copy);
        await using SqliteDataReader reader = await query.ExecuteReaderAsync(token);
        Assert.True(await reader.ReadAsync(token));
        Assert.Equal((1, 9007199254740993.01m), (reader.GetInt32(0), reader.GetDecimal(1)));
        Assert.True(await reader.ReadAsync(token));
        Assert.Equal((2, -0.01m), (reader.GetInt32(0), reader.GetDecimal(1)));
        Assert.False(await reader.ReadAsync(token));
        await using Store reopened = await database.Open(s_now).RunAsync(token);
        Assert.Equal(2, Assert.Single(await reopened.Run(Tables.Query(static db => db.GetTable<Invoice>().Select(static row => row.Id))).RunAsync(token)));
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task BackupRefusesTheLiveDatabaseThroughEitherAFileOrDirectoryLink(bool fileLink) {
        CancellationToken token = TestContext.Current.CancellationToken;
        FilePath path = FilePath.From(await fixtures.PathAsync("live.db")).ThrowIfFail();
        SqliteAddress database = new(path, s_invoices);
        await using (Store store = await database.Open(s_now).RunAsync(token)) {
            _ = await store.Run(Tables.Write<Invoice>(WriteMode.Insert, [new(1, "first", 5m)])).RunAsync(token);
            string link = await fixtures.PathAsync("linked");
            FilePath alias = FilePath.From(fileLink
                ? File.CreateSymbolicLink(link, path.To()).FullName
                : Path.Join(Directory.CreateSymbolicLink(link, path.Folder.To()).FullName, Path.GetFileName(path.To()))).ThrowIfFail();
            _ = await Expect.FailReasonAsync(store.Run(SqliteAddress.Backup(alias, TimeProvider.System)), StorageReason.Invalid);
            _ = await store.Run(Tables.Write<Invoice>(WriteMode.Insert, [new(2, "second", 7m)])).RunAsync(token);
        }

        await using Store reopened = await database.Open(s_now).RunAsync(token);
        Seq<Invoice> rows = await reopened.Run(Tables.Select(new RowQuery<Invoice>(Order: [RowSort.Asc(static (Invoice row) => row.Id)]))).RunAsync(token);
        Assert.Equal(Seq(new Invoice(1, "first", 5m), new Invoice(2, "second", 7m)), rows);
    }

    // --- [REBUILDS]

    [Fact]
    public async Task RebuildingAnAutoincrementTableNeverReissuesTheIdentifierOfADeletedRow() {
        CancellationToken token = TestContext.Current.CancellationToken;
        FilePath path = FilePath.From(await fixtures.PathAsync("ledger.db")).ThrowIfFail();
        StoreSchema original = StoreSchema.Empty.Entity<Legacy>(static map => map
            .HasAttribute(new TableAttribute("invoices") { IsColumnAttributeRequired = false }).HasPrimaryKey(static row => row.Id).HasIdentity(static row => row.Id));
        await using (Store seed = await new SqliteAddress(path, original).Open(s_now).RunAsync(token)) {
            _ = await seed.Run(Tables.Write<Legacy>(WriteMode.Insert, [new(0, 5), new(0, 7)])).RunAsync(token);
            _ = await seed.Run(Tables.Delete(Filter.Of(static (Legacy row) => row.Id == 2))).RunAsync(token);
        }

        StoreSchema revised = StoreSchema.Empty.Entity(static map => map
            .HasAttribute(new TableAttribute("invoices") { IsColumnAttributeRequired = false }).HasPrimaryKey(static row => row.Id).HasIdentity(static row => row.Id),
            retirements: [new Retirement<Summary>.RetypedColumn(ColumnRef.Of(static (Summary row) => row.Amount))]);
        await using Store changed = await new SqliteAddress(path, revised).Open(s_now).RunAsync(token);
        Assert.Contains(await changed.Run(StoreSchema.Reconcile(SchemaMode.ApplyAllowRebuild)).RunAsync(token), static step => step is SchemaStep.Rebuild);
        _ = await changed.Run(Tables.Write<Summary>(WriteMode.Insert, [new(0, 9m)])).RunAsync(token);
        Seq<Summary> rows = await changed.Run(Tables.Select(new RowQuery<Summary>(Order: [RowSort.Asc(static (Summary row) => row.Id)]))).RunAsync(token);
        Assert.Equal(Seq(new Summary(1, 5m), new Summary(3, 9m)), rows);
    }

    [Fact]
    public async Task RenamingTheTableAndOneColumnKeepsEachAmountAttachedToItsOriginalInvoice() {
        CancellationToken token = TestContext.Current.CancellationToken;
        FilePath path = FilePath.From(await fixtures.PathAsync("ledger.db")).ThrowIfFail();
        await using (Store store = await new SqliteAddress(path, s_invoices).Open(s_now).RunAsync(token))
            _ = await store.Run(Tables.Write<Invoice>(WriteMode.Insert, [new(2, "debit", -0.01m), new(1, "credit", 0.19m)])).RunAsync(token);

        StoreSchema renamed = StoreSchema.Empty.Entity(static map => map
            .HasAttribute(new TableAttribute("payments") { IsColumnAttributeRequired = false }).HasPrimaryKey(static row => row.Id),
            retirements: [
                new Retirement<Payment>.RenamedTable("invoices"),
                new Retirement<Payment>.RenamedColumn(nameof(Invoice.Reference), ColumnRef.Of(static (Payment row) => row.Memo)),
            ]);
        SqliteAddress database = new(path, renamed);
        await using (Store changed = await database.Open(s_now).RunAsync(token))
            _ = await changed.Run(StoreSchema.Reconcile(SchemaMode.ApplyAllowRebuild)).RunAsync(token);

        await using Store reopened = await database.Open(s_now).RunAsync(token);
        Assert.Empty(await reopened.Run(StoreSchema.Reconcile(SchemaMode.PlanOnly)).RunAsync(token));
        Seq<Payment> rows = await reopened.Run(Tables.Select(new RowQuery<Payment>(Order: [RowSort.Asc(static (Payment row) => row.Id)]))).RunAsync(token);
        Assert.Equal(Seq(new Payment(1, "credit", 0.19m), new Payment(2, "debit", -0.01m)), rows);
    }

    [Fact]
    public async Task EvenRebuildPermissionCannotRetireAnUndeclaredColumnOrApplyOtherPendingChanges() {
        CancellationToken token = TestContext.Current.CancellationToken;
        FilePath path = FilePath.From(await fixtures.PathAsync("ledger.db")).ThrowIfFail();
        await using (Store seed = await new SqliteAddress(path, s_invoices).Open(s_now).RunAsync(token))
            _ = await seed.Run(Tables.Write<Invoice>(WriteMode.Insert, [new(1, "unpaid", 50m)])).RunAsync(token);

        StoreSchema partial = StoreSchema.Empty.Entity(static map => map
            .HasAttribute(new TableAttribute("invoices") { IsColumnAttributeRequired = false }).HasPrimaryKey(static row => row.Id),
            [new SchemaSpec<Summary>.Index("by_amount", IndexKind.BTree, [ColumnRef.Of(static (Summary row) => row.Amount)])]);
        await using (Store changed = await new SqliteAddress(path, partial).Open(s_now).RunAsync(token)) {
            Seq<SchemaStep> plan = await changed.Run(StoreSchema.Reconcile(SchemaMode.PlanOnly)).RunAsync(token);
            Assert.Contains(plan, static step => step is SchemaStep.Hazard && step.ObjectName.EndsWith(nameof(Invoice.Reference), StringComparison.Ordinal));
            _ = await Expect.FailReasonAsync(changed.Run(StoreSchema.Reconcile(SchemaMode.ApplyAllowRebuild)), StorageReason.SchemaBlocked);
        }

        await using SqliteConnection db = new(new SqliteConnectionStringBuilder { DataSource = path.To(), Mode = SqliteOpenMode.ReadOnly, Pooling = false }.ConnectionString);
        await db.OpenAsync(token);
        await using SqliteCommand query = new("SELECT Reference FROM invoices WHERE NOT EXISTS (SELECT 1 FROM sqlite_schema WHERE name = 'by_amount')", db);
        Assert.Equal("unpaid", await query.ExecuteScalarAsync(token));
    }

    [Fact]
    public async Task AnOrphanRollsBackTheRebuildAndTheSameMigrationCanProceedAfterRepair() {
        CancellationToken token = TestContext.Current.CancellationToken;
        FilePath path = FilePath.From(await fixtures.PathAsync("billing.db")).ThrowIfFail();
        static StoreSchema Billing(params Seq<SchemaSpec<Charge>> rules)
            => s_invoices.Entity(static map => map
                .HasAttribute(new TableAttribute("charges") { IsColumnAttributeRequired = false }).HasPrimaryKey(static row => row.Id), rules);
        await using (Store original = await new SqliteAddress(path, Billing()).Open(s_now).RunAsync(token))
            _ = await original.Run(Tables.Write<Charge>(WriteMode.Insert, [new(1, 7)])).RunAsync(token);

        StoreSchema linked = Billing(SchemaSpec.ForeignKey("billed", [
            (ColumnRef.Of(static (Charge row) => row.InvoiceId), ColumnRef.Of(static (Invoice row) => row.Id)),
        ]));
        SqliteAddress database = new(path, linked);
        Operation<Seq<SchemaStep>> rebuild = StoreSchema.Reconcile(SchemaMode.ApplyAllowRebuild);
        await using Store repaired = await database.Open(s_now).RunAsync(token);
        _ = await Expect.FailReasonAsync(repaired.Run(rebuild), StorageReason.SchemaBlocked);

        await using (SqliteConnection db = new(new SqliteConnectionStringBuilder { DataSource = path.To(), Mode = SqliteOpenMode.ReadOnly, Pooling = false }.ConnectionString)) {
            await db.OpenAsync(token);
            await using SqliteCommand query = new("SELECT InvoiceId FROM charges WHERE NOT EXISTS (SELECT 1 FROM pragma_foreign_key_list('charges'))", db);
            Assert.Equal(7L, await query.ExecuteScalarAsync(token));
        }

        _ = await repaired.Run(Tables.Write<Invoice>(WriteMode.Insert, [new(7, "restored", 1m)])).RunAsync(token);
        Assert.Contains(await repaired.Run(rebuild).RunAsync(token), static step => step is SchemaStep.Rebuild);
        _ = await Expect.FailReasonAsync(repaired.Run(Tables.Delete(Filter.Of(static (Invoice row) => row.Id == 7))), StorageReason.Invalid);
    }

    [Fact]
    public async Task AnExplicitRetypeRequiresRebuildPermissionAndPreservesValuesAndExternalObjects() {
        CancellationToken token = TestContext.Current.CancellationToken;
        FilePath path = FilePath.From(await fixtures.PathAsync("ledger.db")).ThrowIfFail();
        StoreSchema original = StoreSchema.Empty.Entity<Legacy>(static map => map
            .HasAttribute(new TableAttribute("invoices") { IsColumnAttributeRequired = false }).HasPrimaryKey(static row => row.Id));
        await using (Store seed = await new SqliteAddress(path, original).Open(s_now).RunAsync(token))
            _ = await seed.Run(Tables.Write<Legacy>(WriteMode.Insert, [new(1, long.MaxValue), new(2, long.MinValue)])).RunAsync(token);

        await using SqliteConnection external = new(new SqliteConnectionStringBuilder { DataSource = path.To(), Pooling = false }.ConnectionString);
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

        StoreSchema revised = StoreSchema.Empty.Entity(static map => map
            .HasAttribute(new TableAttribute("invoices") { IsColumnAttributeRequired = false }).HasPrimaryKey(static row => row.Id),
            retirements: [new Retirement<Summary>.RetypedColumn(ColumnRef.Of(static (Summary row) => row.Amount))]);
        SqliteAddress database = new(path, revised);
        await using (Store changed = await database.Open(s_now).RunAsync(token)) {
            _ = await Expect.FailReasonAsync(changed.Run(StoreSchema.Reconcile(SchemaMode.ApplySafe)), StorageReason.SchemaBlocked);
            Assert.Contains(await changed.Run(StoreSchema.Reconcile(SchemaMode.ApplyAllowRebuild)).RunAsync(token), static step => step is SchemaStep.Rebuild);
        }

        await using Store reopened = await database.Open(s_now).RunAsync(token);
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
        CancellationToken token = TestContext.Current.CancellationToken;
        Filter<Invoice> expensive = Filter.Of(static (Invoice row) => row.Amount > 9m);
        await using Store store = await new SqliteAddress(Schema: s_invoices).Open(s_now).RunAsync(token);
        _ = Expect.FailedReason(store.Check(Tables.Select(new RowQuery<Invoice>(Where: expensive))), StorageReason.Unsupported);
        StoreSchema constrained = StoreSchema.Empty.Entity(static map => map
            .HasAttribute(new TableAttribute("invoices") { IsColumnAttributeRequired = false }).HasPrimaryKey(static row => row.Id),
            [new SchemaSpec<Invoice>.Check("minimum", expensive)]);
        _ = await Expect.FailReasonAsync(new SqliteAddress(Schema: constrained).Open(s_now), StorageReason.Unsupported);
    }

    [Theory]
    [InlineData(ExpressionType.LessThan)]
    [InlineData(ExpressionType.LessThanOrEqual)]
    [InlineData(ExpressionType.GreaterThanOrEqual)]
    [InlineData(ExpressionType.GreaterThan)]
    public async Task OptionalExactNumbersCannotBypassTheTextOrderingRefusal(ExpressionType relation) {
        StoreSchema schema = StoreSchema.Empty.Entity<Balance>(static map => map
            .HasAttribute(new TableAttribute("balances") { IsColumnAttributeRequired = false }).HasPrimaryKey(static row => row.Id));
        await using Store store = await new SqliteAddress(Schema: schema).Open(s_now).RunAsync(TestContext.Current.CancellationToken);
        _ = Expect.FailedReason(store.Check(Tables.Select(new RowQuery<Balance>(Where: Against(static row => row.Price, Some(9m))))), StorageReason.Unsupported);
        _ = Expect.FailedReason(store.Check(Tables.Delete(Against(static row => row.Serial, ulong.MaxValue))), StorageReason.Unsupported);

        Filter<Balance> Against<TValue>(Expression<Func<Balance, TValue>> member, TValue value)
            => Filter.Of(Expression.Lambda<Func<Balance, bool>>(Expression.MakeBinary(relation, member.Body, Expression.Constant(value, typeof(TValue))), member.Parameters));
    }

    [Fact]
    public async Task UnsignedEnumOrdinalsRemainExactInConstraintsFiltersAndOptionalColumns() {
        CancellationToken token = TestContext.Current.CancellationToken;
        Filter<Grant> high = Filter.Of(static (Grant row) => row.Mask == Permission.High);
        StoreSchema schema = StoreSchema.Empty.Entity(static map => map
                .HasAttribute(new TableAttribute("grants") { IsColumnAttributeRequired = false }).HasPrimaryKey(static row => row.Id),
            [new SchemaSpec<Grant>.Check("allowed", high | Filter.Of(static (Grant row) => row.Mask == Permission.All))]);
        FilePath path = FilePath.From(await fixtures.PathAsync("permissions.db")).ThrowIfFail();
        await using Store store = await new SqliteAddress(path, schema).Open(s_now).RunAsync(token);
        Grant first = new(1, Permission.High, Some(Permission.All));
        Grant second = new(2, Permission.All, None);
        _ = await store.Run(Tables.Write(WriteMode.Insert, [first, second])).RunAsync(token);
        Assert.Equal(first, Assert.Single(await store.Run(Tables.Select(new RowQuery<Grant>(Where: high))).RunAsync(token)));
        Assert.Equal(first, Assert.Single(await store.Run(Tables.Select(new RowQuery<Grant>(
            Where: Filter.Of(static (Grant row) => row.Inherited == Some(Permission.All))))).RunAsync(token)));
        Assert.Equal(second, Assert.Single(await store.Run(Tables.Select(new RowQuery<Grant>(Where: Filter.Of(static (Grant row) => row.Inherited.IsNone)))).RunAsync(token)));

        await using SqliteConnection db = new(new SqliteConnectionStringBuilder { DataSource = path.To(), Mode = SqliteOpenMode.ReadOnly, Pooling = false }.ConnectionString);
        await db.OpenAsync(token);
        await using SqliteCommand raw = new("SELECT Mask, Inherited FROM grants WHERE Id = 1", db);
        await using SqliteDataReader stored = await raw.ExecuteReaderAsync(token);
        Assert.True(await stored.ReadAsync(token));
        Assert.Equal("9223372036854775808", stored.GetValue(0));
        Assert.Equal("18446744073709551615", stored.GetValue(1));
    }

    [Fact]
    public async Task ADateInAnotherCalendarIsStoredAndFoundAsTheSamePhysicalDay() {
        CancellationToken token = TestContext.Current.CancellationToken;
        LocalDate julian = new(1969, 12, 19, CalendarSystem.Julian);
        StoreSchema schema = StoreSchema.Empty.Entity(static map => map
                .HasAttribute(new TableAttribute("dues") { IsColumnAttributeRequired = false }).HasPrimaryKey(static row => row.Id),
            [new SchemaSpec<Due>.Check("epoch", Filter.Of((Due row) => row.Day == julian))]);
        await using Store store = await new SqliteAddress(Schema: schema).Open(s_now).RunAsync(token);
        _ = await store.Run(Tables.Write<Due>(WriteMode.Insert, [new(1, julian)])).RunAsync(token);
        Due found = Assert.Single(await store.Run(Tables.Select(new RowQuery<Due>(Where: Filter.Of((Due row) => row.Day == julian)))).RunAsync(token));
        Assert.Equal(new LocalDate(1970, 1, 1), found.Day);
    }

    // --- [FILTERS]

    [Fact]
    public async Task NegatingAnEmptySuffixRejectsEvenNonemptyText() {
        CancellationToken token = TestContext.Current.CancellationToken;
        Filter<Invoice> suffix = Filter.Of(static (Invoice row) => row.Reference.EndsWith("", StringComparison.Ordinal));
        StoreSchema schema = StoreSchema.Empty.Entity(static map => map
            .HasAttribute(new TableAttribute("invoices") { IsColumnAttributeRequired = false }).HasPrimaryKey(static row => row.Id),
            [new SchemaSpec<Invoice>.Check("suffix", !suffix)]);
        await using Store store = await new SqliteAddress(Schema: schema).Open(s_now).RunAsync(token);
        _ = await Expect.FailReasonAsync(store.Run(Tables.Write<Invoice>(WriteMode.Insert, [new(1, "present", 5m)])), StorageReason.Invalid);
        Assert.Empty(await store.Run(Tables.Select<Invoice>()).RunAsync(token));
    }

    [Fact]
    public async Task APartialUniqueIndexTreatsQuotesAndWildcardsAsLiteralSuffixCharacters() {
        CancellationToken token = TestContext.Current.CancellationToken;
        Filter<Invoice> selected = Filter.Of(static (Invoice row) => row.Reference.EndsWith("'%_", StringComparison.Ordinal));
        StoreSchema schema = StoreSchema.Empty.Entity(static map => map
            .HasAttribute(new TableAttribute("invoices") { IsColumnAttributeRequired = false }).HasPrimaryKey(static row => row.Id),
            [new SchemaSpec<Invoice>.Index("by_amount", IndexKind.Unique, [ColumnRef.Of(static (Invoice row) => row.Amount)], selected)]);
        await using Store store = await new SqliteAddress(Schema: schema).Open(s_now).RunAsync(token);
        _ = await store.Run(Tables.Write<Invoice>(WriteMode.Insert, [new(1, "A'xx", 5m), new(2, "B'%_x", 5m), new(3, "𐐀'%_", 5m)])).RunAsync(token);
        _ = await Expect.FailReasonAsync(store.Run(Tables.Write<Invoice>(WriteMode.Insert, [new(4, "C'%_", 5m)])), StorageReason.Taken);
        Assert.Equal(3, Assert.Single(await store.Run(Tables.Select(new RowQuery<Invoice>(Where: selected))).RunAsync(token)).Id);
    }
}
