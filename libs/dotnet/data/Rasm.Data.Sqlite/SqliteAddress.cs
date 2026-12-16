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
        => new SqliteMaintenance<Unit>(SqliteAccess.Reader, _ => Fin.Succ((DataConnection db, Instant at) => IO
            .lift(FilePath.From($"{destination.To()}.{Guid.CreateVersion7(at.ToDateTimeOffset()):N}.tmp"))
            .Bind(staged => IO
                .liftAsync(env => db.ExecuteAsync("VACUUM INTO @path", env.Token, new DataParameter("path", staged.To())))
                .Bind(_ => FilePublication.Publish(staged, destination))
                .Ensuring(IO.lift(() => File.Delete(staged))))));

    public static Op<(int LogPages, int CheckpointedPages)> Checkpoint(SqliteCheckpoint mode)
        => new SqliteMaintenance<(int LogPages, int CheckpointedPages)>(SqliteAccess.Writer, database => (
                database.Address.Path.ToFin(Fault.Of(DataReason.Unsupported, (typeof(SqliteAddress), mode))),
                Optional(database.Writer.Handle).ToFin(Fault.Of(DataReason.Unavailable, (typeof(SqliteAddress), mode))))
            .Apply(Func<DataConnection, Instant, IO<(int LogPages, int CheckpointedPages)>> (_, handle) => (_, _) => IO
                .lift(() => (
                    Code: raw.sqlite3_wal_checkpoint_v2(handle, database.Writer.Database, (int)mode, out int log, out int moved),
                    Pages: (LogPages: log, CheckpointedPages: moved)))
                .Bind(checkpoint => IO.lift(() => SqliteException.ThrowExceptionForRC(checkpoint.Code, handle)).Map(_ => checkpoint.Pages)))
            .As());

    public static Op<Seq<string>> IntegrityCheck()
        => new SqliteMaintenance<Seq<string>>(SqliteAccess.ReadTransaction, static database => Fin.Succ((DataConnection db, Instant _) => IO
                .liftAsync(env => db.QueryToArrayAsync<string>(
                    string.Join(
                        " UNION ALL ",
                        """
                        SELECT integrity_check FROM pragma_integrity_check WHERE integrity_check <> 'ok'
                        UNION ALL
                        SELECT "table" || ':' || coalesce(rowid, '') || ' -> ' || parent FROM pragma_foreign_key_check
                        """.Cons(toSeq(database.Schema.Tables.Values).Choose(static table => table.Unindexed))),
                    env.Token))
                .Map(static rows => toSeq(rows))))
            .Zip(new SqliteMaintenance<Seq<string>>(SqliteAccess.WriteTransaction, static database => Fin.Succ((DataConnection db, Instant _) => toSeq(database.Schema.Tables.Values)
                .Choose(static table => table.Lexical)
                .MapM(lexical => db.Executed($"INSERT INTO {lexical.Name.Quoted()}({lexical.Name.Quoted()}, rank) VALUES('integrity-check', 1)").Map(static _ => Option<string>.None) | @catch(
                    static error => error.Exception.Exists(static thrown => thrown is SqliteException { SqliteErrorCode: raw.SQLITE_CORRUPT }),
                    error => IO.pure(Some($"{lexical.Name}: {error.Message}"))))
                .Map(static rows => rows.Somes()))))
            .Map(static rows => rows.First + rows.Second)
            .As();

    public static Op<Unit> Optimize()
        => new SqliteMaintenance<Unit>(SqliteAccess.WriteTransaction, static _ => Fin.Succ((DataConnection db, Instant at) =>
            from analyzed in db.Executed("PRAGMA optimize;")
            from expired in SqliteDocuments.Expire(db, at)
            from vacuumed in db.Executed("PRAGMA incremental_vacuum;")
            select vacuumed));

    public static Op<Unit> Optimize<T>() where T : class
        => new SqliteMaintenance<Unit>(SqliteAccess.WriteTransaction, static database => database.Schema
            .Table(typeof(T))
            .Bind(static table => table.Lexical.ToFin(Fault.Of(DataReason.Invalid, (table.Name, typeof(T)))))
            .Map(static Func<DataConnection, Instant, IO<Unit>> (lexical) => (db, _) => IO.liftAsync(env => db.FTS5OptimizeAsync(db.GetTable<IndexRow>().TableName(lexical.Name), env.Token).ToUnit())));
}

file sealed record SqliteMaintenance<T>(SqliteAccess Access, Func<SqliteDatabase, Fin<Func<DataConnection, Instant, IO<T>>>> Body) : Op<T> {
    protected override bool IsIdempotent => true;

    protected override Fin<IO<IO<T>>> Plan(StoreInterpreter target, Option<Scope> scope)
        => target is SqliteInterpreter sqlite ? sqlite.Run(Access, Body(sqlite.Database)) : Fault.Of(DataReason.Unsupported, this);
}
