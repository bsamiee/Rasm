using System.Globalization;
using System.Linq.Expressions;
using LinqToDB;
using LinqToDB.Async;
using LinqToDB.Data;
using NodaTime;
using Rasm.Data.Documents;
using Rasm.Data.Records;

namespace Rasm.Data.Sqlite;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record DocumentRow(string Collection, string Key, CodecKind Codec, ReadOnlyMemory<byte> Content, int? SchemaVersion, long Revision, Instant UpdatedAt);

internal sealed record ValueRow(string Keyspace, string Key, CodecKind Codec, ReadOnlyMemory<byte> Value, Instant? ExpiresAt);

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class SqliteDocuments {
    private static readonly Func<Precondition, Fin<Option<long>>> s_revision = static rule => rule switch {
        Precondition.Matching { Revision: var revision } => parseLong(revision.To())
            .Map(static stated => Some(stated))
            .ToFin(Fault.Of(DataReason.Conflict, (Engine: typeof(SqliteInterpreter), When: rule))),
        Precondition.Absent or Precondition.Exists or Precondition.AtVersion => Fault.Of(DataReason.Unsupported, (Engine: typeof(SqliteInterpreter), When: rule)),
    };
    private static readonly Func<Precondition, Fin<Option<Unit>>> s_unpinned = static rule => Fault.Of(DataReason.Unsupported, (Engine: typeof(SqliteInterpreter), When: rule));

    internal static StoreSchema Owned(StoreSchema schema)
        => schema
            .Entity<DocumentRow>(static map => map.HasTableName("_documents").HasPrimaryKey(static row => row.Collection, 0).HasPrimaryKey(static row => row.Key, 1))
            .Entity<ValueRow>(static map => map.HasTableName("_values").HasPrimaryKey(static row => row.Keyspace, 0).HasPrimaryKey(static row => row.Key, 1));

    // --- [PRECONDITIONS]

    internal static Fin<Func<Option<THeld>, Fin<Unit>>> Admits<TSubject, THeld>(TSubject subject, Option<Precondition> when, Func<Precondition, Fin<Option<THeld>>> pinned)
        => when
            .Traverse(rule => rule switch {
                Precondition.Absent => Fin.Succ<Func<Option<THeld>, Fin<Unit>>>(held => Fault.Unless(held.IsNone, DataReason.Taken, (Subject: subject, When: rule))),
                Precondition.Exists => Fin.Succ<Func<Option<THeld>, Fin<Unit>>>(held => Fault.Unless(held.IsSome, DataReason.NotFound, (Subject: subject, When: rule))),
                Precondition.Matching or Precondition.AtVersion => pinned(rule).Map(Func<Option<THeld>, Fin<Unit>> (expected) => held
                    => Fault.Unless(held == expected, DataReason.Conflict, (Subject: subject, When: rule, Held: held))),
            })
            .As()
            .Map(static check => check.IfNone(static _ => unit));

    private static Fin<Func<Option<THeld>, Fin<Unit>>> Removes<TSubject, THeld>(TSubject subject, Option<Precondition> when, Func<Precondition, Fin<Option<THeld>>> pinned)
        => (Fault.Unless(!when.Exists(static rule => rule is Precondition.Absent), DataReason.Invalid, (Subject: subject, When: when)), Admits(subject, when, pinned))
            .Apply(static (_, admits) => admits)
            .As();

    // --- [DOCUMENTS]

    internal static Fin<Func<DataConnection, Instant, IO<Option<Stored<EncodedBytes>>>>> Get(string collection, string key)
        => Fin.Succ((DataConnection db, Instant _) => IO
            .liftAsync(env => db.GetTable<DocumentRow>().FirstOrDefaultAsync(row => row.Collection == collection && row.Key == key, env.Token))
            .Map(static found => Optional(found).Map(static row => new Stored<EncodedBytes>(
                row.Key,
                new EncodedBytes(row.Codec, row.Content),
                Rendered(row.Revision),
                row.UpdatedAt,
                row.Content.Length,
                Optional(row.SchemaVersion)))));

    internal static Fin<Func<DataConnection, Instant, IO<Revision>>> Put(string collection, string key, EncodedBytes content, Option<int> version, Option<Precondition> when)
        => Admits((Collection: collection, Key: key), when, s_revision).Map(Func<DataConnection, Instant, IO<Revision>> (admits) => (db, at) =>
            from held in Revised(db, collection, key)
            from admitted in IO.lift(admits(held))
            let revision = held.Map(static current => current + 1L).IfNone(1L)
            from written in IO.liftAsync(env => db.GetTable<DocumentRow>()
                .UpsertAsync(new DocumentRow(collection, key, content.Kind, content.Bytes, version.ToNullable(), revision, at), env.Token))
            select Rendered(revision));

    internal static Fin<Func<DataConnection, Instant, IO<bool>>> Delete(string collection, string key, Option<Precondition> when)
        => Removes((Collection: collection, Key: key), when, s_revision).Map(Func<DataConnection, Instant, IO<bool>> (admits) => (db, _) =>
            from held in Revised(db, collection, key)
            from admitted in IO.lift(admits(held))
            from deleted in IO.liftAsync(env => db.GetTable<DocumentRow>().DeleteAsync(row => row.Collection == collection && row.Key == key, env.Token))
            select deleted > 0);

    internal static Fin<Func<DataConnection, Instant, IO<Seq<Stored<Unit>>>>> List(string collection, Option<string> prefix, Option<int> limit)
        => Fin.Succ((DataConnection db, Instant _) => IO
            .liftAsync(env => limit
                .Fold(
                    prefix
                        .Fold(db.GetTable<DocumentRow>().Where(row => row.Collection == collection), static (rows, stated) => rows.Where(row => Prefixed(row.Key, stated)))
                        .OrderBy(static row => row.Key)
                        .Select(static row => new { row.Key, row.Revision, row.UpdatedAt, ByteCount = Sql.Expr<long>($"length({row.Content})"), row.SchemaVersion }),
                    static (rows, count) => rows.Take(count))
                .ToArrayAsync(env.Token))
            .Map(static found => toSeq(found).Map(static row => new Stored<Unit>(row.Key, unit, Rendered(row.Revision), row.UpdatedAt, row.ByteCount, Optional(row.SchemaVersion)))));

    // --- [VALUES]

    internal static Fin<Func<DataConnection, Instant, IO<Option<EncodedBytes>>>> GetValue(string keyspace, string key)
        => Fin.Succ((DataConnection db, Instant at) => IO
            .liftAsync(env => Live(db, keyspace, at).FirstOrDefaultAsync(row => row.Key == key, env.Token))
            .Map(static found => Optional(found).Map(static row => new EncodedBytes(row.Codec, row.Value))));

    internal static Fin<Func<DataConnection, Instant, IO<Unit>>> SetValue(string keyspace, string key, EncodedBytes value, Option<Precondition> when, Option<NodaTime.Duration> expiry)
        => Admits((Keyspace: keyspace, Key: key), when, s_unpinned).Map(Func<DataConnection, Instant, IO<Unit>> (admits) => (db, at) =>
            from held in Present(db, keyspace, key, at)
            from admitted in IO.lift(admits(held))
            from written in IO.liftAsync(env => db.GetTable<ValueRow>()
                .UpsertAsync(new ValueRow(keyspace, key, value.Kind, value.Bytes, expiry.Map(span => at + span).ToNullable()), env.Token))
            select unit);

    internal static Fin<Func<DataConnection, Instant, IO<bool>>> RemoveValue(string keyspace, string key, Option<Precondition> when)
        => Removes((Keyspace: keyspace, Key: key), when, s_unpinned).Map(Func<DataConnection, Instant, IO<bool>> (admits) => (db, at) =>
            from held in Present(db, keyspace, key, at)
            from admitted in IO.lift(admits(held))
            from removed in IO.liftAsync(env => Live(db, keyspace, at).DeleteAsync(row => row.Key == key, env.Token))
            select removed > 0);

    internal static Fin<Func<DataConnection, Instant, IO<Seq<string>>>> ScanValues(string keyspace, Option<string> prefix, Option<int> limit)
        => Fin.Succ((DataConnection db, Instant at) => IO
            .liftAsync(env => limit
                .Fold(
                    prefix.Fold(Live(db, keyspace, at), static (rows, stated) => rows.Where(row => Prefixed(row.Key, stated))).OrderBy(static row => row.Key).Select(static row => row.Key),
                    static (keys, count) => keys.Take(count))
                .ToArrayAsync(env.Token))
            .Map(static keys => toSeq(keys)));

    internal static IO<Unit> Expire(DataConnection db, Instant at)
        => IO.liftAsync(env => db.GetTable<ValueRow>().DeleteAsync(row => row.ExpiresAt <= at, env.Token)).Map(static _ => unit);

    // --- [ROWS]

    private static Revision Rendered(long revision) => Revision.Create(revision.ToString(CultureInfo.InvariantCulture));

    private static IO<Option<long>> Revised(DataConnection db, string collection, string key)
        => IO
            .liftAsync(env => db.GetTable<DocumentRow>()
                .Where(row => row.Collection == collection && row.Key == key)
                .Select(static row => (long?)row.Revision)
                .FirstOrDefaultAsync(env.Token))
            .Map(static revision => Optional(revision));

    private static IQueryable<ValueRow> Live(DataConnection db, string keyspace, Instant at)
        => db.GetTable<ValueRow>().Where(row => row.Keyspace == keyspace && (row.ExpiresAt == null || row.ExpiresAt > at));

    private static IO<Option<Unit>> Present(DataConnection db, string keyspace, string key, Instant at)
        => IO.liftAsync(env => Live(db, keyspace, at).AnyAsync(row => row.Key == key, env.Token)).Map(static present => present ? Some(unit) : None);

    [ExpressionMethod(nameof(Ranged))]
    private static bool Prefixed(string key, string prefix) => throw new ServerSideOnlyException(nameof(Prefixed));

    private static Expression<Func<string, string, bool>> Ranged()
        => static (key, prefix) => string.CompareOrdinal(key, prefix) >= 0 && string.CompareOrdinal(key, prefix + "\U0010FFFF") < 0;
}
