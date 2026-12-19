using System.Buffers;
using System.Collections.Generic;
using System.Data;
using System.Data.Common;
using System.Globalization;
using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization.Metadata;
using JasperFx;
using JasperFx.Events;
using JasperFx.Events.Daemon;
using JasperFx.Events.Projections;
using JasperFx.Events.Tags;
using LinqToDB;
using LinqToDB.Data;
using LinqToDB.DataProvider;
using LinqToDB.DataProvider.PostgreSQL;
using LinqToDB.Mapping;
using LinqToDB.SqlQuery;
using Marten;
using Marten.Events;
using Marten.Events.Daemon.Coordination;
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Logging.Abstractions;
using NodaTime;
using Npgsql;
using NpgsqlTypes;
using Pgvector;
using Rasm.Data.Records;
using Rasm.Traversals;
using Weasel.Core;
using Weasel.Postgresql;

namespace Rasm.Data.Server.Postgres;

// --- [TYPES] ---------------------------------------------------------------------------

public enum RepackMode {
    Concurrent,
    Exclusive,
}

public enum ConflictAction {
    Update,
    Select,
}

public enum WalPosition {
    StandbyReplay,
    StandbyWrite,
    StandbyFlush,
    PrimaryFlush,
}

public enum CopyFormat {
    Binary,
    Csv,
    JsonLines,
    JsonArray,
}

// --- [MODELS] --------------------------------------------------------------------------

public readonly union PostgresSource(string, NpgsqlDataSource);

public readonly union DecisionTarget(StreamKey, EventTagQuery);

internal readonly record struct WalFence(long SystemId, int TimelineId, NpgsqlLogSequenceNumber Lsn);

public sealed record PostgresConnections(PostgresSource Direct, Option<PostgresSource> Pooled = default, Option<PostgresSource> Read = default) {
    public Option<string> Replication { get; init; }

    internal Fin<string> Subscriber(string application)
        => (Replication || Direct switch { string connection => Some(connection), NpgsqlDataSource => Option<string>.None })
            .ToFin(Fault.Of(DataReason.Invalid, (Member: nameof(Replication), Direct: typeof(NpgsqlDataSource))))
            .Bind(connection => Try.lift(() => new NpgsqlConnectionStringBuilder(connection) { ApplicationName = application }).Run()
                .MapFail(error => Fault.Of(DataReason.Invalid, nameof(Replication), inner: error)))
            .Map(static settings => settings.Host?.Contains(',', StringComparison.Ordinal) is true
                ? new NpgsqlConnectionStringBuilder(settings.ConnectionString) { TargetSessionAttributes = "primary" }.ConnectionString
                : settings.ConnectionString);
}

public sealed record PostgresLimits {
    public NodaTime.Duration Statement { get; init; } = NodaTime.Duration.FromSeconds(30);
    public NodaTime.Duration Lock { get; init; } = NodaTime.Duration.FromSeconds(5);
    public NodaTime.Duration IdleInTransaction { get; init; } = NodaTime.Duration.FromSeconds(30);
    public NodaTime.Duration Transaction { get; init; } = NodaTime.Duration.FromMinutes(1);
}

public sealed record PostgresAddress(PostgresConnections Connections) : StoreAddress {
    private const int MinimumServerMajor = 19;
    private static readonly ReadOnlyMemory<byte> s_openArray = "["u8.ToArray();
    private static readonly ReadOnlyMemory<byte> s_comma = ","u8.ToArray();
    private static readonly ReadOnlyMemory<byte> s_newline = "\n"u8.ToArray();
    private static readonly ReadOnlyMemory<byte> s_closeArray = "]\n"u8.ToArray();

    // --- [STORE]

    public Option<StoreSchema> Schema { get; init; }
    public string DatabaseSchema { get; init; } = "store";
    public Option<string> ApplicationRole { get; init; }
    public PostgresLimits Limits { get; init; } = new();
    public Option<JsonSerializerOptions> JsonOptions { get; init; }
    public Option<TimeProvider> Clock { get; init; }
    internal Option<ILoggerFactory> Loggers { get; init; }

    // --- [EVENTS]

    public StreamIdentity StreamIdentity { get; init; }
    public Seq<Type> EventTypes { get; init; }
    public Seq<Func<IEventStoreOptions, ITagTypeRegistration>> EventTagTypes { get; init; }
    public Seq<(IProjectionSource<IDocumentOperations, IQuerySession> Projection, ProjectionLifecycle Lifecycle)> Projections { get; init; }
    public Option<DaemonMode> Daemon { get; init; }

    internal Option<DaemonMode> Coordinator => Daemon.Filter(static mode => mode is DaemonMode.Solo or DaemonMode.HotCold);

    internal Seq<Type> AsyncProjections => Projections.Filter(static row => row.Lifecycle is ProjectionLifecycle.Async).Map(static row => row.Projection.GetType());

    internal NpgsqlDataSource DataSource(string connection, SqlAccess access) {
        string name = $"{DatabaseSchema} {access}";
        NpgsqlConnectionStringBuilder defaults = access switch {
            SqlAccess.Direct => new() { ApplicationName = name, KeepAlive = 30, MaxAutoPrepare = 64 },
            SqlAccess.Write => new() { ApplicationName = name, MaxAutoPrepare = 0 },
            SqlAccess.Read => new() { ApplicationName = name, MaxAutoPrepare = 64 },
        };
        NpgsqlDataSourceBuilder builder = new($"{defaults.ConnectionString};{connection}") { Name = name };
        _ = builder.UseVector();
        return Loggers
            .Fold(
                JsonOptions.Fold(
                    builder.UseNodaTime().UsePhysicalConnectionInitializer(
                        static opened => _ = ValidateServerVersion(opened.PostgreSqlVersion).ThrowIfFail(),
                        static opened => ValidateServerVersion(opened.PostgreSqlVersion).Match(
                            Succ: static _ => Task.CompletedTask,
                            Fail: static error => Task.FromException(error.ToException()))),
                    static (held, options) => held.ConfigureJsonOptions(options)),
                static (held, loggers) => held.UseLoggerFactory(loggers))
            .Build();
    }

    public static Fin<Unit> ValidateServerVersion(Version actual)
        => Fault.Unless(actual.Major >= MinimumServerMajor, DataReason.Unsupported, (ServerVersion: actual, MinimumMajor: MinimumServerMajor));

    public static Operation<Option<TState>> Aggregate<TState>(StreamKey stream, Option<long> atVersion = default) where TState : class
        => Operation.For<PostgresInterpreter, Option<TState>>(Replay.Idempotent, (postgres, scope) => postgres.Evented(
            SqlAccess.Read,
            (_, session, _) => atVersion.Match(
                Some: version => IO.liftAsync(env => stream.Switch(state: (session.Events, Version: version, env.Token),
                    guid: static (state, id) => state.Events.AggregateStreamAsync<TState>(id, state.Version, token: state.Token),
                    @string: static (state, key) => state.Events.AggregateStreamAsync<TState>(key, state.Version, token: state.Token))),
                None: () => IO.liftVAsync(env => stream.Switch(state: (session.Events, env.Token),
                    guid: static (state, id) => state.Events.FetchLatest<TState>(id, state.Token),
                    @string: static (state, key) => state.Events.FetchLatest<TState>(key, state.Token))))
                .Map(Optional),
            stream,
            scope));

    /// <summary>Writes the latest aggregate as JSON and returns whether it was found.</summary>
    public static Operation<bool> StreamLatestJson<TState>(StreamKey stream, Stream destination) where TState : class
        => Operation.For<PostgresInterpreter, bool>(Replay.Once, (postgres, scope) => postgres.Evented(SqlAccess.Read,
            (_, session, _) => IO.liftAsync(env => stream.Switch(state: (session.Events, Destination: destination, env.Token),
                guid: static (state, id) => state.Events.StreamLatestJson<TState>(id, state.Destination, state.Token),
                @string: static (state, key) => state.Events.StreamLatestJson<TState>(key, state.Destination, state.Token))), stream, scope));

    public static Operation<Option<StreamReceipt>> Decide<TState, TEvent>(DecisionTarget target, Func<Option<TState>, Fin<Seq<TEvent>>> decide)
        where TState : class where TEvent : class
        => Operation.For<PostgresInterpreter, Option<StreamReceipt>>(Replay.Atomic, (postgres, scope) => postgres.Evented(
            SqlAccess.Write,
            (_, session, at) => Decided(session, target, decide, at),
            target switch { StreamKey stream => Some(stream), EventTagQuery => None },
            scope));

    private static IO<Option<StreamReceipt>> Decided<TState, TEvent>(IDocumentSession session, DecisionTarget target, Func<Option<TState>, Fin<Seq<TEvent>>> decide,
        Instant at) where TState : class where TEvent : class
        => from read in target switch {
            StreamKey stream => IO
                .liftAsync(env => stream.Switch(state: (session.Events, env.Token),
                    guid: static (state, id) => state.Events.FetchForWriting<TState>(id, state.Token),
                    @string: static (state, key) => state.Events.FetchForWriting<TState>(key, state.Token)))
                .Map<(Option<TState> State, Action<IEnumerable<object>> Append)>(static writing => (Optional(writing.Aggregate), writing.AppendMany)),
            EventTagQuery query => IO
                .liftAsync(env => session.Events.FetchForWritingByTags<TState>(query, env.Token))
                .Map<(Option<TState> State, Action<IEnumerable<object>> Append)>(static boundary => (Optional(boundary.Aggregate), boundary.AppendMany)),
        }
           from decided in IO.lift(decide(read.State))
           from built in IO.lift(() => PostgresInterpreter.Built(session, decided, [], at))
           from appended in when(built is not [], IO.lift(() => read.Append(built)))
           from saved in IO.liftAsync(env => session.SaveChangesAsync(env.Token).ToUnit())
           select toSeq(built).Last.Map(PostgresInterpreter.Receipt);

    public static Operation<Unit> WaitForProjections(long highWaterSequence, NodaTime.Duration timeout)
        => Operation.For<PostgresInterpreter, Unit>(Replay.Idempotent, (postgres, scope) => postgres.Session(
            SqlAccess.Direct,
            (db, _) =>
                from waited in IO.liftAsync(env => postgres.Sources.Events.WaitForProjectionsAsync(
                    new EventStorePosition(DatabaseIdentifier: null, TenantId: null, highWaterSequence), [.. postgres.Sources.Address.AsyncProjections],
                    timeout.ToTimeSpan(), env.Token))
                from reached in guard<Error>(waited.Reached, () => Fault.Of(DataReason.Unavailable, (highWaterSequence, waited.Status)))
                from noted in postgres.Noted(db)
                select noted,
            scope: scope));

    public static Operation<Unit> RebuildProjection<TProjection>() where TProjection : IProjectionSource<IDocumentOperations, IQuerySession>
        => Operation.For<PostgresInterpreter, Unit>(Replay.Idempotent, static (postgres, scope) => postgres.Session(
            SqlAccess.Direct,
            (db, _) => postgres.Sources.Daemon
                .Match(
                    Some: static coordinator => IO.lift(coordinator.DaemonForMainDatabase).Bind(Rebuilt<TProjection>),
                    None: () => use(IO.liftVAsync(() => postgres.Sources.Events.BuildProjectionDaemonAsync())).Bind(Rebuilt<TProjection>).Bracket())
                .Bind(_ => postgres.Noted(db)),
            scope: scope));

    internal Fin<Unit> Identified(StreamKey stream) => Fault.Unless(stream.IsGuid == (StreamIdentity is StreamIdentity.AsGuid), DataReason.Invalid, (Stream: stream, Identity: StreamIdentity));

    private static IO<Unit> Rebuilt<TProjection>(IProjectionDaemon daemon) => IO.liftAsync(env => daemon.RebuildProjectionAsync<TProjection>(env.Token).ToUnit());

    // --- [REPLICAS]

    public static Operation<NpgsqlLogSequenceNumber> CurrentLsn()
        => Operation.For<PostgresInterpreter, NpgsqlLogSequenceNumber>(Replay.Idempotent, static (postgres, scope) => postgres.Session(
            SqlAccess.Direct, static (db, _) => PostgresInterpreter.Position(db), scope: scope));

    public static Operation<Unit> WaitForLsn(NpgsqlLogSequenceNumber lsn, NodaTime.Duration timeout, WalPosition position = WalPosition.StandbyReplay)
        => Operation.For<PostgresInterpreter, Unit>(Replay.Once, (postgres, scope) => Fault
            .Unless(timeout.TotalMilliseconds is >= 1d and <= int.MaxValue && Enum.IsDefined(position), DataReason.Invalid, (Lsn: lsn, Timeout: timeout, Position: position))
            .Bind(_ => postgres.WaitForPosition(lsn, timeout, position, scope)));

    // --- [TABLES]

    public static Operation<Unit> Repack<T>(RepackMode mode) where T : class
        => Operation.For<PostgresInterpreter, Unit>(Replay.Idempotent, (postgres, scope) => postgres.Locked(
            (db, _) =>
                from watched in mode switch {
                    RepackMode.Exclusive => IO.pure(value: false),
                    RepackMode.Concurrent => PostgresInterpreter.Scalar<bool>(
                        db,
                        "SELECT EXISTS (SELECT 1 FROM pg_stat_activity WHERE datname = current_database() AND backend_type = 'client backend'"
                        + " AND backend_xmin IS NOT NULL AND pid <> pg_backend_pid())"),
                }
                from unseen in guard<Error>(!watched, () => Fault.Of(DataReason.Unavailable, (Row: typeof(T), Mode: mode)))
                let table = PostgresSources.Named(postgres.Sources.Mapping.GetEntityDescriptor(typeof(T))).ToString()
                from targets in IO.liftAsync(env => db.QueryToArrayAsync<string>(
                    "SELECT oid::regclass::text FROM pg_class WHERE oid = to_regclass(@table) AND relkind = 'r'"
                    + " UNION SELECT relid::regclass::text FROM pg_partition_tree(to_regclass(@table)) WHERE isleaf",
                    env.Token,
                    new DataParameter("table", table)))
                from present in guard<Error>(targets.Length > 0, () => Fault.Of(DataReason.SchemaBlocked, (Row: typeof(T), Table: table)))
                let options = mode switch { RepackMode.Concurrent => "CONCURRENTLY, ANALYZE", RepackMode.Exclusive => "ANALYZE" }
                from packed in toSeq(targets).MapM(target => PostgresInterpreter.Run(db, $"REPACK ({options}) {target}"))
                select unit,
            scope));

    /// <summary>Streams rows into PostgreSQL using binary COPY and completes only after the producer succeeds.</summary>
    public static Operation<ulong> ImportBinary<T>(Func<NpgsqlBinaryImporter, CancellationToken, ValueTask> produce, Seq<ColumnRef<T>> columns = default) where T : class
        => Operation.For<PostgresInterpreter, ulong>(Replay.Once, (postgres, scope) => BinaryColumns(postgres.Sources.Mapping, columns, forImport: true)
            .Bind(selected => {
                string command = $"COPY {PostgresSources.Named(selected.Entity)} ({PostgresSources.Listed(selected.Columns)}) FROM STDIN (FORMAT BINARY)";
                return postgres.Session(SqlAccess.Write, db => IO.liftAsync(env => db.OpenDbConnectionAsync(env.Token))
                    .Map(static open => (NpgsqlConnection)open)
                    .Bind(connection => IO.liftAsync(env => connection.BeginBinaryImportAsync(command, env.Token)).Using(importer =>
                        IO.liftVAsync(env => produce(importer, env.Token).ToUnit())
                            .Bind(_ => IO.liftVAsync(env => {
                                env.Token.ThrowIfCancellationRequested();
                                return importer.CompleteAsync(env.Token);
                            })))),
                    Some(IsolationLevel.ReadCommitted), scope);
            }));

    /// <summary>Streams mapped entities into PostgreSQL using binary COPY and completes only after enumeration succeeds.</summary>
    public static Operation<ulong> ImportBinary<T>(IAsyncEnumerable<T> rows, Seq<ColumnRef<T>> columns = default) where T : class
        => Operation.For<PostgresInterpreter, ulong>(Replay.Once, (postgres, scope) => BinaryColumns(postgres.Sources.Mapping, columns, forImport: true)
            .Bind(selected => {
                string command = $"COPY {PostgresSources.Named(selected.Entity)} ({PostgresSources.Listed(selected.Columns)}) FROM STDIN (FORMAT BINARY)";
                Seq<(ColumnDescriptor Column, Option<string> DataTypeName, bool Textual)> bindings = selected.Columns
                    .Map(static column => {
                        DbDataType dbType = column.GetDbDataType(completeDataType: true);
                        bool textual = dbType.DataType is DataType.Text or DataType.VarChar or DataType.NVarChar or DataType.Char or DataType.NChar;
                        return (Column: column, DataTypeName: BinaryTypeName(dbType), Textual: textual);
                    })
                    .Strict();
                return postgres.Session(SqlAccess.Write, db => IO.liftAsync(env => db.OpenDbConnectionAsync(env.Token))
                    .Map(static open => (NpgsqlConnection)open)
                    .Bind(connection => IO.liftAsync(env => connection.BeginBinaryImportAsync(command, env.Token)).Using(importer =>
                        IO.liftVAsync(async env => {
                            await foreach (T row in rows.WithCancellation(env.Token).ConfigureAwait(false)) {
                                await importer.StartRowAsync(env.Token).ConfigureAwait(false);
                                foreach ((ColumnDescriptor column, Option<string> typeName, bool textual) in bindings)
                                    await WriteBinaryCellAsync(importer, column, typeName, textual, row, env.Token).ConfigureAwait(false);
                            }

                            env.Token.ThrowIfCancellationRequested();
                            return await importer.CompleteAsync(env.Token).ConfigureAwait(false);
                        }))),
                    Some(IsolationLevel.ReadCommitted), scope);
            }));

    /// <summary>Streams a table out of PostgreSQL using binary COPY while keeping the connection alive for the consumer.</summary>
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

    /// <summary>Streams a parameterized server query through an active NpgsqlDataReader without ad-hoc literal formatting.</summary>
    public static Operation<TResult> ExportQuery<T, TResult>(Func<IDataContext, IQueryable<T>> query, Func<NpgsqlDataReader, CancellationToken, ValueTask<TResult>> consume)
        => Operation.For<PostgresInterpreter, TResult>(Replay.Once, (postgres, scope) => postgres.Session(SqlAccess.Read, db => IO
            .lift(() => query(db).ToSqlQuery(new SqlGenerationOptions { InlineParameters = false }))
            .Bind(compiled => IO.liftAsync(env => db.ExecuteReaderAsync(
                    compiled.Sql,
                    CommandType.Text,
                    CommandBehavior.SequentialAccess,
                    env.Token,
                    [.. compiled.Parameters]))
                .Using(reader => IO.lift(Optional(reader.Reader as NpgsqlDataReader).ToFin(Fault.Of(DataReason.Invalid, typeof(T))))
                    .Bind(open => IO.liftVAsync(env => consume(open, env.Token))))),
            scope: scope));

    /// <summary>Writes UTF-8 JSON lines to the supplied stream and returns the number of records.</summary>
    public static Operation<long> CopyJson<T>(Stream destination, Option<Filter<T>> where = default) where T : class
        => Operation.For<PostgresInterpreter, long>(Replay.Once, (postgres, scope) => where
            .Traverse(filter => filter.Predicate(postgres.Sources.Mapping)).As()
            .Bind(predicate => postgres.Session(SqlAccess.Read, db => predicate.Match(
                Some: filter => IO.lift(() => db.GetTable<T>().Where(filter).ToSqlQuery(new SqlGenerationOptions { InlineParameters = false }))
                    .Bind(query => StreamJsonExport(db, query, destination, array: false, countRows: true)),
                None: () => Exported(db, static rows => rows.GetTable<T>().AsQueryable(), CopyFormat.JsonLines, destination, static chunk => chunk.Span.Count((byte)'\n'))),
                scope: scope)));

    /// <summary>Writes PostgreSQL COPY output for a query and returns the number of bytes written.</summary>
    public static Operation<long> Copy<T>(Func<IDataContext, IQueryable<T>> query, Stream destination, CopyFormat format)
        => Operation.For<PostgresInterpreter, long>(Replay.Once, (postgres, scope) => Fault.Unless(Enum.IsDefined(format), DataReason.Invalid, format)
            .Bind(_ => postgres.Session(SqlAccess.Read, db => Exported(db, query, format, destination, static chunk => chunk.Length), scope: scope)));

    public static Operation<Seq<(Option<T> Old, T New)>> UpsertReturning<T>(Seq<T> rows, Seq<ColumnRef<T>> conflictColumns, ConflictAction onConflict) where T : class
        => Operation.For<PostgresInterpreter, Seq<(Option<T> Old, T New)>>(Replay.Atomic, (postgres, scope) => {
            EntityDescriptor entity = postgres.Sources.Mapping.GetEntityDescriptor(typeof(T));
            return from keys in conflictColumns.Traverse(column => entity.Described(column.MemberName)).As()
                   from stated in Fault.Unless(!keys.IsEmpty && !keys.Exists(static key => key.SkipOnInsert)
                       && keys.Map(static key => key.ColumnName).ToFrozenSet(StringComparer.Ordinal).Count == keys.Count && Enum.IsDefined(onConflict),
                       DataReason.Invalid, (Row: typeof(T), ConflictColumns: conflictColumns, OnConflict: onConflict))
                   from plan in postgres.Session(SqlAccess.Write, (db, _) => Returned(db, rows, keys, onConflict), Some(IsolationLevel.ReadCommitted), scope)
                   select plan;
        });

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
                    DataReason.Invalid,
                    (Row: typeof(T), Columns: columns, ForImport: forImport))
                .Map(_ => (Entity: entity, Columns: selected)));
    }

    private static Option<string> BinaryTypeName(DbDataType dbType) {
        if (dbType.DbType is { Length: > 0 } name) {
            int open = name.IndexOf('(', StringComparison.Ordinal);
            int close = open >= 0 ? name.IndexOf(')', open) : -1;
            return Some(open >= 0 && close > open ? $"{name[..open].TrimEnd()}{name[(close + 1)..]}".Trim() : name.Trim());
        }

        return dbType.DataType switch {
            DataType.BinaryJson => Some("jsonb"),
            DataType.Json => Some("json"),
            _ => None,
        };
    }

    private static Task WriteBinaryCellAsync<T>(NpgsqlBinaryImporter importer, ColumnDescriptor column, Option<string> typeName, bool textual, T row, CancellationToken token) {
        object? raw = column.GetProviderValue(row);
        if (raw is null or DBNull)
            return importer.WriteNullAsync(token);

        object unboxed = raw is Enum choice
            ? textual ? choice.ToString() : Convert.ChangeType(choice, Enum.GetUnderlyingType(choice.GetType()), CultureInfo.InvariantCulture)
            : raw;
        object normalized = unboxed switch {
            ReadOnlyMemory<float> embedding => new Vector(embedding),
            ImmutableArray<byte> bytes => ImmutableCollectionsMarshal.AsArray(bytes) ?? [],
            ushort value => (int)value,
            uint value when !typeName.Exists(static name => name.AsSpan(name.LastIndexOf('.') + 1) is var simple
                && (simple.Equals("oid", StringComparison.OrdinalIgnoreCase)
                    || simple.Equals("xid", StringComparison.OrdinalIgnoreCase)
                    || simple.Equals("cid", StringComparison.OrdinalIgnoreCase)
                    || simple.StartsWith("reg", StringComparison.OrdinalIgnoreCase))) => (long)value,
            ulong value when !typeName.Exists(static name => name.AsSpan(name.LastIndexOf('.') + 1) is var simple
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
        => IO.lift(() => build(db).ToSqlQuery(new SqlGenerationOptions { InlineParameters = false })).Bind(query => (query.Parameters.Count, format) switch {
            (0, _) => from connection in IO.liftAsync(env => db.OpenDbConnectionAsync(env.Token)).Map(static open => (NpgsqlConnection)open)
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
            (> 0, CopyFormat.JsonLines) => StreamJsonExport(db, query, destination, array: false, countRows: false),
            (> 0, CopyFormat.JsonArray) => StreamJsonExport(db, query, destination, array: true, countRows: false),
            (> 0, CopyFormat.Binary or CopyFormat.Csv) => IO.fail<long>(Fault.Of(DataReason.Unsupported,
                (Format: format, Row: typeof(T), Parameters: toSeq(query.Parameters).Map(static param => param.Name).Strict()))),
        });

    private static IO<long> StreamJsonExport(DataConnection db, QuerySql query, Stream destination, bool array, bool countRows) {
        string sql = $"SELECT row_to_json(_r)::text FROM ({query.Sql}) AS _r";
        return IO.liftAsync(env => db.ExecuteReaderAsync(sql, CommandType.Text, CommandBehavior.SequentialAccess, env.Token, [.. query.Parameters])).Using(reader =>
            IO.lift(Optional(reader.Reader).ToFin(Fault.Of(DataReason.Invalid, nameof(StreamJsonExport)))).Bind(open => IO.liftVAsync(async env => {
                long rows = 0L;
                long bytes = 0L;
                if (array) {
                    await destination.WriteAsync(s_openArray, env.Token).ConfigureAwait(false);
                    bytes += s_openArray.Length;
                }

                while (await open.ReadAsync(env.Token).ConfigureAwait(false)) {
                    if (array && rows > 0L) {
                        await destination.WriteAsync(s_comma, env.Token).ConfigureAwait(false);
                        bytes += s_comma.Length;
                    }

                    string line = await open.GetFieldValueAsync<string>(0, env.Token).ConfigureAwait(false);
                    byte[] encoded = Encoding.UTF8.GetBytes(line);
                    await destination.WriteAsync(encoded, env.Token).ConfigureAwait(false);
                    bytes += encoded.Length;
                    if (!array) {
                        await destination.WriteAsync(s_newline, env.Token).ConfigureAwait(false);
                        bytes += s_newline.Length;
                    }

                    rows += 1L;
                }

                if (array) {
                    await destination.WriteAsync(s_closeArray, env.Token).ConfigureAwait(false);
                    bytes += s_closeArray.Length;
                }

                return countRows ? rows : bytes;
            })));
    }

    private static IO<long> Copied(Stream source, Stream destination, Func<ReadOnlyMemory<byte>, int> measure)
        => use(static () => MemoryPool<byte>.Shared.Rent()).Bind(chunk => +Monad.recur(0L, seen =>
            from read in IO.liftVAsync(env => source.ReadAsync(chunk.Memory, env.Token))
            from written in when(read > 0, IO.liftVAsync(env => destination.WriteAsync(chunk.Memory[..read], env.Token).ToUnit()))
            select read is 0 ? Next.Done<long, long>(seen) : Next.Loop<long, long>(seen + measure(chunk.Memory[..read])))).Bracket();

    private static IO<Seq<(Option<T> Old, T New)>> Returned<T>(DataConnection db, Seq<T> rows, Seq<ColumnDescriptor> keys, ConflictAction action) where T : class {
        Upsert<T> upsert = new(db, keys);
        Option<string> update = action switch {
            ConflictAction.Select => None,
            ConflictAction.Update => upsert.Overwriting,
        };
        return update.Match(
                Some: clause => upsert
                    .Into(rows, Some(clause), operation: nameof(UpsertReturning))
                    .MapM(statement => Updated<T>(db, statement.Sql, statement.Cells)),
                None: () => upsert
                    .Into(rows, Some("DO SELECT"), Some("RETURNING WITH (OLD AS o, NEW AS n) o IS DISTINCT FROM NULL AS _existed, n.*"), nameof(UpsertReturning))
                    .MapM(statement => ReadRows<T, (Option<T> Old, T New)>(
                        db, statement.Sql, statement.Cells, static (open, row) => (open.GetFieldValue<bool>(0) ? Some(row) : None, row))))
            .Map(static chunks => chunks.Flatten());
    }

    private static IO<Seq<(Option<T> Old, T New)>> Updated<T>(DataConnection db, string insert, DataParameter[] cells) where T : class
        => ReadRows<T, (long Place, bool Fresh, T Row)>(
                db,
                $"WITH written AS ({insert} RETURNING WITH (OLD AS o, NEW AS n) o AS was, n AS now),"
                + " numbered AS (SELECT row_number() OVER () AS place, written.* FROM written)"
                + " SELECT place AS _place, half.fresh AS _fresh, (half.side).*"
                + " FROM numbered CROSS JOIN LATERAL (VALUES (false, was), (true, now)) AS half(fresh, side)"
                + " WHERE half.fresh OR was IS DISTINCT FROM NULL",
                cells,
                static (open, row) => (open.GetFieldValue<long>(0), open.GetFieldValue<bool>(1), row))
            .Map(static halves => toSeq(halves.AsEnumerable().GroupBy(static half => half.Place)
                .Select(static pair => (
                    Old: toSeq(pair).Find(static half => !half.Fresh).Map(static half => half.Row),
                    New: pair.Single(static half => half.Fresh).Row))).Strict());

    private static IO<Seq<TOut>> ReadRows<TRow, TOut>(DataConnection db, string sql, DataParameter[] cells, Func<DbDataReader, TRow, TOut> read) where TRow : class
        => IO.liftAsync(env => db.ExecuteReaderAsync(sql, env.Token, cells)).Using(reader =>
            from open in IO.lift(Optional(reader.Reader).ToFin(Fault.Of(DataReason.Invalid, typeof(TRow))))
            from rows in IO.liftVAsync(env => reader.QueryToAsyncEnumerable<TRow>().Select(row => read(open, row)).ToArrayAsync(env.Token))
            select toSeq(rows).Strict());

    // --- [LIFECYCLE]

    protected override IO<StoreInterpreter> Connect(IO<Instant> now) => PostgresSources.Open(this, now).Map(StoreInterpreter (sources) => new PostgresInterpreter(now, sources, None));
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class ScopedTimeProvider(TimeProvider fallback) : TimeProvider {
    private readonly AsyncLocal<DateTimeOffset?> _current = new();

    public override DateTimeOffset GetUtcNow() => _current.Value ?? fallback.GetUtcNow();

    internal IO<T> Run<T>(Instant at, IO<T> work)
        => IO.liftVAsync(async env => {
            DateTimeOffset? prior = _current.Value;
            _current.Value = at.ToDateTimeOffset();
            try {
                return await work.RunAsync(env).ConfigureAwait(false);
            } finally {
                _current.Value = prior;
            }
        });
}

internal sealed record PostgresSources(PostgresAddress Address, StoreSchema Schema, MappingSchema Mapping, DataOptions Options, SqlDialect Dialect, NpgsqlDataSource Direct,
    NpgsqlDataSource Pooled, NpgsqlDataSource Read, Option<NpgsqlDataSource> Standby, IDocumentStore Events, ScopedTimeProvider Clock, Option<ProjectionCoordinator> Daemon,
    PostgresListener Notices, IO<Unit> Close)
    : IAsyncDisposable {
    private const int MaxIdentifierBytes = 63;
    private static readonly SearchValues<char> s_slot = SearchValues.Create("abcdefghijklmnopqrstuvwxyz0123456789_");
    private static readonly MappingSchema s_scalars = new();

    static PostgresSources() {
        Seq<(Type Type, DataType Kind, string? Db)> scalars = [
            (typeof(char), DataType.Text, null), (typeof(double), DataType.Double, "double precision"),
            (typeof(Instant), DataType.DateTimeOffset, null), (typeof(OffsetDateTime), DataType.DateTimeOffset, null),
            (typeof(LocalDateTime), DataType.DateTime2, null), (typeof(LocalDate), DataType.Date, null),
            (typeof(LocalTime), DataType.Time, "time without time zone"), (typeof(NodaTime.Duration), DataType.Interval, null),
            (typeof(Interval), DataType.Udt, "tstzrange"), (typeof(DateInterval), DataType.Udt, "daterange"),
            (typeof(NpgsqlTid), DataType.Udt, "tid"), (typeof(NpgsqlLogSequenceNumber), DataType.Udt, "pg_lsn"),
            (typeof(Vector), DataType.Udt, "vector"), (typeof(HalfVector), DataType.Udt, "halfvec"),
            (typeof(SparseVector), DataType.Udt, "sparsevec"), (typeof(ReadOnlyMemory<float>), DataType.Udt, "vector"),
        ];
        _ = scalars.Iter(static row => s_scalars.AddScalarType(row.Type, new SqlDataType(new DbDataType(row.Type, row.Kind, row.Db))));
        _ = s_scalars
            .SetConverter<Period, NodaTime.Duration>(static period => period.ToDuration())
            .SetConverter<Instant, OffsetDateTime>(static at => at.WithOffset(Offset.Zero))
            .SetConverter<ReadOnlyMemory<float>, DataParameter>(static embedding => new DataParameter(name: null, new Vector(embedding), DataType.Undefined))
            .SetConverter<Vector, ReadOnlyMemory<float>>(static embedding => embedding.Memory);
    }

    internal static IDataProvider Provider { get; } = PostgreSQLTools.GetDataProvider(PostgreSQLVersion.v19);
    internal Atom<Option<WalFence>> Written { get; } = Atom(Option<WalFence>.None);
    internal bool Replicated => Standby.IsSome;

    internal NpgsqlDataSource this[SqlAccess access]
        => access switch {
            SqlAccess.Read => Read,
            SqlAccess.Write => Pooled,
            SqlAccess.Direct => Direct,
        };

    // --- [LIFECYCLE]

    internal static IO<PostgresSources> Open(PostgresAddress address, IO<Instant> now)
        => IO.lift(static () => Atom(IO.pure(unit))).Using(release => {
            IO<T> Own<T>(Func<T> create) where T : IAsyncDisposable
                => IO.lift(create).Bind(resource => release.SwapIO(rest => IO.liftVAsync(() => resource.DisposeAsync().ToUnit()).Ensuring(rest)).Map(_ => resource));

            IO<ProjectionCoordinator> Started(IDocumentStore events)
                => from coordinator in Own(() => new ProjectionCoordinator(events, address.Loggers.Match(
                       Some: static factory => factory.CreateLogger<ProjectionCoordinator>(),
                       None: static () => NullLogger<ProjectionCoordinator>.Instance)))
                   from started in IO.liftAsync(env => coordinator.StartAsync(env.Token).ToUnit())
                   select coordinator;

            IO<NpgsqlDataSource> Connect(PostgresSource source, SqlAccess access)
                => source switch {
                    NpgsqlDataSource borrowed => IO.pure(borrowed),
                    string connection => Own(() => address.DataSource(connection, access)),
                };

            return from direct in Connect(address.Connections.Direct, SqlAccess.Direct)
                   from pooled in address.Connections.Pooled.Traverse(source => Connect(source, SqlAccess.Write)).As()
                   from read in address.Connections.Read.Traverse(source => Connect(source, SqlAccess.Read)).As()
                   let writer = pooled.IfNone(direct)
                   let reader = read.IfNone(writer)
                   let standby = reader is NpgsqlMultiHostDataSource || !ReferenceEquals(reader, writer)
                       ? Some(Targeted(reader, TargetSessionAttributes.Standby)) : Option<NpgsqlDataSource>.None
                   let primary = Targeted(direct, TargetSessionAttributes.Primary)
                   let dialect = new SqlDialect(Provider, PostgresInterpreter.MapFault) { DatabaseSchema = address.DatabaseSchema, EmitNotices = true }
                   let schema = SqlInterpreter.Owned(address.Schema.IfNone(StoreSchema.Empty), dialect)
                   let mapping = new MappingSchema(schema.Mapping, s_scalars, Provider.MappingSchema)
                   from supported in when(address.Coordinator.IsSome, Opened(primary).Using(VerifyDirectPrimary))
                   from eventStore in Own(() => {
                       ScopedTimeProvider? scoped = null;
                       DocumentStore store = DocumentStore.For(options => scoped = Configure(options, address, primary));
                       return new EventRuntime(store, scoped ?? new ScopedTimeProvider(address.Clock.IfNone(store.Options.Events.TimeProvider)));
                   })
                   from notices in Own(() => new PostgresListener(primary, Channel(address), now))
                   from daemon in address.Coordinator.Traverse(_ => Started(eventStore.Store)).As()
                   select new PostgresSources(address, schema, mapping, new DataOptions().UseMappingSchema(mapping), dialect, primary,
                       Targeted(writer, TargetSessionAttributes.Primary), Targeted(reader, TargetSessionAttributes.PreferStandby),
                       standby, eventStore.Store, eventStore.Clock, daemon, notices, release.Value);
        }, static (release, result) => when(result.IsFail, release.Value));

    public ValueTask DisposeAsync() => new(Close.RunAsync().AsTask());

    internal static IO<NpgsqlConnection> Opened(NpgsqlDataSource source)
        => IO.liftVAsync(env => source.OpenConnectionAsync(env.Token)).Transferring(connection =>
            IO.lift(PostgresAddress.ValidateServerVersion(connection.PostgreSqlVersion)).Map(_ => connection));

    internal static IO<Unit> VerifyDirectSession(NpgsqlConnection connection)
        => IO.lift(() => new NpgsqlCommand("SELECT pg_backend_pid()", connection)).Using(command =>
            from backend in IO.liftAsync(env => command.ExecuteScalarAsync(env.Token)).Map(static value => Convert.ToInt32(value, CultureInfo.InvariantCulture))
            from direct in guard<Error>(backend == connection.ProcessID, () => Fault.Of(DataReason.Unsupported, (Backend: backend, Client: connection.ProcessID)))
            select unit);

    internal static IO<Unit> VerifyDirectPrimary(NpgsqlConnection connection)
        => IO.lift(() => new NpgsqlCommand("SELECT pg_backend_pid(), pg_is_in_recovery()", connection)).Using(command =>
            IO.liftAsync(env => command.ExecuteReaderAsync(env.Token)).Using(reader =>
                from hasRow in IO.liftAsync(env => reader.ReadAsync(env.Token))
                from present in guard<Error>(hasRow, static () => Fault.Of(DataReason.Unavailable, typeof(NpgsqlConnection)))
                let backend = reader.GetInt32(0)
                let inRecovery = reader.GetBoolean(1)
                from direct in guard<Error>(backend == connection.ProcessID, () => Fault.Of(DataReason.Unsupported, (Backend: backend, Client: connection.ProcessID)))
                from primary in guard<Error>(!inRecovery, () => Fault.Of(DataReason.Unavailable, (Expected: "primary", InRecovery: inRecovery)))
                select unit));

    internal IO<Unit> Reloaded()
        => Seq(Direct, Pooled, Read).Distinct().IterM(static source => IO.liftAsync(env => source.ReloadTypesAsync(env.Token).ToUnit()));

    private static NpgsqlDataSource Targeted(NpgsqlDataSource source, TargetSessionAttributes session) => source is NpgsqlMultiHostDataSource hosts ? hosts.WithTargetSession(session) : source;

    private static ScopedTimeProvider Configure(StoreOptions options, PostgresAddress address, NpgsqlDataSource direct) {
        JsonSerializerOptions source = address.JsonOptions.IfNone(static () => StoreCodec.JsonOptions());
        ScopedTimeProvider clock = new(address.Clock.IfNone(options.Events.TimeProvider));
        options.Connection(direct);
        options.AutoCreateSchemaObjects = AutoCreate.None;
        options.DatabaseSchemaName = address.DatabaseSchema;
        options.UseSystemTextJsonForSerialization(
            new JsonSerializerOptions(source) { TypeInfoResolver = JsonTypeInfoResolver.Combine(source.TypeInfoResolver, new DefaultJsonTypeInfoResolver()) },
            EnumStorage.AsString);
        options.ConfigurePolly(static _ => { });
        options.ConfigureWritePolly(static _ => { });
        options.Events.StreamIdentity = address.StreamIdentity;
        options.Events.TimeProvider = clock;
        options.Events.UseListenNotifyForEventAppends = address.Coordinator.IsSome;
        options.Events.AddEventTypes(address.EventTypes);
        _ = options.Events.RegisterTagType<TextTag, string>(static tag => tag.Value, TextTag.Suffix);
        _ = address.EventTagTypes.Iter(register => register(options.Events));
        _ = address.Projections.Iter(row => options.Projections.Add(row.Projection, row.Lifecycle));
        _ = address.Daemon.Iter(mode => options.Projections.AsyncMode = mode);
        return clock;
    }

    private sealed class EventRuntime(DocumentStore store, ScopedTimeProvider clock) : IAsyncDisposable {
        internal IDocumentStore Store { get; } = store;

        internal ScopedTimeProvider Clock { get; } = clock;

        public ValueTask DisposeAsync() => store.DisposeAsync();
    }

    // --- [MAPPING]

    internal static string Quote(string name) => SchemaUtils.QuoteName(name, SchemaUtils.IdentifierUsage.General);

    internal static PostgresqlObjectName Named(EntityDescriptor entity) => new(entity.SchemaName ?? "public", entity.TableName, SchemaUtils.IdentifierUsage.General);

    internal static string Qualified(EntityDescriptor entity, string index) => $"{Quote(Named(entity).Schema)}.{Quote(index)}";

    internal static string Channel(PostgresAddress address) => Bounded($"{address.DatabaseSchema}.notices");

    internal static string Owner(PostgresAddress address)
        => $"left(encode(sha256(convert_to(json_build_array(current_database(), {SqlCheck.Literal(address.DatabaseSchema)})::text, 'UTF8')), 'hex'), {sizeof(ulong) * 2}) || '_'";

    internal static string Slot(PostgresAddress address, string subscriber) {
        string suffix = subscriber is [not '_', ..] && subscriber.Length <= MaxIdentifierBytes - sizeof(ulong) * 2 - 1 && !subscriber.AsSpan().ContainsAnyExcept(s_slot)
            ? subscriber
            : $"_{Fingerprint(subscriber)}";
        return $"{Owner(address)} || {SqlCheck.Literal(suffix)}";
    }

    internal static string Bounded(string name) => Encoding.UTF8.GetByteCount(name) switch { <= MaxIdentifierBytes => name, _ => Fingerprint(name) };

    internal static string Listed(Seq<ColumnDescriptor> columns) => string.Join(", ", columns.Map(static column => Quote(column.ColumnName)));

    private static string Fingerprint(string value) => Convert.ToHexStringLower(MD5.HashData(Encoding.UTF8.GetBytes(value)));
}
