using System.Runtime.CompilerServices;
using System.Text;
using LinqToDB;
using LinqToDB.Async;
using LinqToDB.Data;
using NodaTime;
using Rasm.Storage.Documents;
using Rasm.Storage.Serialization;

namespace Rasm.Storage.Records;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record CellRow<TCell>(string Scope, string Key, Revision Revision, int? SchemaVersion, CodecKind Codec, string? Json, byte[]? Bytes, Instant UpdatedAt,
    Instant? ExpiresAt) {
    internal EncodedBytes Content => new(Codec, Json is { } text ? Encoding.UTF8.GetBytes(text) : Bytes ?? []);

    internal Stored<EncodedBytes> Document() {
        EncodedBytes content = Content;
        return new(Key, content, Revision, UpdatedAt, content.Bytes.Length, Optional(SchemaVersion));
    }
}

internal sealed record SqlCells<TCell>(string Scope, [CallerMemberName] string Operation = "") {
    // --- [READS]

    internal Func<DataConnection, Instant, IO<Option<T>>> Get<T>(string key, Func<CellRow<TCell>, T> read)
        => (db, at) => IO
            .liftAsync(env => Live(db, at).FirstOrDefaultAsync(row => row.Key == key, env.Token))
            .Map(found => Optional(found).Map(read));

    internal Func<DataConnection, Instant, IO<Seq<T>>> List<TRow, T>(Page page, Func<IQueryable<CellRow<TCell>>, IQueryable<TRow>> project, Func<TRow, T> read)
        => (db, at) => IO
            .liftAsync(env => project(Paged(db, at, page)).ToArrayAsync(env.Token))
            .Map(found => toSeq(found).Map(read).Strict());

    // --- [WRITES]

    internal Fin<Func<DataConnection, Instant, IO<Revision>>> Put(string key, EncodedBytes content, Option<int> version, Option<NodaTime.Duration> expiry, Option<Precondition> when)
        => (Pinned(when), CellSql.Textual(content, (Scope, key)))
            .Apply(static (pinned, json) => (pinned, json))
            .As()
            .Map<Func<DataConnection, Instant, IO<Revision>>>(stated => (db, at) =>
                from next in IO.lift(() => Revision.Next(at))
                from count in Written(
                    db,
                    new CellRow<TCell>(
                        Scope,
                        key,
                        next,
                        version.ToNullable(),
                        content.Kind,
                        stated.json.ValueUnsafe(),
                        stated.json.IsSome ? null : content.Bytes.ToArray(),
                        at,
                        expiry.Map(span => at + span).ToNullable()),
                    when,
                    stated.pinned)
                from revision in count > 0
                    ? IO.pure(next)
                    : Unmet(db, key, at, when, IO.fail<Revision>(Fault.Of(StorageReason.Conflict, (Scope, Key: key, When: when))))
                select revision);

    internal Fin<Func<DataConnection, Instant, IO<bool>>> Delete(string key, Option<Precondition> when)
        => from allowed in Precondition.Deleting(when)
           from pinned in Pinned(when)
           select (Func<DataConnection, Instant, IO<bool>>)((db, at) => IO
               .liftAsync(env => Live(db, at, pinned).Where(row => row.Key == key).DeleteAsync(env.Token))
               .Bind(count => count is 0
                   ? Unmet(db, key, at, when, IO.pure(value: false))
                   : IO.pure(value: true)));

    private IO<int> Written(DataConnection db, CellRow<TCell> row, Option<Precondition> when, Option<Revision> pinned)
        => when.Match(
            Some: stated => stated switch {
                Precondition.Absent => IO.liftAsync(env => db.GetTable<CellRow<TCell>>().UpsertAsync(
                    row,
                    static spec => spec.Update(static update => update.When(static (stored, incoming) => stored.ExpiresAt <= incoming.UpdatedAt)),
                    env.Token)),
                Precondition.Exists or Precondition.Matching or Precondition.AtVersion => IO.liftAsync(env => Live(db, row.UpdatedAt, pinned)
                    .Where(stored => stored.Key == row.Key)
                    .Set(static stored => stored.Revision, row.Revision)
                    .Set(static stored => stored.SchemaVersion, row.SchemaVersion)
                    .Set(static stored => stored.Codec, row.Codec)
                    .Set(static stored => stored.Json, row.Json)
                    .Set(static stored => stored.Bytes, row.Bytes)
                    .Set(static stored => stored.UpdatedAt, row.UpdatedAt)
                    .Set(static stored => stored.ExpiresAt, row.ExpiresAt)
                    .UpdateAsync(env.Token)),
            },
            None: () => IO.liftAsync(env => db.GetTable<CellRow<TCell>>().UpsertAsync(row, env.Token)));

    private IO<T> Unmet<T>(DataConnection db, string key, Instant at, Option<Precondition> when, IO<T> unconditioned)
        => when.Match(
            Some: rule => (rule switch {
                Precondition.Absent => IO.pure(StorageReason.Taken),
                Precondition.Exists => IO.pure(StorageReason.NotFound),
                Precondition.AtVersion => IO.pure(StorageReason.Unsupported),
                Precondition.Matching => IO.liftAsync(env => Live(db, at).AnyAsync(row => row.Key == key, env.Token))
                    .Map(static present => present ? StorageReason.Conflict : StorageReason.NotFound),
            }).Bind(reason => IO.fail<T>(Fault.Of(reason, (Scope, Key: key, When: when)))),
            None: () => unconditioned);

    private static Fin<Option<Revision>> Pinned(Option<Precondition> when)
        => Precondition.Revisioned(when).Map(_ => when.Bind(static rule => rule is Precondition.Matching match ? Some(match.Revision) : None));

    // --- [ROWS]

    private IQueryable<CellRow<TCell>> Live(DataConnection db, Instant at, Option<Revision> pinned = default) {
        string scope = Scope;
        return pinned.Fold(
            db.GetTable<CellRow<TCell>>().TagQuery(Operation).Where(row => row.Scope == scope && (row.ExpiresAt == null || row.ExpiresAt > at)),
            static (rows, revision) => rows.Where(row => row.Revision == revision));
    }

    private IQueryable<CellRow<TCell>> Paged(DataConnection db, Instant at, Page page) {
        IQueryable<CellRow<TCell>> prefixed = page.Prefix.Fold(
            Live(db, at),
            static (rows, prefix) => CellSql.UpperBound(prefix).Fold(
                rows.Where(row => string.CompareOrdinal(row.Key, prefix) >= 0),
                static (bounded, upper) => bounded.Where(row => string.CompareOrdinal(row.Key, upper) < 0)));
        IQueryable<CellRow<TCell>> ordered = page.After.Fold(prefixed, static (rows, after) => rows.Where(row => string.CompareOrdinal(row.Key, after) > 0))
            .OrderBy(static row => row.Key);
        return page.Limit.Fold(ordered, static (rows, count) => rows.Take(count));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class CellSql {
    private static readonly UTF8Encoding s_json = new(encoderShouldEmitUTF8Identifier: false, throwOnInvalidBytes: true);

    [Sql.Expression(ProviderName.PostgreSQL, "coalesce(octet_length({0}::text), octet_length({1}))::bigint", ServerSideOnly = true)]
    [Sql.Expression(ProviderName.SQLite, "octet_length(coalesce({0}, {1}))", ServerSideOnly = true)]
    internal static long ByteCount(string? json, byte[]? bytes) => throw new ServerSideOnlyException(nameof(ByteCount));

    internal static Fin<Option<string>> Textual<TKey>(EncodedBytes content, TKey key)
        => Some(content.Bytes)
            .Filter(_ => content.Kind == CodecKind.Json)
            .Traverse(bytes => Try.lift(() => s_json.GetString(bytes.Span)).Run().MapFail(error => Fault.Of(StorageReason.Invalid, (Key: key, content.Kind), inner: error)))
            .As();

    internal static Option<string> UpperBound(string prefix) {
        ReadOnlySpan<char> remaining = prefix.AsSpan();
        while (!remaining.IsEmpty) {
            _ = Rune.DecodeLastFromUtf16(remaining, out Rune last, out int width);
            remaining = remaining[..^width];
            if (last.Value < 0x10FFFF)
                return string.Concat(remaining, new Rune(last.Value is 0xD7FF ? 0xE000 : last.Value + 1).ToString().AsSpan());
        }

        return None;
    }
}
