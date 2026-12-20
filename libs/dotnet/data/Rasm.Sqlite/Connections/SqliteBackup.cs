using Microsoft.Data.Sqlite;
using Rasm.Storage.Files;
using Rasm.Traversals;
using SQLitePCL;

namespace Rasm.Sqlite.Connections;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SqliteBackup {
    internal static IO<Unit> Copy(SqliteConnection source, FilePath staged, FilePath destination, int pagesPerStep, int busyBudgetMs, TimeProvider clock)
        => from handle in IO.lift(SqliteDatabase.Handle(source))
           from copied in Destination(staged).Using(connection => CopyTo(connection, handle, source.Database, pagesPerStep, busyBudgetMs, clock))
           from distinct in Distinct(handle, source.Database, destination)
           select distinct;

    private static IO<SqliteConnection> Destination(FilePath staged)
        => IO.lift(() => new SqliteConnection(new SqliteConnectionStringBuilder {
            DataSource = staged.To(), Mode = SqliteOpenMode.ReadWriteCreate, Pooling = false,
        }.ConnectionString));

    private static IO<Unit> CopyTo(SqliteConnection destination, sqlite3 source, string database, int pagesPerStep, int busyBudgetMs, TimeProvider clock)
        => from opened in IO.lift(destination.Open)
           from target in IO.lift(SqliteDatabase.Handle(destination))
           from backedUp in IO.lift(() => Start(target, destination.Database, source, database))
               .Using(operation => Stepped(operation, target, pagesPerStep, busyBudgetMs, clock), static operation => IO.lift(operation.Dispose))
           select backedUp;

    private static IO<Unit> Distinct(sqlite3 source, string database, FilePath destination)
        => from filename in IO.lift(() => Optional(raw.sqlite3_db_filename(source, database).utf8_to_string()).Filter(static path => path.Length > 0))
           from target in FilePublication.Identity(destination, follow: true)
           from aliases in filename.ToSeq().Bind(static path => Seq(path, path + "-wal"))
               .MapM(path => IO.lift(FilePath.From(path)).Bind(static file => FilePublication.Identity(file, follow: true)))
           from distinct in IO.lift(Fault.Unless(target.IsNone || !aliases.Exists(alias => alias == target), StorageReason.Invalid, destination))
           select distinct;

    private static sqlite3_backup Start(sqlite3 target, string destination, sqlite3 source, string database)
        => raw.sqlite3_backup_init(target, destination, source, database) switch {
            { IsInvalid: false } backup => backup,
            _ => throw new SqliteException(raw.sqlite3_errmsg(target).utf8_to_string(), raw.sqlite3_errcode(target), raw.sqlite3_extended_errcode(target)),
        };

    private static IO<Unit> Stepped(sqlite3_backup backup, sqlite3 target, int pagesPerStep, int busyBudgetMs, TimeProvider clock)
        => +Monad.recur(Option<long>.None, waited => IO.lift(() => raw.sqlite3_backup_step(backup, pagesPerStep)).Bind(code => code switch {
            raw.SQLITE_DONE => IO.lift(() => SqliteException.ThrowExceptionForRC(raw.sqlite3_backup_finish(backup), target))
                .Map(static _ => Next.Done<Option<long>, Unit>(unit)),
            raw.SQLITE_OK => IO.pure(Next.Loop<Option<long>, Unit>(None)),
            raw.SQLITE_BUSY or raw.SQLITE_LOCKED => IO.lift(() => waited.IfNone(clock.GetTimestamp)).Bind(start => {
                double remaining = busyBudgetMs - clock.GetElapsedTime(start).TotalMilliseconds;
                return remaining > 0
                    ? IO.liftAsync(env => Task.Delay(TimeSpan.FromMilliseconds(double.Min(50, remaining)), clock, env.Token).ToUnit())
                        .Map(_ => Next.Loop<Option<long>, Unit>(Some(start)))
                    : Failed(target, code);
            }),
            _ => Failed(target, code),
        }));

    private static IO<Next<Option<long>, Unit>> Failed(sqlite3 target, int code)
        => IO.lift(() => SqliteException.ThrowExceptionForRC(code, target)).Map(static _ => Next.Done<Option<long>, Unit>(unit));
}
