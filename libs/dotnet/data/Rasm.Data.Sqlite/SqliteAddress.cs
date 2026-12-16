using System.Data;
using System.Text.Json;
using LinqToDB;
using LinqToDB.Data;
using LinqToDB.DataProvider.SQLite;
using Microsoft.Data.Sqlite;
using NodaTime;
using Rasm.Data.Files;
using Rasm.Data.Records;
using Rasm.Traversals;
using SQLitePCL;

namespace Rasm.Data.Sqlite;

// --- [TYPES] ---------------------------------------------------------------------------

public enum SqliteCheckpoint {
    Noop = -1,
    Passive,
    Full,
    Restart,
    Truncate,
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record SqliteAddress(Option<FilePath> Path = default, Option<StoreSchema> Schema = default, Option<NodaTime.Duration> BusyTimeout = default,
    Option<JsonSerializerOptions> JsonOptions = default) : StoreAddress {
    protected override IO<StoreInterpreter> Connect(IO<Instant> now) => SqliteInterpreter.Open(this, now);

    public static Op<Unit> Backup(FilePath destination)
        => new EngineOp<SqliteInterpreter, Unit>(Idempotent: true, (sqlite, scope) => Fault
            .Unless(scope.IsNone, DataReason.Unsupported, (Operation: nameof(Backup), Scope: scope))
            .Bind(_ => sqlite.Session(SqlAccess.Read, (db, at) => IO
                .lift(FilePath.From($"{destination.To()}.{Guid.CreateVersion7(at.ToDateTimeOffset()):N}.tmp"))
                .Bind(staged => IO
                    .liftAsync(env => db.ExecuteAsync("VACUUM INTO @path", env.Token, new DataParameter("path", staged.To())))
                    .Bind(_ => FilePublication.Publish(staged, destination))
                    .Ensuring(IO.lift(() => File.Delete(staged)))))));

    public static Op<(int LogPages, int CheckpointedPages)> Checkpoint(SqliteCheckpoint mode)
        => new EngineOp<SqliteInterpreter, (int LogPages, int CheckpointedPages)>(Idempotent: true, (sqlite, scope) => (
                sqlite.Database.Address.Path.ToFin(Fault.Of(DataReason.Unsupported, (typeof(SqliteAddress), mode))),
                Optional(sqlite.Database.Writer.Handle).ToFin(Fault.Of(DataReason.Unavailable, (typeof(SqliteAddress), mode))))
            .Apply(static (_, handle) => handle)
            .As()
            .Bind(handle => sqlite.Session(
                SqlAccess.Direct,
                (_, _) => IO
                    .lift(() => (
                        Code: raw.sqlite3_wal_checkpoint_v2(handle, sqlite.Database.Writer.Database, (int)mode, out int log, out int moved),
                        Pages: (LogPages: log, CheckpointedPages: moved)))
                    .Bind(checkpoint => IO.lift(() => SqliteException.ThrowExceptionForRC(checkpoint.Code, handle)).Map(_ => checkpoint.Pages)),
                scope: scope)));

    public static Op<Seq<string>> IntegrityCheck()
        => new EngineOp<SqliteInterpreter, Seq<string>>(Idempotent: true, static (sqlite, scope) => sqlite.Session(
                SqlAccess.Read,
                (db, _) => IO
                    .liftAsync(env => db.QueryToArrayAsync<string>(
                        string.Join(
                            " UNION ALL ",
                            """
                            SELECT integrity_check FROM pragma_integrity_check WHERE integrity_check <> 'ok'
                            UNION ALL
                            SELECT "table" || ':' || coalesce(rowid, '') || ' -> ' || parent FROM pragma_foreign_key_check
                            """.Cons(toSeq(sqlite.Database.Schema.Tables.Values).Choose(static table => table.Unindexed))),
                        env.Token))
                    .Map(static rows => toSeq(rows)),
                scope: scope))
            .Zip(new EngineOp<SqliteInterpreter, Seq<string>>(Idempotent: true, static (sqlite, scope) => sqlite.Session(
                SqlAccess.Write,
                (db, _) => toSeq(sqlite.Database.Schema.Tables.Values)
                    .Choose(static table => table.Lexical)
                    .MapM(lexical => db.Executed($"INSERT INTO {lexical.Name.Quoted()}({lexical.Name.Quoted()}, rank) VALUES('integrity-check', 1)").Map(static _ => Option<string>.None) | @catch(
                        static error => error.Exception.Exists(static thrown => thrown is SqliteException { SqliteErrorCode: raw.SQLITE_CORRUPT }),
                        error => IO.pure(Some($"{lexical.Name}: {error.Message}"))))
                    .Map(static rows => rows.Somes()),
                Some(IsolationLevel.Serializable),
                scope)))
            .Map(static rows => rows.First + rows.Second)
            .As();

    public static Op<Unit> Optimize()
        => new EngineOp<SqliteInterpreter, Unit>(Idempotent: true, static (sqlite, scope) => sqlite.Session(
            SqlAccess.Write,
            SqliteInterpreter.Optimize,
            Some(IsolationLevel.Serializable),
            scope));

    public static Op<Unit> Optimize<T>() where T : class
        => new EngineOp<SqliteInterpreter, Unit>(Idempotent: true, static (sqlite, scope) => sqlite.Database.Schema
            .Table(typeof(T))
            .Bind(static table => table.Lexical.ToFin(Fault.Of(DataReason.Invalid, (table.Name, typeof(T)))))
            .Bind(lexical => sqlite.Session(
                SqlAccess.Write,
                (db, _) => IO.liftAsync(env => db.FTS5OptimizeAsync(db.GetTable<IndexRow>().TableName(lexical.Name), env.Token).ToUnit()),
                scope: scope)));
}
