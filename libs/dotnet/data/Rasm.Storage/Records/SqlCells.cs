using System.Runtime.CompilerServices;
using System.Text;
using LinqToDB;
using LinqToDB.Async;
using LinqToDB.Data;
using NodaTime;
using Rasm.Storage.Documents;
using Rasm.Storage.Serialization;

namespace Rasm.Storage.Records;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record CellRow<TCell>(string Scope, string Key, Revision Revision, int? SchemaVersion, CodecKind Codec, string? Json, byte[]? Bytes, Instant UpdatedAt,
    Instant? ExpiresAt) {
    internal EncodedBytes Content => CellSql.Decode(Codec, Json, Bytes);
}

// --- [SERVICES] ------------------------------------------------------------------------

public abstract partial class SqlInterpreter {
    private static readonly UTF8Encoding s_json = new(encoderShouldEmitUTF8Identifier: false, throwOnInvalidBytes: true);

    // --- [DOCUMENTS]

    protected internal override Fin<Execution<Option<Stored<EncodedBytes>>>> GetDocument(string collection, string key)
        => Got<Stored<EncodedBytes>, Stored<EncodedBytes>>(collection, key, static (row, content) =>
            new(row.Key, content, row.Revision, row.UpdatedAt, content.Bytes.Length, Optional(row.SchemaVersion)));

    protected internal override Fin<Execution<Revision>> PutDocument(string collection, string key, EncodedBytes content, Option<int> version, Option<Precondition> when)
        => Put<Stored<EncodedBytes>>(collection, key, content, version, None, when);

    protected internal override Fin<Execution<bool>> DeleteDocument(string collection, string key, Option<Precondition> when) => Drop<Stored<EncodedBytes>>(collection, key, when);

    protected internal override Fin<Execution<Seq<Stored<Unit>>>> ListDocuments(string collection, Page page)
        => PageOf(collection, page,
            static (IQueryable<CellRow<Stored<EncodedBytes>>> rows) => rows
                .Select(static row => new { row.Key, row.Revision, row.UpdatedAt, row.SchemaVersion, ByteCount = CellSql.ByteCount(row.Json, row.Bytes) }),
            static row => new Stored<Unit>(row.Key, unit, row.Revision, row.UpdatedAt, row.ByteCount, Optional(row.SchemaVersion)));

    protected internal override Fin<Execution<Seq<Stored<EncodedBytes>>>> ListDocumentValues(string collection, Page page)
        => PageOf(collection, page,
            static (IQueryable<CellRow<Stored<EncodedBytes>>> rows) => rows
                .Select(static row => new { row.Key, row.Revision, row.UpdatedAt, row.SchemaVersion, row.Codec, row.Json, row.Bytes }),
            static row => {
                EncodedBytes content = CellSql.Decode(row.Codec, row.Json, row.Bytes);
                return new Stored<EncodedBytes>(row.Key, content, row.Revision, row.UpdatedAt, content.Bytes.Length, Optional(row.SchemaVersion));
            });

    // --- [VALUES]

    protected internal override Fin<Execution<Option<(EncodedBytes Value, Revision Revision)>>> GetValue(string keyspace, string key)
        => Got<EncodedBytes, (EncodedBytes Value, Revision Revision)>(keyspace, key, static (row, content) => (content, row.Revision));

    protected internal override Fin<Execution<Revision>> SetValue(string keyspace, string key, EncodedBytes value, Option<Precondition> when, Option<NodaTime.Duration> expiry)
        => Put<EncodedBytes>(keyspace, key, value, None, expiry, when);

    protected internal override Fin<Execution<bool>> RemoveValue(string keyspace, string key, Option<Precondition> when) => Drop<EncodedBytes>(keyspace, key, when);

    protected internal override Fin<Execution<Seq<string>>> ScanValues(string keyspace, Page page)
        => PageOf(keyspace, page, static (IQueryable<CellRow<EncodedBytes>> rows) => rows.Select(static row => row.Key), identity);

    // --- [CELLS]

    private Fin<Execution<Seq<TResult>>> PageOf<TCell, TRow, TResult>(string scope, Page page,
        Func<IQueryable<CellRow<TCell>>, IQueryable<TRow>> project, Func<TRow, TResult> read, [CallerMemberName] string operation = "")
        => Session(SqlAccess.Read, (db, at) => IO.liftAsync(env => project(Paged<TCell>(db, scope, at, page, operation)).ToArrayAsync(env.Token))
            .Map(found => toSeq(found).Map(read).Strict()));

    private Fin<Execution<Option<T>>> Got<TCell, T>(string scope, string key, Func<CellRow<TCell>, EncodedBytes, T> read)
        => Session(SqlAccess.Read, (db, at) => IO
            .liftAsync(env => Cells<TCell>(db, scope, at).FirstOrDefaultAsync(row => row.Key == key, env.Token))
            .Map(found => Optional(found).Map(row => read(row, row.Content))));

    private Fin<Execution<Revision>> Put<TCell>(string scope, string key, EncodedBytes content, Option<int> version, Option<NodaTime.Duration> expiry, Option<Precondition> when)
        => (Pinned(when), Textual(content, (scope, key)))
            .Apply(static (pinned, json) => (pinned, json))
            .As()
            .Bind(stated => Session(SqlAccess.Write, (db, at) =>
                from next in IO.lift(() => Revision.Next(at))
                from count in Stored(
                    db,
                    new CellRow<TCell>(
                        scope,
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
                    : Unmet<TCell, Revision>(db, scope, key, at, when, IO.fail<Revision>(Fault.Of(StorageReason.Conflict, (Scope: scope, Key: key, When: when))))
                select revision));

    private static IO<int> Stored<TCell>(DataConnection db, CellRow<TCell> row, Option<Precondition> when, Option<Revision> pinned)
        => when.Match(
            Some: stated => stated switch {
                Precondition.Absent => IO.liftAsync(env => db.GetTable<CellRow<TCell>>().UpsertAsync(
                    row,
                    static spec => spec.Update(static update => update.When(static (stored, incoming) => stored.ExpiresAt <= incoming.UpdatedAt)),
                    env.Token)),
                Precondition.Exists or Precondition.Matching or Precondition.AtVersion => IO.liftAsync(env => Cells<TCell>(db, row.Scope, row.UpdatedAt, pinned, nameof(Put))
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

    private Fin<Execution<bool>> Drop<TCell>(string scope, string key, Option<Precondition> when)
        => from allowed in Precondition.Deleting(when)
           from pinned in Pinned(when)
           from plan in Session(
               SqlAccess.Write,
               (db, at) => IO.liftAsync(env => Cells<TCell>(db, scope, at, pinned).Where(row => row.Key == key).DeleteAsync(env.Token))
                   .Bind(count => count is 0
                       ? Unmet<TCell, bool>(db, scope, key, at, when, IO.pure(value: false))
                       : IO.pure(value: true)))
           select plan;

    private static IO<TResult> Unmet<TCell, TResult>(DataConnection db, string scope, string key, Instant at, Option<Precondition> when, IO<TResult> unconditioned)
        => when.Match(
            Some: rule => (rule switch {
                Precondition.Absent => IO.pure(StorageReason.Taken),
                Precondition.Exists => IO.pure(StorageReason.NotFound),
                Precondition.AtVersion => IO.pure(StorageReason.Unsupported),
                Precondition.Matching => IO.liftAsync(env => Cells<TCell>(db, scope, at).AnyAsync(row => row.Key == key, env.Token))
                    .Map(static present => present ? StorageReason.Conflict : StorageReason.NotFound),
            }).Bind(reason => IO.fail<TResult>(Fault.Of(reason, (Scope: scope, Key: key, When: when)))),
            None: () => unconditioned);

    private static Fin<Option<Revision>> Pinned(Option<Precondition> when)
        => Precondition.Revisioned(when).Map(_ => when.Bind(static rule => rule is Precondition.Matching match ? Some(match.Revision) : None));

    private static Fin<Option<string>> Textual<TKey>(EncodedBytes content, TKey key)
        => Some(content.Bytes)
            .Filter(_ => content.Kind == CodecKind.Json)
            .Traverse(bytes => Try.lift(() => s_json.GetString(bytes.Span)).Run().MapFail(error => Fault.Of(StorageReason.Invalid, (Key: key, content.Kind), inner: error)))
            .As();

    private static IQueryable<CellRow<TCell>> Cells<TCell>(DataConnection db, string scope, Instant at, Option<Revision> pinned = default, [CallerMemberName] string operation = "")
        => pinned.Fold(
            db.GetTable<CellRow<TCell>>().TagQuery(operation).Where(row => row.Scope == scope && (row.ExpiresAt == null || row.ExpiresAt > at)),
            static (rows, revision) => rows.Where(row => row.Revision == revision));

    private static IQueryable<CellRow<TCell>> Paged<TCell>(DataConnection db, string scope, Instant at, Page page, [CallerMemberName] string operation = "") {
        IQueryable<CellRow<TCell>> prefixed = page.Prefix.Fold(
            Cells<TCell>(db, scope, at, operation: operation),
            static (rows, prefix) => UpperBound(prefix).Fold(
                rows.Where(row => string.CompareOrdinal(row.Key, prefix) >= 0),
                static (bounded, upper) => bounded.Where(row => string.CompareOrdinal(row.Key, upper) < 0)));
        IQueryable<CellRow<TCell>> ordered = page.After.Fold(prefixed, static (rows, after) => rows.Where(row => string.CompareOrdinal(row.Key, after) > 0))
            .OrderBy(static row => row.Key);
        return page.Limit.Fold(ordered, static (rows, count) => rows.Take(count));

        static Option<string> UpperBound(string prefix) {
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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

file static class CellSql {
    internal static EncodedBytes Decode(CodecKind codec, string? json, byte[]? bytes) => new(codec, json is { } text ? Encoding.UTF8.GetBytes(text) : bytes ?? []);

    [Sql.Expression(ProviderName.PostgreSQL, "coalesce(octet_length({0}::text), octet_length({1}))::bigint", ServerSideOnly = true)]
    [Sql.Expression(ProviderName.SQLite, "octet_length(coalesce({0}, {1}))", ServerSideOnly = true)]
    internal static long ByteCount(string? json, byte[]? bytes) => throw new ServerSideOnlyException(nameof(ByteCount));
}
