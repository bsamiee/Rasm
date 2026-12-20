using Microsoft.Data.Sqlite;
using Rasm.Storage.Files;
using Rasm.Traversals;
using SQLitePCL;

namespace Rasm.Sqlite.Connections;

// --- [SERVICES] ------------------------------------------------------------------------

internal static class SqliteBackup {
    internal static IO<Unit> Copy(sqlite3 source, string database, FilePath staged, int pagesPerStep, int busyBudgetMs)
        => IO.lift(() => new SqliteConnection(new SqliteConnectionStringBuilder {
            DataSource = staged.To(), Mode = SqliteOpenMode.ReadWriteCreate, Pooling = false,
        }.ConnectionString)).Using(destination =>
            from opened in IO.lift(destination.Open)
            from target in IO.lift(SqliteDatabase.Handle(destination))
            from copied in IO.lift(() => Start(target, destination.Database, source, database))
                .Using(backup => Stepped(backup, target, pagesPerStep, busyBudgetMs), static backup => IO.lift(backup.Dispose))
            select copied);

    private static sqlite3_backup Start(sqlite3 target, string destination, sqlite3 source, string database)
        => raw.sqlite3_backup_init(target, destination, source, database) switch {
            { IsInvalid: false } backup => backup,
            _ => throw new SqliteException(raw.sqlite3_errmsg(target).utf8_to_string(), raw.sqlite3_errcode(target), raw.sqlite3_extended_errcode(target)),
        };

    private static IO<Unit> Stepped(sqlite3_backup backup, sqlite3 target, int pagesPerStep, int busyBudgetMs)
        => +Monad.recur(0, waitedMs => IO.lift(env => {
            env.Token.ThrowIfCancellationRequested();
            return raw.sqlite3_backup_step(backup, pagesPerStep);
        }).Bind(code => code switch {
            raw.SQLITE_DONE => IO.lift(() => SqliteException.ThrowExceptionForRC(raw.sqlite3_backup_finish(backup), target))
                .Map(static _ => Next.Done<int, Unit>(unit)),
            raw.SQLITE_OK => IO.pure(Next.Loop<int, Unit>(0)),
            raw.SQLITE_BUSY or raw.SQLITE_LOCKED when waitedMs < busyBudgetMs => Wait(int.Min(50, busyBudgetMs - waitedMs), waitedMs),
            _ => IO.lift(() => SqliteException.ThrowExceptionForRC(code, target)).Map(static _ => Next.Done<int, Unit>(unit)),
        }));

    private static IO<Next<int, Unit>> Wait(int delayMs, int waitedMs)
        => IO.yieldFor(TimeSpan.FromMilliseconds(delayMs)).Map(_ => Next.Loop<int, Unit>(waitedMs + delayMs));
}
