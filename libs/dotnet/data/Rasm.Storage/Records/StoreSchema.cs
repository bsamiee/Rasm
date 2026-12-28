using System.ComponentModel;
using System.Linq.Expressions;
using System.Reflection;
using LinqToDB;
using LinqToDB.Data;
using LinqToDB.Expressions;
using LinqToDB.Internal.Mapping;
using LinqToDB.Mapping;
using LinqToDB.SqlQuery;
using NodaTime;
using Rasm.Storage.Serialization;

namespace Rasm.Storage.Records;

// --- [TYPES] ---------------------------------------------------------------------------

public enum SchemaMode {
    PlanOnly,
    ApplySafe,
    ApplyAllowRebuild,
}

public enum IndexKind {
    BTree,
    Unique,
    UniqueNullsNotDistinct,
    Gin,
    Gist,
    Brin,
    Hash,
}

public enum DeleteAction {
    NoAction,
    Restrict,
    Cascade,
    SetNull,
}

public enum Workload {
    Hot,
    AppendOnly,
}

public enum VectorMetric {
    Cosine,
    L2,
    InnerProduct,
}

public enum VectorIndexKind {
    Hnsw,
    IvfFlat,
    DiskAnn,
    Flat,
}

public enum VectorQuantization {
    Float32,
    HalfVec,
    Bit,
    Int8,
}

public readonly union NoticeChannel<T>(string, ColumnRef<T>) where T : class {
    public TResult Match<TResult>(Func<string, TResult> named, Func<ColumnRef<T>, TResult> read)
        => this switch {
            ColumnRef<T> column => read(column),
            string name => named(name),
        };
}

public closed record SchemaSpec<T>(string Name) where T : class {
    public sealed record Index(string Name, IndexKind Kind, Seq<ColumnRef<T>> Columns, Option<Filter<T>> Where = default, Seq<ColumnRef<T>> Descending = default,
        Seq<ColumnRef<T>> Include = default) : SchemaSpec<T>(Name);

    public sealed record Statistics(string Name, Seq<ColumnRef<T>> Columns) : SchemaSpec<T>(Name);

    public sealed record Traffic(Workload Workload) : SchemaSpec<T>(nameof(Traffic));

    [Description("Raises a notice for each change in a database that can tell others. Watching a store that cannot is refused")]
    public sealed record Notices(NoticeChannel<T> Channel, Seq<ColumnRef<T>> Of = default) : SchemaSpec<T>(nameof(Notices));

    public sealed record Partitioned(ColumnRef<T> Column, PeriodUnits Period, int Ahead, int Keep) : SchemaSpec<T>(nameof(Partitioned));

    public sealed record TemporalUnique(string Name, Seq<ColumnRef<T>> Keys, ColumnRef<T> Period) : SchemaSpec<T>(Name);

    public sealed record Bm25(string Name, Seq<(ColumnRef<T> Column, double Weight)> Columns, string Config) : SchemaSpec<T>(Name);

    [Description("An index over vectors. Without a kind and a quantization each database takes the ones it has for many rows, so one schema serves them all")]
    public sealed record Vector(string Name, ColumnRef<T> Column, int Dimensions, VectorMetric Metric = VectorMetric.Cosine, Option<VectorIndexKind> Kind = default,
        Option<VectorQuantization> Quantization = default) : SchemaSpec<T>(Name);

    public sealed record Check(string Name, Filter<T> Condition) : SchemaSpec<T>(Name);

    public sealed record Default(string Name, ColumnRef<T> Column, string Expression) : SchemaSpec<T>(Name);

    public sealed record Computed(string Name, ColumnRef<T> Column, string Expression) : SchemaSpec<T>(Name);

    public sealed record Stored(string Name, ColumnRef<T> Column, string Expression) : SchemaSpec<T>(Name);

    public sealed record ForeignKey : SchemaSpec<T> {
        internal ForeignKey(string name, Type target, Seq<(ColumnRef<T> From, string To)> columns, DeleteAction onDelete, Option<(ColumnRef<T> From, string To)> period)
            : base(name) => (Target, Columns, OnDelete, Period) = (target, columns, onDelete, period);

        public Type Target { get; }

        public Seq<(ColumnRef<T> From, string To)> Columns { get; }

        public DeleteAction OnDelete { get; }

        public Option<(ColumnRef<T> From, string To)> Period { get; }
    }

    internal Option<ColumnRef<T>> Generated
        => this switch {
            Stored { Column: var column } => Some(column),
            Computed { Column: var column } => Some(column),
            Index or Statistics or Traffic or Notices or Partitioned or TemporalUnique or Bm25 or Vector or Check or Default or ForeignKey => None,
        };
}

public closed record Retirement<T> where T : class {
    public sealed record RenamedTable(string From) : Retirement<T>;

    public sealed record RenamedColumn(string From, ColumnRef<T> To) : Retirement<T>;

    public sealed record DroppedColumn(string Column) : Retirement<T>;

    public sealed record RetypedColumn(ColumnRef<T> Column) : Retirement<T>;
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record SchemaStep(string ObjectName) {
    public sealed record Create(string ObjectName, string Sql) : SchemaStep(ObjectName);

    public sealed record Alter(string ObjectName, string Sql) : SchemaStep(ObjectName);

    public sealed record Rebuild(string ObjectName, Seq<string> Sql) : SchemaStep(ObjectName);

    public sealed record Hazard(string ObjectName, string Reason) : SchemaStep(ObjectName);
}

[Description("Clears what has expired, mends the indexes and reports what a person has to look at. Work and subscribers stay unless a time is given for them")]
public sealed record Maintenance(Option<NodaTime.Duration> FinishedWork = default, Option<NodaTime.Duration> SilentSubscribers = default) {
    [Description("Inspecting lists what a run would do, and changes nothing")]
    public Operation<Seq<MaintenanceStep>> Run(bool inspect = false)
        => new(Replay.Idempotent, (target, scope, _) => (
                Fault.Unless(scope.IsNone, StorageReason.Unsupported, (Maintenance: this, Scope: scope)),
                Fault.Unless(
                    FinishedWork.ForAll(static span => span >= NodaTime.Duration.Zero) && SilentSubscribers.ForAll(static span => span >= NodaTime.Duration.Zero),
                    StorageReason.Invalid,
                    this))
            .Apply(static (_, _) => unit)
            .As()
            .Bind(_ => target.Maintain(this, inspect)));
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record MaintenanceStep(string Subject) {
    public sealed record Created(string Subject) : MaintenanceStep(Subject);

    public sealed record Removed(string Subject, long Count) : MaintenanceStep(Subject);

    public sealed record Rebuilt(string Subject) : MaintenanceStep(Subject);

    public sealed record Finding(string Subject, string Reason, Option<string> Remedy = default) : MaintenanceStep(Subject);
}

public abstract class EntityReader<TResult> {
    public abstract TResult Read<T>(Seq<SchemaSpec<T>> specs, Seq<Retirement<T>> retirements) where T : class;
}

public sealed class StoreSchema {
    private sealed record Conversion(LambdaExpression ToProviderExpression, LambdaExpression FromProviderExpression) : IValueConverter, IStorageTransparentConverter {
        public bool HandlesNulls => true;

        internal static Option<Conversion> Of(MappingSchema mapping, Seq<Type> stages)
            => from to in Joined(mapping, stages)
               from back in Joined(mapping, stages.Rev())
               select new Conversion(to, back);

        private static Option<LambdaExpression> Joined(MappingSchema mapping, Seq<Type> stages)
            => stages
                .Zip(stages.Tail)
                .Traverse(step => Optional(mapping.GetConvertExpression(step.First, step.Second)))
                .As()
                .Bind(static steps => steps.Head.Map(first => steps.Tail.Fold(first, static (joined, step) =>
                    Expression.Lambda(step.GetBody(joined.Body), joined.Parameters))));
    }

    private abstract record Entry {
        internal abstract Seq<PropertyInfo> Columns { get; }

        internal abstract TResult Accept<TResult>(EntityReader<TResult> reader);

        internal abstract FluentMappingBuilder Mapped(FluentMappingBuilder fluent);
    }

    private sealed record Entry<T>(Action<EntityMappingBuilder<T>> Map, Seq<SchemaSpec<T>> Specs, Seq<Retirement<T>> Retirements) : Entry where T : class {
        internal override Seq<PropertyInfo> Columns { get; } = ColumnRef.Properties(typeof(T));

        internal override TResult Accept<TResult>(EntityReader<TResult> reader) => reader.Read(Specs, Retirements);

        internal override FluentMappingBuilder Mapped(FluentMappingBuilder fluent) {
            Map(Specs.Choose(static spec => spec.Generated)
                .Fold(fluent.Entity<T>(), static (entity, column) => entity.Property(column.Selector).HasSkipOnInsert().HasSkipOnUpdate().Entity<T>()));
            NullabilityInfoContext nullability = new();
            return Columns.Fold(fluent, (builder, column) => {
                FluentMappingBuilder converted = Conversion.Of(builder.MappingSchema, Stages(column.PropertyType))
                    .Fold(builder, (held, converter) => held.HasAttribute(column, new ValueConverterAttribute { ValueConverter = converter }));
                return !column.PropertyType.IsValueType && nullability.Create(column).ReadState is NullabilityState.NotNull
                    ? converted.HasAttribute(column, new NotNullAttribute())
                    : converted;
            });
        }
    }

    private static readonly MethodInfo s_keyed = StoreCodec.Family(Keyed<StorageReason, string, ValidationError>);
    private static readonly MethodInfo s_valued = StoreCodec.Family(Valued<int>);
    private static readonly MethodInfo s_referenced = StoreCodec.Family(Referenced<string>);

    private readonly Seq<Entry> _entries;
    private readonly Lazy<MappingSchema> _mapping;

    private StoreSchema(Seq<Entry> entries, Seq<string> retiredTables) {
        _entries = entries;
        RetiredTables = retiredTables;
        _mapping = new(() => {
            MappingSchema mapping = entries
                .Bind(static entry => entry.Columns)
                .Bind(static column => Optioned(column.PropertyType).ToSeq().Add(column.PropertyType))
                .Map(Unnullable)
                .Distinct()
                .Choose(static column => Optioned(column)
                    .Filter(static inner => Nullable.GetUnderlyingType(inner) is null)
                    .Map(static inner => (Family: inner.IsValueType ? s_valued : s_referenced, Arguments: new[] { inner }))
                    || StoreCodec.KeyedBy(column).Map(static arguments => (Family: s_keyed, Arguments: arguments)))
                .Map(static closing => StoreCodec.Closed<Func<MappingSchema, MappingSchema>>(closing.Family, closing.Arguments))
                .Fold(new MappingSchema(), static (schema, register) => register(schema));
            return entries.Fold(new FluentMappingBuilder(mapping), static (fluent, entry) => entry.Mapped(fluent)).Build().MappingSchema;
        });
    }

    public static StoreSchema Empty { get; } = new([], []);

    public MappingSchema Mapping => _mapping.Value;

    public Seq<string> RetiredTables { get; }

    public StoreSchema Entity<T>(Action<EntityMappingBuilder<T>> map, Seq<SchemaSpec<T>> specs = default, Seq<Retirement<T>> retirements = default) where T : class
        => new(_entries.Add(new Entry<T>(map, specs, retirements)), RetiredTables);

    public StoreSchema RetireTable(string name) => new(_entries, RetiredTables.Add(name));

    public Seq<TResult> Entities<TResult>(EntityReader<TResult> reader) => _entries.Map(entry => entry.Accept(reader));

    public Option<Seq<SchemaSpec<T>>> Specs<T>() where T : class => _entries.Choose(static entry => entry is Entry<T> held ? Some(held.Specs) : None).Head;

    public static Operation<Seq<SchemaStep>> Reconcile(SchemaMode mode)
        => new(Replay.Idempotent, (target, scope, _) => Fault.Unless(scope.IsNone, StorageReason.Unsupported, (Mode: mode, Scope: scope)).Bind(_ => target.Reconcile(mode)));

    public static Fin<Seq<SchemaStep>> Gate(SchemaMode mode, Seq<SchemaStep> steps)
        => Fault.Unless(
            mode switch {
                SchemaMode.PlanOnly => true,
                SchemaMode.ApplySafe => !steps.Exists(static step => step is SchemaStep.Hazard or SchemaStep.Rebuild),
                SchemaMode.ApplyAllowRebuild => !steps.Exists(static step => step is SchemaStep.Hazard),
            },
            StorageReason.SchemaBlocked,
            steps).Map(_ => steps);

    internal static Type Underlying(Type column) => Unnullable(Optioned(column).IfNone(column));

    private static Type Unnullable(Type type) => Nullable.GetUnderlyingType(type) ?? type;

    private static Option<Type> Optioned(Type column)
        => column.IsGenericType && column.GetGenericTypeDefinition() == typeof(Option<>) ? Some(column.GenericTypeArguments[0]) : None;

    private static MappingSchema Keyed<TValue, TKey, TError>(MappingSchema mapping)
        where TValue : IObjectFactory<TValue, TKey, TError>, IConvertible<TKey> where TKey : notnull where TError : class, IValidationError<TError> {
        mapping.AddScalarType(typeof(TValue));
        return mapping
            .SetConvertExpression<TValue, TKey>(static item => item.ToValue())
            .SetConvertExpression<TKey, TValue>(static key => StoreCodec.FromKey<TValue, TKey, TError>(key));
    }

    private static MappingSchema Valued<TItem>(MappingSchema mapping) where TItem : struct
        => RegisterOption<TItem, TItem?>(mapping, static option => option.ToNullable(), static value => Optional(value));

    private static MappingSchema Referenced<TItem>(MappingSchema mapping) where TItem : class
        => RegisterOption<TItem, TItem?>(mapping, static option => option.ValueUnsafe(), static value => Optional(value));

    private static MappingSchema RegisterOption<TItem, TStored>(MappingSchema mapping,
        Expression<Func<Option<TItem>, TStored>> store, Expression<Func<TStored, Option<TItem>>> read) {
        mapping.AddScalarType(typeof(Option<TItem>), Option<TItem>.None, canBeNull: true);
        return mapping.SetConvertExpression(store).SetConvertExpression(read);
    }

    private static Seq<Type> Stages(Type column) {
        Option<Type> optioned = Optioned(column);
        Type item = Underlying(column);
        Option<Type> key = StoreCodec.KeyedBy(item).Map(static arguments => arguments[1]);
        Seq<Type> stages = column.Cons((optioned.ToSeq() + key.ToSeq())
            .Map(static stage => stage.IsValueType && Nullable.GetUnderlyingType(stage) is null ? typeof(Nullable<>).MakeGenericType(stage) : stage));
        Type leaf = key.IfNone(item);
        return leaf.IsEnum && leaf.GetEnumUnderlyingType() == typeof(ulong)
            ? stages.Add(column == leaf ? typeof(ulong) : typeof(ulong?))
            : stages;
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class StoreMapping {
    private static readonly MethodInfo s_stored = StoreCodec.Family(ColumnSql.Stored<object?, object?>);
    private static readonly MethodInfo s_isNull = StoreCodec.Family(ColumnSql.IsNull<object?>);
    private static readonly MethodInfo s_isNotNull = StoreCodec.Family(ColumnSql.IsNotNull<object?>);
    private static readonly MethodInfo s_equal = StoreCodec.Family(ColumnSql.Equal<object?, object?>);
    private static readonly MethodInfo s_greaterThan = StoreCodec.Family(ColumnSql.GreaterThan<object?, object?>);
    private static readonly MethodInfo s_lessThan = StoreCodec.Family(ColumnSql.LessThan<object?, object?>);

    public static Expression<Func<TRow, TResult>> Compose<TRow, TValue, TResult>(Expression<Func<TRow, TValue>> selector, Expression<Func<TValue, TResult>> apply) where TRow : class {
        ParameterExpression row = Expression.Parameter(typeof(TRow), selector.Parameters[0].Name);
        return Expression.Lambda<Func<TRow, TResult>>(apply.GetBody(selector.GetBody(row)), row);
    }

    public static Expression<Func<TRow, TResult>> Project<TRow, TValue, TResult>(Expression<Func<TRow, TValue>> selector, Expression<Func<TRow, TValue, TResult>> combine) where TRow : class {
        ParameterExpression row = Expression.Parameter(typeof(TRow), selector.Parameters[0].Name);
        return Expression.Lambda<Func<TRow, TResult>>(combine.GetBody(row, selector.GetBody(row)), row);
    }

    public static Expression<Func<TRow, TResult>> Project<TRow, TFirst, TSecond, TResult>(Expression<Func<TRow, TFirst>> first, Expression<Func<TRow, TSecond>> second,
        Expression<Func<TFirst, TSecond, TResult>> combine) where TRow : class {
        ParameterExpression row = Expression.Parameter(typeof(TRow), first.Parameters[0].Name);
        return Expression.Lambda<Func<TRow, TResult>>(combine.GetBody(first.GetBody(row), second.GetBody(row)), row);
    }

    extension(ColumnDescriptor column) {
        internal bool IsText
            => Enum.TryParse(column.DbType, ignoreCase: true, out DataType type)
                && type is DataType.NVarChar or DataType.VarChar or DataType.Text or DataType.NChar or DataType.Char;

        public Expression<Func<TRow, TValue>> Value<TRow, TValue>() where TRow : class {
            ParameterExpression row = Expression.Parameter(typeof(TRow), "row");
            return Expression.Lambda<Func<TRow, TValue>>(Read(Expression.MakeMemberAccess(row, column.MemberInfo), column, typeof(TValue)), row);
        }

        public Expression<Func<TRow, bool>> IsNotNull<TRow>() where TRow : class {
            ParameterExpression row = Expression.Parameter(typeof(TRow), "row");
            return Expression.Lambda<Func<TRow, bool>>(IsNotNull(Expression.MakeMemberAccess(row, column.MemberInfo)), row);
        }
    }

    extension(EntityDescriptor entity) {
        public Seq<ColumnDescriptor> PrimaryKey => toSeq(entity.Columns.Where(static column => column.IsPrimaryKey).OrderBy(static column => column.PrimaryKeyOrder)).Strict();

        public Fin<ColumnDescriptor> Described(string member) => Optional(entity[member]).ToFin(Fault.Of(StorageReason.Invalid, (Row: entity.ObjectType, Column: member)));

        public Fin<ColumnDescriptor> Described<TRow>(ColumnRef<TRow> column) where TRow : class
            => Optional(entity.FindColumnDescriptor(column.Member)
                    ?? entity.Columns.FirstOrDefault(mapped => mapped.MemberInfo.HasSameMetadataDefinitionAs(column.Member)))
                .ToFin(Fault.Of(StorageReason.Invalid, (Row: entity.ObjectType, Column: column.MemberName)));

        public Expression<Func<TRow, TValue>> Column<TRow, TValue>(string columnName) where TRow : class {
            ParameterExpression row = Expression.Parameter(typeof(TRow), "row");
            Expression body = toSeq(entity.Columns)
                .Find(column => string.Equals(column.ColumnName, columnName, StringComparison.Ordinal))
                .Match(
                    Some: column => Read(Expression.MakeMemberAccess(row, column.MemberInfo), column, typeof(TValue)),
                    None: () => Expression.MakeMemberAccess(row, new DynamicColumnInfo(typeof(TRow), typeof(TValue), columnName)));
            return Expression.Lambda<Func<TRow, TValue>>(body, row);
        }
    }

    extension(MappingSchema mapping) {
        public MappingSchema Stored<TValue, TBound, TRead>(SqlDataType type, Func<TValue, TBound> bind, Func<TRead, TValue> read) {
            mapping.AddScalarType(typeof(TValue), type);
            return mapping.SetConverter(read).SetConverter<TValue, DataParameter>(value => new DataParameter(name: null, bind(value), type.Type.DataType));
        }
    }

    internal static Expression IsNull(MemberExpression access) => Expression.Call(s_isNull.MakeGenericMethod(access.Type), access);

    internal static Expression IsNotNull(MemberExpression access) => Expression.Call(s_isNotNull.MakeGenericMethod(access.Type), access);

    internal static Expression Equal(Expression left, Expression right) => Expression.Call(s_equal.MakeGenericMethod(left.Type, right.Type), left, right);

    internal static Expression GreaterThan(Expression left, Expression right) => Expression.Call(s_greaterThan.MakeGenericMethod(left.Type, right.Type), left, right);

    internal static Expression LessThan(Expression left, Expression right) => Expression.Call(s_lessThan.MakeGenericMethod(left.Type, right.Type), left, right);

    internal static Expression Read(MemberExpression access, ColumnDescriptor column, Type target)
        => column.MemberType == target && column.ValueConverter is null
            ? access
            : Expression.Call(s_stored.MakeGenericMethod(column.MemberType, target), access);
}

file static class ColumnSql {
    [Sql.Expression("{0} IS NULL", ServerSideOnly = true, IsPredicate = true, IgnoreGenericParameters = true)]
    internal static bool IsNull<TValue>(TValue value) => throw new ServerSideOnlyException(nameof(IsNull));

    [Sql.Expression("{0} IS NOT NULL", ServerSideOnly = true, IsPredicate = true, IgnoreGenericParameters = true)]
    internal static bool IsNotNull<TValue>(TValue value) => throw new ServerSideOnlyException(nameof(IsNotNull));

    [Sql.Expression("{0} = {1}", ServerSideOnly = true, IsPredicate = true, IgnoreGenericParameters = true)]
    internal static bool Equal<TLeft, TRight>(TLeft left, TRight right) => throw new ServerSideOnlyException(nameof(Equal));

    [Sql.Expression("{0} > {1}", ServerSideOnly = true, IsPredicate = true, IgnoreGenericParameters = true)]
    internal static bool GreaterThan<TLeft, TRight>(TLeft left, TRight right) => throw new ServerSideOnlyException(nameof(GreaterThan));

    [Sql.Expression("{0} < {1}", ServerSideOnly = true, IsPredicate = true, IgnoreGenericParameters = true)]
    internal static bool LessThan<TLeft, TRight>(TLeft left, TRight right) => throw new ServerSideOnlyException(nameof(LessThan));

    [Sql.Expression("({0})", ServerSideOnly = true, IgnoreGenericParameters = true, IsNullable = Sql.IsNullableType.IfAnyParameterNullable)]
    internal static TOut Stored<TIn, TOut>(TIn value) => throw new ServerSideOnlyException(nameof(Stored));
}

public static class SchemaSpec {
    public static SchemaSpec<T> ForeignKey<T, TTarget>(string name, Seq<(ColumnRef<T> From, ColumnRef<TTarget> To)> columns, DeleteAction onDelete = DeleteAction.Restrict,
        Option<(ColumnRef<T> From, ColumnRef<TTarget> To)> period = default) where T : class where TTarget : class
        => new SchemaSpec<T>.ForeignKey(
            name,
            typeof(TTarget),
            columns.Map(static pair => (pair.From, To: pair.To.MemberName)),
            onDelete,
            period.Map(static pair => (pair.From, To: pair.To.MemberName)));
}
