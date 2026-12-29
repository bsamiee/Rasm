using System.Globalization;
using System.Numerics;
using LinqToDB.Mapping;
using NodaTime;
using Rasm.Storage.Records;

namespace Rasm.Databases.ClickHouse;

// --- [TYPES] ---------------------------------------------------------------------------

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

    internal Fin<string> Sql() {
        (string name, Seq<int> arguments, bool valid) = this switch {
            Delta { Bytes: var bytes } => (nameof(Delta), bytes.ToSeq(), bytes.ForAll(static size => size is 1 or 2 or 4 or 8)),
            DoubleDelta => (nameof(DoubleDelta), [], true),
            Gorilla => (nameof(Gorilla), [], true),
            T64 => (nameof(T64), [], true),
            Fpc { Level: var level, FloatSize: var size } => ("FPC", level.ToSeq() + size.ToSeq(),
                level.ForAll(static compression => compression is >= 1 and <= 28)
                    && size.ForAll(bytes => level.IsSome && bytes is 4 or 8)),
            Zstd { Level: var level } => ("ZSTD", level.ToSeq(), level.ForAll(static compression => compression is >= 1 and <= 22)),
            Lz4 => ("LZ4", [], true),
            Lz4Hc { Level: var level } => ("LZ4HC", level.ToSeq(), level.ForAll(static compression => compression is >= 0 and <= 12)),
            None => ("NONE", [], true),
        };
        return Fault.Unless(valid, StorageReason.Invalid, this)
            .Map(_ => arguments.IsEmpty
                ? name
                : $"{name}({string.Join(", ", arguments.Map(static value => value.ToString(CultureInfo.InvariantCulture)))})");
    }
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
            Tuple { Parts.IsEmpty: true } => Fault.Of(StorageReason.Invalid, (Row: typeof(T), Partition: this)),
            Tuple { Parts: var parts } => parts.Traverse(part => part.Sql(quoted)).As().Map(static rendered => $"({string.Join(", ", rendered)})"),
        };
}

public closed record TtlRule<T>(ColumnRef<T> Timestamp, NodaTime.Duration After) where T : class {
    public sealed record Delete(ColumnRef<T> Timestamp, NodaTime.Duration After) : TtlRule<T>(Timestamp, After);

    public sealed record ToDisk(ColumnRef<T> Timestamp, NodaTime.Duration After, string Disk) : TtlRule<T>(Timestamp, After);

    public sealed record ToVolume(ColumnRef<T> Timestamp, NodaTime.Duration After, string Volume) : TtlRule<T>(Timestamp, After);

    internal Fin<string> Sql(Func<ColumnRef<T>, Fin<string>> quoted)
        => from allowed in Fault.Unless(After >= NodaTime.Duration.FromSeconds(1), StorageReason.Invalid, (Row: typeof(T), Ttl: this))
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
                return Fault.Unless(!nullable && supported(member), StorageReason.Invalid, (Row: typeof(T), Engine: this, Column: column.MemberName))
                    .Map(_ => descriptor);
            });

        return this switch {
            MergeTree => ("MergeTree", Option<(Option<ColumnDescriptor>, Option<ColumnDescriptor>)>.None),
            Aggregating => ("AggregatingMergeTree", Option<(Option<ColumnDescriptor>, Option<ColumnDescriptor>)>.None),
            Summing { Columns.IsEmpty: true } => ("SummingMergeTree", Option<(Option<ColumnDescriptor>, Option<ColumnDescriptor>)>.None),
            Summing { Columns: var columns } => columns.Traverse(described).As()
                .Bind(resolved => Fault.Unless(
                        resolved.Map(static column => column.ColumnName).Distinct().Count == resolved.Count,
                        StorageReason.Invalid,
                        (Row: typeof(T), Engine: this))
                    .Map(_ => (
                        $"SummingMergeTree(({string.Join(", ", resolved.Map(static column => ClickHouseTypes.Quoted(column.ColumnName)))}))",
                        Option<(Option<ColumnDescriptor>, Option<ColumnDescriptor>)>.None))),
            Replacing { Version.IsNone: true, IsDeleted.IsSome: true } => Fault.Of(StorageReason.Invalid, (Row: typeof(T), Engine: this)),
            Replacing { Version: var version, IsDeleted: var deleted } => (
                    version.Traverse(column => NonNull(column, IsVersionType)).As(),
                    deleted.Traverse(column => NonNull(column, IsDeletedType)).As())
                .Apply((ver, del) => Fault.Unless(
                        !ver.Exists(v => del.Exists(d => string.Equals(v.ColumnName, d.ColumnName, StringComparison.Ordinal))),
                        StorageReason.Invalid,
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
                        StorageReason.Invalid,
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

public sealed record TableStorage<T>(MergeEngine<T> Engine, Seq<ColumnRef<T>> OrderBy) where T : class {
    public Option<PartitionExpression<T>> Partition { get; init; }

    public Seq<TtlRule<T>> Ttl { get; init; }

    public Seq<(ColumnRef<T> Column, Seq<CodecStage> Chain)> Codecs { get; init; }

    internal Fin<TableLayout> Layout(EntityDescriptor entity) {
        Fin<ColumnDescriptor> Described(ColumnRef<T> column)
            => entity.Described(column.MemberName)
                .Bind(static held => ClickHouseTypes.ValidateIdentifier(held.ColumnName).Map(_ => held));

        Fin<string> Named(ColumnRef<T> column) => Described(column).Map(static held => held.ColumnName);

        Fin<string> Quoted(ColumnRef<T> column) => Named(column).Map(ClickHouseTypes.Quoted);

        Fin<HashMap<string, string>> codecs = Codecs.Traverse(pair =>
                from nonEmpty in Fault.Unless(!pair.Chain.IsEmpty, StorageReason.Invalid, (Row: typeof(T), Column: pair.Column.MemberName))
                from column in Named(pair.Column)
                from stages in pair.Chain.Traverse(static stage => stage.Sql()).As()
                select (Column: column, Codec: $"CODEC({string.Join(", ", stages)})")).As()
            .Bind(stated => Fault.Unless(stated.Map(static pair => pair.Column).Distinct().Count == stated.Count,
                    StorageReason.Invalid, (Row: typeof(T), Codecs))
                .Map(_ => toHashMap(stated)));

        return (
                Engine.Resolve(Described),
                OrderBy.Traverse(Described).As().Bind(columns => Fault.Unless(
                    columns.Map(static column => column.ColumnName).Distinct().Count == columns.Count, StorageReason.Invalid, (Row: typeof(T), OrderBy)).Map(_ => columns)),
                Partition.Traverse(expr => expr.Sql(Quoted)).As(),
                Ttl.Traverse(rule => rule.Sql(Quoted)).As()
                    .Map(static rendered => rendered.IsEmpty ? Option<string>.None : Some(string.Join(", ", rendered))),
                codecs)
            .Apply(static (engine, sorted, partition, ttl, compression) => {
                string order = sorted.Map(static column => ClickHouseTypes.Quoted(column.ColumnName)) switch {
                    [] => "tuple()",
                    [var name] => name,
                    var names => $"({string.Join(", ", names)})",
                };
                string clause = partition.Match(Some: static expr => $" PARTITION BY {expr}", None: static () => "");
                Option<ReplacementLayout> replacement = engine.Replacement.Map(meta => new ReplacementLayout(sorted, meta.Version, meta.Deleted));
                return new TableLayout(replacement, $"{engine.Clause}{clause} ORDER BY {order}", ttl, compression);
            })
            .As();
    }
}

internal sealed record ReplacementLayout(Seq<ColumnDescriptor> SortKey, Option<ColumnDescriptor> Version, Option<ColumnDescriptor> Deleted);

internal sealed record TableLayout(Option<ReplacementLayout> Replacement, string Structure, Option<string> Ttl, HashMap<string, string> Codecs) {
    internal string Clauses => Ttl.Map(ttl => $"{Structure} TTL {ttl}").IfNone(Structure);
}
