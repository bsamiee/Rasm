using System.Buffers;
using System.Collections.Generic;
using System.Data;
using System.Data.Common;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Text;
using LinqToDB;
using LinqToDB.Data;
using LinqToDB.Mapping;
using Npgsql;
using Pgvector;
using Rasm.Storage.Records;
using Rasm.Traversals;

namespace Rasm.Databases.Postgres;

// --- [FORMATS] -------------------------------------------------------------------------

public enum CopyFormat {
    Binary,
    Csv,
    JsonLines,
    JsonArray,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class PostgresCopy {
    public static Operation<ulong> ImportBinary<T>(Func<NpgsqlBinaryImporter, CancellationToken, ValueTask> produce, Seq<ColumnRef<T>> columns = default) where T : class
        => ImportBinary((importer, _) => IO.liftVAsync(env => produce(importer, env.Token).ToUnit()), columns);

    public static Operation<ulong> ImportBinary<T>(IAsyncEnumerable<T> rows, Seq<ColumnRef<T>> columns = default) where T : class
        => ImportBinary((importer, selected) => {
            Seq<(ColumnDescriptor Column, Option<string> DataTypeName, bool Textual)> bindings = selected.Map(static column => {
                DbDataType type = column.GetDbDataType(completeDataType: true);
                Option<string> name = type.DbType switch {
                    { Length: > 0 } declared when declared.IndexOf('(', StringComparison.Ordinal) is >= 0 and var open
                        && declared.IndexOf(')', open, StringComparison.Ordinal) is var close && close > open
                        => Some((declared[..open].TrimEnd() + declared[(close + 1)..]).Trim()),
                    { Length: > 0 } declared => Some(declared.Trim()),
                    _ => type.DataType switch {
                        DataType.BinaryJson => Some("jsonb"),
                        DataType.Json => Some("json"),
                        _ => None,
                    },
                };
                return (column, name, type.DataType is DataType.Text or DataType.VarChar or DataType.NVarChar or DataType.Char or DataType.NChar);
            }).Strict();
            return IO.liftVAsync(env => rows.AggregateAsync(unit, (_, row, token) => RunRowAsync(row, token), env.Token));

            async ValueTask<Unit> RunRowAsync(T row, CancellationToken token) {
                await importer.StartRowAsync(token).ConfigureAwait(false);
                return await bindings.IterM(binding => IO.liftAsync(env => WriteBinaryCellAsync(
                    importer, binding.Column, binding.DataTypeName, binding.Textual, row, env.Token).ToUnit()))
                    .RunAsync(token).ConfigureAwait(false);
            }
        }, columns);

    private static Operation<ulong> ImportBinary<T>(Func<NpgsqlBinaryImporter, Seq<ColumnDescriptor>, IO<Unit>> produce, Seq<ColumnRef<T>> columns)
        where T : class
        => Operation.For<PostgresInterpreter, ulong>(Replay.Once, (postgres, scope) => BinaryColumns(postgres.Sources.Mapping, columns, forImport: true)
            .Bind(selected => {
                string command = $"COPY {PostgresSources.Named(selected.Entity)} ({PostgresSources.Listed(selected.Columns)}) FROM STDIN (FORMAT BINARY)";
                return postgres.Session(SqlAccess.Write, Imported, Some(IsolationLevel.ReadCommitted), scope);

                IO<ulong> Imported(DataConnection db)
                    => IO.liftAsync(env => db.OpenDbConnectionAsync(env.Token)).Bind(Import);

                IO<ulong> Import(DbConnection connection)
                    => IO.liftAsync(env => ((NpgsqlConnection)connection).BeginBinaryImportAsync(command, env.Token)).Using(Copied);

                IO<ulong> Copied(NpgsqlBinaryImporter importer)
                    => produce(importer, selected.Columns).Bind(_ => IO.liftVAsync(env => importer.CompleteAsync(env.Token)));
            }));

    public static Operation<TResult> ExportBinary<T, TResult>(Func<NpgsqlBinaryExporter, CancellationToken, ValueTask<TResult>> consume,
        Seq<ColumnRef<T>> columns = default) where T : class
        => Operation.For<PostgresInterpreter, TResult>(Replay.Once, (postgres, scope) => BinaryColumns(postgres.Sources.Mapping, columns, forImport: false)
            .Bind(selected => {
                string command = $"COPY {PostgresSources.Named(selected.Entity)} ({PostgresSources.Listed(selected.Columns)}) TO STDOUT (FORMAT BINARY)";
                return postgres.Session(SqlAccess.Read, db => IO.liftAsync(env => db.OpenDbConnectionAsync(env.Token))
                    .Map(static open => (NpgsqlConnection)open)
                    .Bind(connection => IO.liftAsync(env => connection.BeginBinaryExportAsync(command, env.Token)).Using(
                        exporter => IO.liftVAsync(env => consume(exporter, env.Token)),
                        static (exporter, outcome) => when(outcome.IsFail, IO.liftAsync(() => exporter.CancelAsync().ToUnit()).IfFail(static _ => unitIO))
                            .As()
                            .Ensuring(IO.liftVAsync(() => exporter.DisposeAsync().ToUnit())))),
                    scope: scope);
            }));

    public static Operation<TResult> ExportQuery<T, TResult>(Func<IDataContext, IQueryable<T>> query, Func<NpgsqlDataReader, CancellationToken, ValueTask<TResult>> consume)
        => Operation.For<PostgresInterpreter, TResult>(Replay.Once, (postgres, scope) => postgres.Session(SqlAccess.Read, db => IO
            .lift(() => query(db).ToSqlQuery(new SqlGenerationOptions { InlineParameters = false }))
            .Bind(compiled => IO.liftAsync(env => db.ExecuteReaderAsync(
                    compiled.Sql,
                    CommandType.Text,
                    CommandBehavior.SequentialAccess,
                    env.Token,
                    [.. compiled.Parameters]))
                .Using(reader => IO.lift(Optional(reader.Reader as NpgsqlDataReader).ToFin(Fault.Of(StorageReason.Invalid, typeof(T))))
                    .Bind(open => IO.liftVAsync(env => consume(open, env.Token))))),
            scope: scope));

    public static Operation<long> CopyJson<T>(Stream destination, Option<Filter<T>> where = default) where T : class
        => Operation.For<PostgresInterpreter, long>(Replay.Once, (postgres, scope) => where
            .Traverse(filter => filter.Predicate(postgres.Sources.Mapping)).As()
            .Bind(predicate => postgres.Session(SqlAccess.Read, db => predicate.Match(
                Some: filter => IO.lift(() => db.GetTable<T>().Where(filter).ToSqlQuery(new SqlGenerationOptions { InlineParameters = false }))
                    .Bind(query => StreamJsonExport(db, query, destination, array: false, countRows: true)),
                None: () => Exported(db, static rows => rows.GetTable<T>().AsQueryable(), CopyFormat.JsonLines, destination, static chunk => chunk.Span.Count((byte)'\n'))),
                scope: scope)));

    public static Operation<long> Copy<T>(Func<IDataContext, IQueryable<T>> query, Stream destination, CopyFormat format)
        => Operation.For<PostgresInterpreter, long>(Replay.Once, (postgres, scope) => Fault.Unless(Enum.IsDefined(format), StorageReason.Invalid, format)
            .Bind(_ => postgres.Session(SqlAccess.Read, db => Exported(db, query, format, destination, static chunk => chunk.Length), scope: scope)));

    private static Fin<(EntityDescriptor Entity, Seq<ColumnDescriptor> Columns)> BinaryColumns<T>(MappingSchema mapping, Seq<ColumnRef<T>> columns, bool forImport)
        where T : class {
        EntityDescriptor entity = mapping.GetEntityDescriptor(typeof(T));
        return (columns.IsEmpty
                ? toSeq(entity.Columns).Filter(column => !forImport || !column.SkipOnInsert).Strict()
                : columns.Traverse(column => entity.Described(column.MemberName)).As())
            .Bind(selected => Fault.Unless(
                    !selected.IsEmpty
                        && (!forImport || !selected.Exists(static column => column.SkipOnInsert))
                        && selected.Map(static column => column.ColumnName).ToFrozenSet(StringComparer.Ordinal).Count == selected.Count,
                    StorageReason.Invalid,
                    (Row: typeof(T), Columns: columns, ForImport: forImport))
                .Map(_ => (Entity: entity, Columns: selected)));
    }

    private static Task WriteBinaryCellAsync<T>(NpgsqlBinaryImporter importer, ColumnDescriptor column, Option<string> typeName, bool textual, T row, CancellationToken token) where T : class
        => column.GetProviderValue(row) switch {
            null or DBNull => importer.WriteNullAsync(token),
            object value => WrittenAsync(importer, typeName, textual, value, token),
        };

    private static Task WrittenAsync(NpgsqlBinaryImporter importer, Option<string> typeName, bool textual, object raw, CancellationToken token) {
        object unboxed = raw is Enum choice
            ? textual ? choice.ToString() : Convert.ChangeType(choice, Enum.GetUnderlyingType(choice.GetType()), CultureInfo.InvariantCulture)
            : raw;
        object normalized = unboxed switch {
            ReadOnlyMemory<float> embedding => new Vector(embedding),
            ImmutableArray<byte> bytes => ImmutableCollectionsMarshal.AsArray(bytes) ?? [],
            ushort value => (int)value,
            uint value when !typeName.Exists(static name => name.AsSpan(name.LastIndexOf('.', StringComparison.Ordinal) + 1) is var simple
                && (simple.Equals("oid", StringComparison.OrdinalIgnoreCase)
                    || simple.Equals("xid", StringComparison.OrdinalIgnoreCase)
                    || simple.Equals("cid", StringComparison.OrdinalIgnoreCase)
                    || simple.StartsWith("reg", StringComparison.OrdinalIgnoreCase))) => (long)value,
            ulong value when !typeName.Exists(static name => name.AsSpan(name.LastIndexOf('.', StringComparison.Ordinal) + 1) is var simple
                && (simple.Equals("xid8", StringComparison.OrdinalIgnoreCase)
                    || simple.Equals("pg_lsn", StringComparison.OrdinalIgnoreCase))) => (decimal)value,
            _ => unboxed,
        };
        return typeName.Match(
            Some: name => importer.WriteAsync(normalized, name, token),
            None: () => importer.WriteAsync(normalized, token));
    }

    private static IO<long> Exported<T>(DataConnection db, Func<IDataContext, IQueryable<T>> build, CopyFormat format, Stream destination,
        Func<ReadOnlyMemory<byte>, int> measure)
        => IO.lift(() => build(db).ToSqlQuery(new SqlGenerationOptions { InlineParameters = false })).Bind(query => (query.Parameters.Count is 0, format) switch {
            (true, _) => from connection in IO.liftAsync(env => db.OpenDbConnectionAsync(env.Token)).Map(static open => (NpgsqlConnection)open)
                         let options = format switch {
                             CopyFormat.Binary => "FORMAT binary",
                             CopyFormat.Csv => "FORMAT csv, HEADER, ENCODING 'UTF8'",
                             CopyFormat.JsonLines => "FORMAT json, ENCODING 'UTF8'",
                             CopyFormat.JsonArray => "FORMAT json, FORCE_ARRAY, ENCODING 'UTF8'",
                         }
                         let command = $"COPY ({query.Sql}) TO STDOUT ({options})"
                         from copied in format is CopyFormat.Binary
                             ? IO.liftAsync(env => connection.BeginRawBinaryCopyAsync(command, env.Token)).Using(exported => Copied(exported, destination, measure))
                             : IO.liftAsync(env => connection.BeginTextExportAsync(command, env.Token)).Using(exported => Copied(exported.BaseStream, destination, measure))
                         select copied,
            (false, CopyFormat.JsonLines) => StreamJsonExport(db, query, destination, array: false, countRows: false),
            (false, CopyFormat.JsonArray) => StreamJsonExport(db, query, destination, array: true, countRows: false),
            (false, CopyFormat.Binary or CopyFormat.Csv) => IO.fail<long>(Fault.Of(StorageReason.Unsupported,
                (Format: format, Row: typeof(T), Parameters: toSeq(query.Parameters).Map(static param => param.Name).Strict()))),
        });

    private static IO<long> StreamJsonExport(DataConnection db, QuerySql query, Stream destination, bool array, bool countRows)
        => IO.liftAsync(env => db.ExecuteReaderAsync(
                $"SELECT row_to_json(_r)::text FROM ({query.Sql}) AS _r", CommandType.Text, CommandBehavior.SequentialAccess, env.Token, [.. query.Parameters]))
            .Using(reader => IO.lift(() => new StreamWriter(destination, encoding: null, leaveOpen: true) { NewLine = "\n" })
                .Using(writer => IO.liftVAsync(env => WriteJsonAsync(reader.QueryToAsyncEnumerable<string>(), writer, array, countRows, env.Token))));

    private static async ValueTask<long> WriteJsonAsync(IAsyncEnumerable<string> rows, StreamWriter writer, bool array, bool countRows, CancellationToken token) {
        string open = array ? "[" : "";
        string close = array ? "]\n" : "";
        await writer.WriteAsync(open.AsMemory(), token).ConfigureAwait(false);
        long total = await rows.Index().AggregateAsync(countRows ? 0L : open.Length + (long)close.Length, AppendAsync, token).ConfigureAwait(false);
        await writer.WriteAsync(close.AsMemory(), token).ConfigureAwait(false);
        await writer.FlushAsync(token).ConfigureAwait(false);
        return total;

        async ValueTask<long> AppendAsync(long count, (int Index, string Item) row, CancellationToken rowToken) {
            string prefix = array && row.Index > 0 ? "," : "";
            string suffix = array ? "" : writer.NewLine;
            await writer.WriteAsync(prefix.AsMemory(), rowToken).ConfigureAwait(false);
            await writer.WriteAsync(row.Item.AsMemory(), rowToken).ConfigureAwait(false);
            await writer.WriteAsync(suffix.AsMemory(), rowToken).ConfigureAwait(false);
            return count + (countRows ? 1L : prefix.Length + (long)Encoding.UTF8.GetByteCount(row.Item) + suffix.Length);
        }
    }

    private static IO<long> Copied(Stream source, Stream destination, Func<ReadOnlyMemory<byte>, int> measure)
        => use(static () => MemoryPool<byte>.Shared.Rent()).Bind(chunk => +Monad.recur(0L, seen =>
            from read in IO.liftVAsync(env => source.ReadAsync(chunk.Memory, env.Token))
            from written in when(read > 0, IO.liftVAsync(env => destination.WriteAsync(chunk.Memory[..read], env.Token).ToUnit()))
            select read is 0 ? Next.Done<long, long>(seen) : Next.Loop<long, long>(seen + measure(chunk.Memory[..read])))).Bracket();
}
