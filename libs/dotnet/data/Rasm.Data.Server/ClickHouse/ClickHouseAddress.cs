using System.Collections.Generic;
using System.Data.Common;
using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using System.Numerics;
using ClickHouse.Driver;
using ClickHouse.Driver.ADO;
using ClickHouse.Driver.ADO.Parameters;
using ClickHouse.Driver.Diagnostic;
using ClickHouse.Driver.Tcp;
using LinqToDB;
using LinqToDB.DataProvider.ClickHouse;
using LinqToDB.Mapping;
using Microsoft.Extensions.Logging;
using NodaTime;
using Rasm.Data.Records;
using Rasm.Traversals;

namespace Rasm.Data.Server.ClickHouse;

// --- [TYPES] ---------------------------------------------------------------------------

public enum OptimizeMode {
    Merge,
    Final,
}

public enum ColumnCodec {
    DoubleDelta,
    Gorilla,
    Delta,
    Zstd,
    Lz4,
}

public enum ClickHouseReadMode {
    Physical,
    Logical,
}

public enum ClickHouseMutationMode {
    SubmitAsync,
    WaitLocal,
    WaitReplicas,
}

internal interface IClickHouseHostedAddress {
    string ActivitySourceName { get; }

    StoreAddress WithLoggers(Option<ILoggerFactory> loggers);
}

// --- [MODELS] --------------------------------------------------------------------------

public closed record CodecStage {
    public sealed record Delta(Option<int> Bytes = default) : CodecStage;

    public sealed record DoubleDelta : CodecStage;

    public sealed record Gorilla : CodecStage;

    public sealed record T64 : CodecStage;

    public sealed record Fpc(Option<int> Level = default, Option<int> FloatSize = default) : CodecStage;

    public sealed record Zstd(Option<int> Level = default) : CodecStage;

    public sealed record Lz4 : CodecStage;

    public sealed record Lz4Hc(Option<int> Level = default) : CodecStage;

    public sealed record None : CodecStage;

    internal Fin<string> Sql()
        => this switch {
            Delta { Bytes: var bytes } => bytes.Match<Fin<string>>(
                Some: size => size is 1 or 2 or 4 or 8
                    ? string.Create(CultureInfo.InvariantCulture, $"Delta({size})")
                    : Fault.Of(DataReason.Invalid, this),
                None: static () => "Delta"),
            DoubleDelta => "DoubleDelta",
            Gorilla => "Gorilla",
            T64 => "T64",
            Fpc { Level: var level, FloatSize: var size } => level.Match<Fin<string>>(
                Some: compression => compression is >= 1 and <= 28
                    ? size.Match<Fin<string>>(
                        Some: bytes => bytes is 4 or 8
                            ? string.Create(CultureInfo.InvariantCulture, $"FPC({compression}, {bytes})")
                            : Fault.Of(DataReason.Invalid, this),
                        None: () => string.Create(CultureInfo.InvariantCulture, $"FPC({compression})"))
                    : Fault.Of(DataReason.Invalid, this),
                None: () => size.IsNone ? "FPC" : Fault.Of(DataReason.Invalid, this)),
            Zstd { Level: var level } => level.Match<Fin<string>>(
                Some: compression => compression is >= 1 and <= 22
                    ? string.Create(CultureInfo.InvariantCulture, $"ZSTD({compression})")
                    : Fault.Of(DataReason.Invalid, this),
                None: static () => "ZSTD"),
            Lz4 => "LZ4",
            Lz4Hc { Level: var level } => level.Match<Fin<string>>(
                Some: compression => compression is >= 0 and <= 12
                    ? string.Create(CultureInfo.InvariantCulture, $"LZ4HC({compression})")
                    : Fault.Of(DataReason.Invalid, this),
                None: static () => "LZ4HC"),
            None => "NONE",
        };

    internal static Seq<CodecStage> From(ColumnCodec codec)
        => codec switch {
            ColumnCodec.DoubleDelta => [new DoubleDelta(), new Zstd()],
            ColumnCodec.Gorilla => [new Gorilla()],
            ColumnCodec.Delta => [new Delta(), new Zstd()],
            ColumnCodec.Zstd => [new Zstd()],
            ColumnCodec.Lz4 => [new Lz4()],
        };
}

public closed record PartitionExpression<T> where T : class {
    public sealed record Column(ColumnRef<T> Target) : PartitionExpression<T>;

    public sealed record YearMonth(ColumnRef<T> Timestamp) : PartitionExpression<T>;

    public sealed record YearMonthDay(ColumnRef<T> Timestamp) : PartitionExpression<T>;

    public sealed record Date(ColumnRef<T> Timestamp) : PartitionExpression<T>;

    public sealed record Tuple(Seq<PartitionExpression<T>> Parts) : PartitionExpression<T>;

    internal Fin<string> Sql(Func<ColumnRef<T>, Fin<string>> quoted)
        => this switch {
            Column { Target: var target } => quoted(target),
            YearMonth { Timestamp: var timestamp } => quoted(timestamp).Map(static column => $"toYYYYMM({column})"),
            YearMonthDay { Timestamp: var timestamp } => quoted(timestamp).Map(static column => $"toYYYYMMDD({column})"),
            Date { Timestamp: var timestamp } => quoted(timestamp).Map(static column => $"toDate({column})"),
            Tuple { Parts.IsEmpty: true } => Fault.Of(DataReason.Invalid, (Row: typeof(T), Partition: this)),
            Tuple { Parts: var parts } => parts.Traverse(part => part.Sql(quoted)).As().Map(static rendered => $"({string.Join(", ", rendered)})"),
        };
}

public closed record TtlRule<T>(ColumnRef<T> Timestamp, NodaTime.Duration After) where T : class {
    public sealed record Delete(ColumnRef<T> Timestamp, NodaTime.Duration After) : TtlRule<T>(Timestamp, After);

    public sealed record ToDisk(ColumnRef<T> Timestamp, NodaTime.Duration After, string Disk) : TtlRule<T>(Timestamp, After);

    public sealed record ToVolume(ColumnRef<T> Timestamp, NodaTime.Duration After, string Volume) : TtlRule<T>(Timestamp, After);

    internal Fin<string> Sql(Func<ColumnRef<T>, Fin<string>> quoted)
        => from allowed in Fault.Unless(After >= NodaTime.Duration.FromSeconds(1), DataReason.Invalid, (Row: typeof(T), Ttl: this))
           from column in quoted(Timestamp)
           let seconds = After.ToInt128Nanoseconds() / NodaConstants.NanosecondsPerSecond
           let baseExpr = string.Create(CultureInfo.InvariantCulture, $"toDateTime({column}) + toIntervalSecond({seconds})")
           from full in this switch {
               Delete => baseExpr,
               ToDisk { Disk: var disk } => ClickHouseTypes.ValidateIdentifier(disk)
                   .Map(valid => $"{baseExpr} TO DISK {ClickHouseTypes.StringLiteral(valid)}"),
               ToVolume { Volume: var volume } => ClickHouseTypes.ValidateIdentifier(volume)
                   .Map(valid => $"{baseExpr} TO VOLUME {ClickHouseTypes.StringLiteral(valid)}"),
           }
           select full;
}

public closed record ClickHouseMutationOutcome {
    public sealed record LightweightDeleted(string QueryId) : ClickHouseMutationOutcome;

    public sealed record Submitted(string QueryId) : ClickHouseMutationOutcome;

    public sealed record Completed(string QueryId, ClickHouseMutationMode Mode) : ClickHouseMutationOutcome;
}

public closed record MergeEngine<T> where T : class {
    public sealed record MergeTree : MergeEngine<T>;

    public sealed record Aggregating : MergeEngine<T>;

    public sealed record Summing(Seq<ColumnRef<T>> Columns) : MergeEngine<T>;

    public sealed record Replacing(Option<ColumnRef<T>> Version = default, Option<ColumnRef<T>> IsDeleted = default) : MergeEngine<T>;

    public sealed record Collapsing(ColumnRef<T> Sign, Option<ColumnRef<T>> Version = default) : MergeEngine<T>;

    internal Fin<(string Clause, Option<(Option<ColumnDescriptor> Version, Option<ColumnDescriptor> Deleted)> Replacement)> Resolve(
        Func<ColumnRef<T>, Fin<ColumnDescriptor>> described) {
        Fin<ColumnDescriptor> NonNull(ColumnRef<T> column, Func<Type, bool> supported)
            => described(column).Bind(descriptor => {
                Type member = descriptor.MemberType;
                bool nullable = descriptor.CanBeNull
                    || Nullable.GetUnderlyingType(member) is not null
                    || typeof(IOptional).IsAssignableFrom(member);
                return Fault.Unless(!nullable && supported(member), DataReason.Invalid, (Row: typeof(T), Engine: this, Column: column.MemberName))
                    .Map(_ => descriptor);
            });

        return this switch {
            MergeTree => ("MergeTree", Option<(Option<ColumnDescriptor>, Option<ColumnDescriptor>)>.None),
            Aggregating => ("AggregatingMergeTree", Option<(Option<ColumnDescriptor>, Option<ColumnDescriptor>)>.None),
            Summing { Columns.IsEmpty: true } => ("SummingMergeTree", Option<(Option<ColumnDescriptor>, Option<ColumnDescriptor>)>.None),
            Summing { Columns: var columns } => columns.Traverse(described).As()
                .Bind(resolved => Fault.Unless(
                        resolved.Map(static column => column.ColumnName).Distinct(StringComparer.Ordinal).Count() == resolved.Count,
                        DataReason.Invalid,
                        (Row: typeof(T), Engine: this))
                    .Map(_ => (
                        $"SummingMergeTree(({string.Join(", ", resolved.Map(static column => ClickHouseTypes.Quoted(column.ColumnName)))}))",
                        Option<(Option<ColumnDescriptor>, Option<ColumnDescriptor>)>.None))),
            Replacing { Version.IsNone: true, IsDeleted.IsSome: true } => Fault.Of(DataReason.Invalid, (Row: typeof(T), Engine: this)),
            Replacing { Version: var version, IsDeleted: var deleted } => (
                    version.Traverse(column => NonNull(column, IsVersionType)).As(),
                    deleted.Traverse(column => NonNull(column, IsDeletedType)).As())
                .Apply((ver, del) => Fault.Unless(
                        !ver.Exists(v => del.Exists(d => string.Equals(v.ColumnName, d.ColumnName, StringComparison.Ordinal))),
                        DataReason.Invalid,
                        (Row: typeof(T), Engine: this))
                    .Map(_ => {
                        Seq<string> args = (ver.ToSeq() + del.ToSeq()).Map(static column => ClickHouseTypes.Quoted(column.ColumnName));
                        return ($"ReplacingMergeTree({string.Join(", ", args)})", Some((ver, del)));
                    }))
                .As()
                .Flatten(),
            Collapsing { Sign: var sign, Version: var version } => (
                    NonNull(sign, static type => type == typeof(sbyte)),
                    version.Traverse(column => NonNull(column, IsCollapsingVersionType)).As())
                .Apply((signCol, verCol) => Fault.Unless(
                        !verCol.Exists(ver => string.Equals(ver.ColumnName, signCol.ColumnName, StringComparison.Ordinal)),
                        DataReason.Invalid,
                        (Row: typeof(T), Engine: this))
                    .Map(_ => (
                        verCol.Map(ver => $"VersionedCollapsingMergeTree({ClickHouseTypes.Quoted(signCol.ColumnName)}, {ClickHouseTypes.Quoted(ver.ColumnName)})")
                            .IfNone(() => $"CollapsingMergeTree({ClickHouseTypes.Quoted(signCol.ColumnName)})"),
                        Option<(Option<ColumnDescriptor>, Option<ColumnDescriptor>)>.None)))
                .As()
                .Flatten(),
        };

        static bool IsVersionType(Type type)
            => type == typeof(sbyte) || type == typeof(byte) || type == typeof(short) || type == typeof(ushort)
                || type == typeof(int) || type == typeof(uint) || type == typeof(long) || type == typeof(ulong)
                || type == typeof(DateTime) || type == typeof(DateTimeOffset) || type == typeof(DateOnly)
                || type == typeof(Instant) || type == typeof(LocalDate) || type == typeof(NodaTime.Duration)
                || type == typeof(BigInteger) || type == typeof(Int128) || type == typeof(UInt128)
                || type.IsEnum;

        static bool IsDeletedType(Type type) => type == typeof(byte) || type == typeof(bool);

        static bool IsCollapsingVersionType(Type type)
            => type == typeof(byte) || type == typeof(ushort) || type == typeof(uint) || type == typeof(ulong)
                || type == typeof(sbyte) || type == typeof(short) || type == typeof(int) || type == typeof(long)
                || type == typeof(Int128) || type == typeof(UInt128);
    }
}

public sealed record TableStorage<T>(MergeEngine<T> Engine, Seq<ColumnRef<T>> OrderBy, Option<ColumnRef<T>> PartitionBy = default,
    Option<(ColumnRef<T> Timestamp, NodaTime.Duration After)> Ttl = default, Seq<(ColumnRef<T> Column, ColumnCodec Codec)> Codecs = default) where T : class {
    public Option<PartitionExpression<T>> Partition { get; init; }

    public Seq<TtlRule<T>> TtlRules { get; init; }

    public Seq<(ColumnRef<T> Column, Seq<CodecStage> Chain)> CodecChains { get; init; }

    internal Fin<TableLayout> Layout(EntityDescriptor entity) {
        Fin<ColumnDescriptor> Described(ColumnRef<T> column)
            => entity.Described(column.MemberName)
                .Bind(static held => ClickHouseTypes.ValidateIdentifier(held.ColumnName).Map(_ => held));

        Fin<string> Named(ColumnRef<T> column) => Described(column).Map(static held => held.ColumnName);

        Fin<string> Quoted(ColumnRef<T> column) => Named(column).Map(ClickHouseTypes.Quoted);

        Fin<Option<PartitionExpression<T>>> partitionSpec = PartitionBy.IsSome && Partition.IsSome
            ? Fault.Of(DataReason.Invalid, (Row: typeof(T), PartitionBy, Partition))
            : Partition || PartitionBy.Map<PartitionExpression<T>>(static column => new PartitionExpression<T>.Column(column));

        Fin<Seq<TtlRule<T>>> ttlSpec = Ttl.IsSome && !TtlRules.IsEmpty
            ? Fault.Of(DataReason.Invalid, (Row: typeof(T), Ttl, TtlRules))
            : !TtlRules.IsEmpty
                ? TtlRules
                : Ttl.Map<TtlRule<T>>(static entry => new TtlRule<T>.Delete(entry.Timestamp, entry.After)).ToSeq();

        Fin<Seq<(string Column, string Codec)>> simpleCodecs = Codecs.Traverse(pair =>
            from valid in Fault.Unless(Enum.IsDefined(pair.Codec), DataReason.Invalid, (Row: typeof(T), pair.Codec))
            from column in Named(pair.Column)
            from stages in CodecStage.From(pair.Codec).Traverse(static stage => stage.Sql()).As()
            select (Column: column, Codec: $"CODEC({string.Join(", ", stages)})")).As();

        Fin<Seq<(string Column, string Codec)>> chainCodecs = CodecChains.Traverse(pair =>
            from nonEmpty in Fault.Unless(!pair.Chain.IsEmpty, DataReason.Invalid, (Row: typeof(T), Column: pair.Column.MemberName))
            from column in Named(pair.Column)
            from stages in pair.Chain.Traverse(static stage => stage.Sql()).As()
            select (Column: column, Codec: $"CODEC({string.Join(", ", stages)})")).As();

        Fin<HashMap<string, string>> allCodecs = (simpleCodecs, chainCodecs)
            .Apply((simple, chains) => {
                Seq<(string Column, string Codec)> combined = (simple + chains).Strict();
                return Fault.Unless(combined.Map(static pair => pair.Column).Distinct(StringComparer.Ordinal).Count() == combined.Count,
                        DataReason.Invalid,
                        (Row: typeof(T), Codecs, CodecChains))
                    .Map(_ => toHashMap(combined));
            })
            .As()
            .Flatten();

        return (
                Engine.Resolve(Described),
                OrderBy.Traverse(Named).As().Bind(columns => Fault.Unless(
                    columns.Distinct(StringComparer.Ordinal).Count() == columns.Count, DataReason.Invalid, (Row: typeof(T), OrderBy)).Map(_ => columns)),
                partitionSpec.Bind(spec => spec.Traverse(expr => expr.Sql(Quoted)).As()),
                ttlSpec.Bind(rules => rules.Traverse(rule => rule.Sql(Quoted)).As())
                    .Map(static rendered => rendered.IsEmpty ? Option<string>.None : Some(string.Join(", ", rendered))),
                allCodecs)
            .Apply(static (engine, sorted, partition, ttl, codecs) => {
                string order = sorted.Map(ClickHouseTypes.Quoted) switch {
                    [] => "tuple()",
                    [var name] => name,
                    var names => $"({string.Join(", ", names)})",
                };
                string clause = partition.Match(Some: static expr => $" PARTITION BY {expr}", None: static () => "");
                Option<ReplacementLayout> replacement = engine.Replacement.Map(meta => new ReplacementLayout(sorted, meta.Version, meta.Deleted));
                return new TableLayout(replacement, $"{engine.Clause}{clause} ORDER BY {order}", ttl, codecs);
            })
            .As();
    }
}

internal sealed record ReplacementLayout(Seq<string> SortKey, Option<ColumnDescriptor> Version, Option<ColumnDescriptor> Deleted);

internal sealed record TableLayout(Option<ReplacementLayout> Replacement, string Structure, Option<string> Ttl, HashMap<string, string> Codecs) {
    internal string Clauses => Ttl.Map(ttl => $"{Structure} TTL {ttl}").IfNone(Structure);
}

public sealed class ClickHouseTables {
    private readonly IDataContext _context;
    private readonly HashMap<Type, TableLayout> _layouts;

    internal ClickHouseTables(IDataContext context, HashMap<Type, TableLayout> layouts) => (_context, _layouts) = (context, layouts);

    public ITable<T> Table<T>(ClickHouseReadMode mode = ClickHouseReadMode.Physical) where T : class {
        if (!Enum.IsDefined(mode))
            throw Fault.Of(DataReason.Invalid, (Row: typeof(T), Mode: mode)).ToException();
        if (mode is ClickHouseReadMode.Physical)
            return _context.GetTable<T>();
        if (!_layouts.Find(typeof(T)).Bind(static layout => layout.Replacement).IsSome)
            throw Fault.Of(DataReason.Unsupported, (Engine: typeof(ClickHouseInterpreter), Row: typeof(T), Mode: mode)).ToException();
        return _context.GetTable<T>().AsClickHouse().FinalHint();
    }
}

public sealed record ClickHouseAddress(string Connection, Option<StoreSchema> Schema = default) : StoreAddress, IClickHouseHostedAddress {
    public const string ExperimentalTcpDiagnosticId = "DATACHTCP01";

    private HashMap<Type, Func<EntityDescriptor, Fin<TableLayout>>> Layouts { get; init; }

    internal Option<ILoggerFactory> Loggers { get; init; }

    public Option<ClickHouseDataSource> DataSource { get; init; }

    public int KeyBatchSize { get; init; } = 1_000;

    public int InsertBatchSize { get; init; } = 10_000;

    public ClickHouseAddress(ClickHouseDataSource dataSource, Option<StoreSchema> schema = default) : this("", schema) => DataSource = Optional(dataSource);

    string IClickHouseHostedAddress.ActivitySourceName => ClickHouseDiagnosticsOptions.ActivitySourceName;

    StoreAddress IClickHouseHostedAddress.WithLoggers(Option<ILoggerFactory> loggers) => this with { Loggers = loggers };

    public ClickHouseAddress WithTable<T>(TableStorage<T> storage) where T : class => this with { Layouts = Layouts.AddOrUpdate(typeof(T), storage.Layout) };

    public static Operation<Unit> Optimize<T>(OptimizeMode mode) where T : class
        => Operation.For<ClickHouseInterpreter, Unit>(Replay.Idempotent, (engine, scope) => engine.Optimize<T>(mode, scope));

    public static Operation<TResult> Export<TResult>(string query, Func<Stream, CancellationToken, ValueTask<TResult>> consume, QueryOptions? options = null)
        => Operation.For<ClickHouseInterpreter, TResult>(Replay.Once, (engine, scope) => engine.Export(query, None, consume, options, scope));

    public static Operation<TResult> Export<TResult>(string query, string format, Func<Stream, CancellationToken, ValueTask<TResult>> consume, QueryOptions? options = null)
        => Operation.For<ClickHouseInterpreter, TResult>(Replay.Once, (engine, scope) => engine.Export(query, Some(format), consume, options, scope));

    public static Operation<Unit> Import<T>(string format, IO<Stream> source, Seq<ColumnRef<T>> columns = default, QueryOptions? options = null, bool compress = true) where T : class
        => Operation.For<ClickHouseInterpreter, Unit>(Replay.Once, (engine, scope) => engine.Import(format, source, columns, options, compress, scope));

    public static Operation<Seq<T>> Select<T>(ClickHouseReadMode mode, Option<Filter<T>> where = default,
        Seq<(ColumnRef<T> Column, SortOrder Order)> order = default, Option<int> limit = default) where T : class
        => Operation.For<ClickHouseInterpreter, Seq<T>>(Replay.Idempotent, (engine, scope) => engine.SelectMode(mode, where, order, limit, scope));

    public static Operation<Seq<T>> Select<T>(ClickHouseReadMode mode, Seq<RowSort<T>> sortBy, Option<Filter<T>> where = default,
        Option<RowCursor<T>> after = default, Option<int> limit = default) where T : class
        => Operation.For<ClickHouseInterpreter, Seq<T>>(Replay.Idempotent, (engine, scope) => engine.SelectMode(mode, where, sortBy, after, limit, scope));

    public static Operation<long> Count<T>(ClickHouseReadMode mode, Option<Filter<T>> where = default) where T : class
        => Operation.For<ClickHouseInterpreter, long>(Replay.Idempotent, (engine, scope) => engine.CountMode(mode, where, scope));

    public static Operation<bool> Exists<T>(ClickHouseReadMode mode, Option<Filter<T>> where = default) where T : class
        => Operation.For<ClickHouseInterpreter, bool>(Replay.Idempotent, (engine, scope) => engine.ExistsMode(mode, where, scope));

    public static Operation<Seq<TResult>> Query<TResult>(Func<IDataContext, ClickHouseTables, IQueryable<TResult>> build)
        => Operation.For<ClickHouseInterpreter, Seq<TResult>>(Replay.Idempotent, (engine, scope) => engine.QueryWithTables(build, scope));

    public static Operation<TResult> Stream<TRow, TResult>(Func<IDataContext, ClickHouseTables, IQueryable<TRow>> build,
        Func<IAsyncEnumerable<TRow>, CancellationToken, ValueTask<TResult>> consume)
        => Operation.For<ClickHouseInterpreter, TResult>(Replay.Once, (engine, scope) => engine.StreamWithTables(build, consume, scope));

    public static Operation<TResult> QuerySql<TResult>(string sql, Func<DbDataReader, CancellationToken, ValueTask<TResult>> consume,
        ClickHouseParameterCollection? parameters = null, QueryOptions? options = null)
        => Operation.For<ClickHouseInterpreter, TResult>(Replay.Once, (engine, scope) => engine.QuerySql(sql, parameters, options, consume, scope));

    public static Operation<long> AppendUpsert<T>(Seq<T> rows) where T : class
        => Operation.For<ClickHouseInterpreter, long>(Replay.Idempotent, (engine, scope) => engine.AppendUpsert(rows, scope));

    public static Operation<long> AppendTombstones<T>(Seq<T> rows) where T : class
        => Operation.For<ClickHouseInterpreter, long>(Replay.Idempotent, (engine, scope) => engine.AppendTombstones(rows, scope));

    public static Operation<ClickHouseMutationOutcome> LightweightDelete<T>(Filter<T> where, Option<string> queryId = default) where T : class
        => Operation.For<ClickHouseInterpreter, ClickHouseMutationOutcome>(Replay.Idempotent, (engine, scope) => engine.LightweightDelete(where, queryId, scope));

    public static Operation<ClickHouseMutationOutcome> MutateUpdate<T>(Filter<T> where, Seq<FieldUpdate<T>> updates,
        ClickHouseMutationMode mode = ClickHouseMutationMode.WaitReplicas, Option<string> queryId = default) where T : class
        => Operation.For<ClickHouseInterpreter, ClickHouseMutationOutcome>(
            mode is ClickHouseMutationMode.SubmitAsync ? Replay.Once : Replay.Idempotent,
            (engine, scope) => engine.MutateUpdate(where, updates, mode, queryId, scope));

    public static Operation<ClickHouseMutationOutcome> MutateDelete<T>(Filter<T> where,
        ClickHouseMutationMode mode = ClickHouseMutationMode.WaitReplicas, Option<string> queryId = default) where T : class
        => Operation.For<ClickHouseInterpreter, ClickHouseMutationOutcome>(
            mode is ClickHouseMutationMode.SubmitAsync ? Replay.Once : Replay.Idempotent,
            (engine, scope) => engine.MutateDelete(where, mode, queryId, scope));

    protected override IO<StoreInterpreter> Connect(IO<Instant> now) {
        static IO<object?> ProbeReadOnly(ClickHouseDataSource source)
            => IO.liftAsync(env => source.GetClient().ExecuteScalarAsync("SELECT toUInt64(getSetting('readonly'))", cancellationToken: env.Token));

        static bool IsReadOnlyError(Error error)
            => error.Exception.Exists(static thrown => thrown is ClickHouseServerException { ErrorCode: (int)ClickHouseErrorCode.ReadOnly });

        return from valid in IO.lift(Fault.Unless(KeyBatchSize > 0 && InsertBatchSize > 0, DataReason.Invalid, (Address: typeof(ClickHouseAddress), KeyBatchSize, InsertBatchSize)))
               let schema = Schema.IfNone(StoreSchema.Empty)
               let mapping = ClickHouseSchema.Mapped(schema)
               from layouts in IO.lift(toSeq(Layouts.AsIterable())
                   .Traverse(table => table.Value(mapping.GetEntityDescriptor(table.Key)).Map(layout => (table.Key, Value: layout)))
                   .As())
               from opened in DataSource.Match(
                   Some: static borrowed => ProbeReadOnly(borrowed)
                       .Map(level => (Source: borrowed, OwnsSource: false, Writable: level is 0UL))
                       .IfFail(error => IsReadOnlyError(error)
                           ? IO.pure((Source: borrowed, OwnsSource: false, Writable: false))
                           : IO.fail<(ClickHouseDataSource Source, bool OwnsSource, bool Writable)>(ClickHouseInterpreter.Faulted(typeof(ClickHouseAddress), error))),
                   None: () => (
                           from nonEmpty in IO.lift(Fault.Unless(!string.IsNullOrWhiteSpace(Connection), DataReason.Invalid, typeof(ClickHouseAddress)))
                           from parsed in IO.lift(() => new ClickHouseClientSettings(Connection) { LoggerFactory = Loggers.ValueUnsafe() })
                           from validated in IO.lift(parsed.Validate)
                           select parsed)
                       .MapFail(static error => Fault.Of(DataReason.Invalid, typeof(ClickHouseAddress), inner: error))
                       .Bind(static settings => IO.lift(() => new ClickHouseDataSource(settings))
                           .Using(
                               static initial => ProbeReadOnly(initial)
                                   .Map(level => level switch {
                                       0UL => Some((Source: initial, Writable: true)),
                                       2UL => Some((Source: initial, Writable: false)),
                                       _ => Option<(ClickHouseDataSource Source, bool Writable)>.None,
                                   })
                                   .IfFail(static error => IsReadOnlyError(error)
                                       ? IO.pure(Option<(ClickHouseDataSource Source, bool Writable)>.None)
                                       : IO.fail<Option<(ClickHouseDataSource Source, bool Writable)>>(error)),
                               static (initial, outcome) => outcome.Match(
                                   Succ: kept => kept.IsSome ? unitIO : IO.liftVAsync(() => initial.DisposeAsync().ToUnit()),
                                   Fail: _ => IO.liftVAsync(() => initial.DisposeAsync().ToUnit())))
                           .Bind(kept => kept.Match(
                               Some: static ready => IO.pure((ready.Source, OwnsSource: true, ready.Writable)),
                               None: () => IO.lift(() => new ClickHouseDataSource(new ClickHouseClientSettings(settings) {
                                       JsonReadMode = JsonReadMode.None,
                                       JsonWriteMode = JsonReadMode.None,
                                   }))
                                   .Transferring(static reading => ProbeReadOnly(reading).Map(static _ => (Source: reading, OwnsSource: true, Writable: false)))))
                           .MapFail(static error => ClickHouseInterpreter.Faulted(typeof(ClickHouseAddress), error))))
               select (StoreInterpreter)new ClickHouseInterpreter(
                   now,
                   new ClickHouseDatabase(opened.Source, opened.OwnsSource, mapping, schema, toHashMap(layouts), KeyBatchSize, InsertBatchSize, opened.Writable),
                   None);
    }
}

// --- [EXPERIMENTAL_TCP] ----------------------------------------------------------------

#pragma warning disable CHTCP0001
[Experimental(ClickHouseAddress.ExperimentalTcpDiagnosticId)]
public readonly union ClickHouseTcpSource(string, ClickHouseTcpClientOptions, ClickHouseTcpClient, ClickHouseTcpDataSource);

[Experimental(ClickHouseAddress.ExperimentalTcpDiagnosticId)]
public sealed record ClickHouseTcpWriteReceipt(Seq<string> QueryIds);

[Experimental(ClickHouseAddress.ExperimentalTcpDiagnosticId)]
public sealed record ClickHouseTcpAddress(ClickHouseTcpSource Source) : StoreAddress, IClickHouseHostedAddress {
    internal Option<ILoggerFactory> Loggers { get; init; }

    public int InsertBatchSize { get; init; } = 50_000;

    string IClickHouseHostedAddress.ActivitySourceName => ClickHouseTcpDiagnostics.ActivitySourceName;

    StoreAddress IClickHouseHostedAddress.WithLoggers(Option<ILoggerFactory> loggers) => this with { Loggers = loggers };

    public static Operation<ClickHouseTcpWriteReceipt> InsertRows<TRow>(string table, Seq<TRow> rows, Seq<string> columns = default,
        ClickHouseTcpInsertOptions? options = null) where TRow : class
        => Operation.For<ClickHouseTcpInterpreter, ClickHouseTcpWriteReceipt>(Replay.Once, (engine, scope) => engine.InsertRows(table, rows, columns, options, scope));

    public static Operation<ClickHouseTcpWriteReceipt> InsertRows<TRow>(string table, IAsyncEnumerable<TRow> rows, Seq<string> columns = default,
        ClickHouseTcpInsertOptions? options = null) where TRow : class
        => Operation.For<ClickHouseTcpInterpreter, ClickHouseTcpWriteReceipt>(Replay.Once, (engine, scope) => engine.InsertRows(table, rows, columns, options, scope));

    public static Operation<ClickHouseTcpWriteReceipt> InsertColumns(string table, IReadOnlyList<IColumn> columns, ClickHouseTcpInsertOptions? options = null)
        => Operation.For<ClickHouseTcpInterpreter, ClickHouseTcpWriteReceipt>(Replay.Once, (engine, scope) => engine.InsertColumns(table, columns, options, scope));

    public static Operation<TState> StreamBlocks<TState>(string sql, TState seed, Func<TState, Block, CancellationToken, ValueTask<TState>> step,
        ClickHouseTcpQueryOptions? options = null)
        => Operation.For<ClickHouseTcpInterpreter, TState>(Replay.Once, (engine, scope) => engine.StreamBlocks(sql, seed, step, options, scope));

    public static Operation<TResult> StreamRows<TRow, TResult>(string sql, Func<IAsyncEnumerable<TRow>, CancellationToken, ValueTask<TResult>> consume,
        ClickHouseTcpQueryOptions? options = null) where TRow : class
        => Operation.For<ClickHouseTcpInterpreter, TResult>(Replay.Once, (engine, scope) => engine.StreamRows(sql, consume, options, scope));

    public static Operation<Seq<TRow>> QueryRows<TRow>(string sql, ClickHouseTcpQueryOptions? options = null) where TRow : class
        => Operation.For<ClickHouseTcpInterpreter, Seq<TRow>>(Replay.Idempotent, (engine, scope) => engine.QueryRows<TRow>(sql, options, scope));

    public static Operation<string> Execute(string sql, ClickHouseTcpQueryOptions? options = null)
        => Operation.For<ClickHouseTcpInterpreter, string>(Replay.Once, (engine, scope) => engine.Execute(sql, options, scope));

    protected override IO<StoreInterpreter> Connect(IO<Instant> now) {
        static IO<object?> ProbeReadOnly(IClickHouseTcpClient client)
            => IO.liftVAsync(env => client.ExecuteScalarAsync("SELECT toUInt64(getSetting('readonly'))", cancellationToken: env.Token));

        static bool IsReadOnlyError(Error error)
            => error.Exception.Exists(static thrown => thrown is ClickHouseTcpServerException { Code: ClickHouseErrorCode.ReadOnly });

        IO<(IClickHouseTcpClient Client, bool OwnsClient, bool Writable)> OpenOwned(IO<ClickHouseTcpClientOptions> parse)
            => parse
                .Map(parsed => parsed.LoggerFactory is null && Loggers.IsSome
                    ? parsed with { LoggerFactory = Loggers.ValueUnsafe() }
                    : parsed)
                .MapFail(static error => Fault.Of(DataReason.Invalid, typeof(ClickHouseTcpAddress), inner: error))
                .Bind(static options => IO.lift(() => new ClickHouseTcpClient(options))
                    .MapFail(static error => Fault.Of(DataReason.Invalid, typeof(ClickHouseTcpAddress), inner: error))
                    .Using(
                        initial => ProbeReadOnly(initial)
                            .Map(level => level switch {
                                0UL => Some((Client: (IClickHouseTcpClient)initial, Writable: true)),
                                2UL => Some((Client: (IClickHouseTcpClient)initial, Writable: false)),
                                _ when !options.SendJsonAndDynamicSerializationSettings => Some((Client: (IClickHouseTcpClient)initial, Writable: false)),
                                _ => Option<(IClickHouseTcpClient Client, bool Writable)>.None,
                            })
                            .IfFail(error => IsReadOnlyError(error) && options.SendJsonAndDynamicSerializationSettings
                                ? IO.pure(Option<(IClickHouseTcpClient Client, bool Writable)>.None)
                                : IO.fail<Option<(IClickHouseTcpClient Client, bool Writable)>>(error)),
                        static (initial, outcome) => outcome.Match(
                            Succ: kept => kept.IsSome ? unitIO : IO.liftVAsync(() => initial.DisposeAsync().ToUnit()),
                            Fail: _ => IO.liftVAsync(() => initial.DisposeAsync().ToUnit())))
                    .Bind(kept => kept.Match(
                        Some: static ready => IO.pure((ready.Client, OwnsClient: true, ready.Writable)),
                        None: () => IO.lift(() => new ClickHouseTcpClient(options with { SendJsonAndDynamicSerializationSettings = false }))
                            .Transferring(static reading => ProbeReadOnly(reading).Map(static _ => ((IClickHouseTcpClient)reading, OwnsClient: true, Writable: false)))))
                    .MapFail(static error => ClickHouseInterpreter.Faulted(typeof(ClickHouseTcpAddress), error)));

        static IO<(IClickHouseTcpClient Client, bool OwnsClient, bool Writable)> OpenBorrowed(IClickHouseTcpClient borrowed)
            => ProbeReadOnly(borrowed)
                .Map(level => (Client: borrowed, OwnsClient: false, Writable: level is 0UL))
                .IfFail(error => IsReadOnlyError(error)
                    ? IO.pure((Client: borrowed, OwnsClient: false, Writable: false))
                    : IO.fail<(IClickHouseTcpClient Client, bool OwnsClient, bool Writable)>(ClickHouseInterpreter.Faulted(typeof(ClickHouseTcpAddress), error)));

        return from valid in IO.lift(Fault.Unless(InsertBatchSize > 0, DataReason.Invalid, (Address: typeof(ClickHouseTcpAddress), InsertBatchSize)))
               from opened in Source switch {
                   string connection => OpenOwned(
                       IO.lift(Fault.Unless(!string.IsNullOrWhiteSpace(connection), DataReason.Invalid, typeof(ClickHouseTcpAddress)))
                           .Bind(_ => IO.lift(() => ClickHouseTcpClientOptions.FromConnectionString(connection)))),
                   ClickHouseTcpClientOptions options => OpenOwned(IO.pure(options)),
                   ClickHouseTcpClient client => OpenBorrowed(client),
                   ClickHouseTcpDataSource dataSource => OpenBorrowed(dataSource.GetClient()),
               }
               select (StoreInterpreter)new ClickHouseTcpInterpreter(now, opened.Client, opened.OwnsClient, opened.Writable, InsertBatchSize);
    }
}
#pragma warning restore CHTCP0001
