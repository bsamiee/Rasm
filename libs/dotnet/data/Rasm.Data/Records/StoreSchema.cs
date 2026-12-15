using System.Reflection;
using LinqToDB.Mapping;
using MessagePack;

namespace Rasm.Data.Records;

// --- [TYPES] ---------------------------------------------------------------------------

public enum SchemaMode {
    PlanOnly,
    ApplySafe,
    ApplyAllowRebuild,
}

public enum IndexKind {
    BTree,
    Unique,
    Gin,
}

public enum DeleteAction {
    Restrict,
    Cascade,
    SetNull,
}

public enum VectorMetric {
    Cosine,
    L2,
    InnerProduct,
}

public enum VectorIndexKind {
    Hnsw,
    IvfFlat,
}

public enum VectorQuantization {
    Float32,
    HalfVec,
    Bit,
    Int8,
}

// --- [MODELS] --------------------------------------------------------------------------

public closed record SchemaSpec<T>(string Name) where T : class {
    public sealed record Index(string Name, IndexKind Kind, Seq<ColumnRef<T>> Columns, Option<Filter<T>> Where = default) : SchemaSpec<T>(Name);

    public sealed record TemporalUnique(string Name, Seq<ColumnRef<T>> Keys, ColumnRef<T> Period) : SchemaSpec<T>(Name);

    public sealed record Bm25(string Name, Seq<(ColumnRef<T> Column, double Weight)> Columns, string Config) : SchemaSpec<T>(Name);

    public sealed record Vector(string Name, ColumnRef<T> Column, int Dimensions, VectorMetric Metric, VectorIndexKind Kind, VectorQuantization Quantization)
        : SchemaSpec<T>(Name);

    public sealed record Check(string Name, Filter<T> Condition) : SchemaSpec<T>(Name);

    public sealed record Default(string Name, ColumnRef<T> Column, string Expression) : SchemaSpec<T>(Name);

    public sealed record Computed(string Name, ColumnRef<T> Column, string Expression) : SchemaSpec<T>(Name);

    public sealed record Stored(string Name, ColumnRef<T> Column, string Expression) : SchemaSpec<T>(Name);

    public sealed record ForeignKey : SchemaSpec<T> {
        internal ForeignKey(string name, Type target, Seq<(ColumnRef<T> From, string To)> columns, DeleteAction onDelete)
            : base(name) => (Target, Columns, OnDelete) = (target, columns, onDelete);

        public Type Target { get; }

        public Seq<(ColumnRef<T> From, string To)> Columns { get; }

        public DeleteAction OnDelete { get; }
    }
}

public closed record Retirement<T> where T : class {
    public sealed record RenamedTable(string From) : Retirement<T>;

    public sealed record RenamedColumn(string From, ColumnRef<T> To) : Retirement<T>;

    public sealed record DroppedColumn(string Column) : Retirement<T>;

    public sealed record RetypedColumn(ColumnRef<T> Column) : Retirement<T>;
}

[MessagePackObject(true)]
[UnionTag<SchemaStep.Create>(0), UnionTag<SchemaStep.Alter>(1), UnionTag<SchemaStep.Rebuild>(2), UnionTag<SchemaStep.Hazard>(3)]
public closed record SchemaStep(string ObjectName) {
    public sealed record Create(string ObjectName, string Sql) : SchemaStep(ObjectName);

    public sealed record Alter(string ObjectName, string Sql) : SchemaStep(ObjectName);

    public sealed record Rebuild(string ObjectName, Seq<string> Sql) : SchemaStep(ObjectName);

    public sealed record Hazard(string ObjectName, string Reason) : SchemaStep(ObjectName);
}

public abstract class EntityReader<TResult> {
    public abstract TResult Read<T>(Seq<SchemaSpec<T>> specs, Seq<Retirement<T>> retirements) where T : class;
}

public sealed class StoreSchema {
    private static readonly MethodInfo s_keyed = Family(Keyed<DataReason, string, ValidationError>);
    private static readonly MethodInfo s_valued = Family(Valued<int>);
    private static readonly MethodInfo s_referenced = Family(Referenced<string>);

    private readonly Seq<Entry> _entries;
    private readonly Lazy<MappingSchema> _mapping;

    private StoreSchema(Seq<Entry> entries, Seq<string> retiredTables)
        => (_entries, RetiredTables, _mapping) = (entries, retiredTables, new Lazy<MappingSchema>(() => Built(entries)));

    public static StoreSchema Empty { get; } = new([], []);

    public MappingSchema Mapping => _mapping.Value;

    public Seq<string> RetiredTables { get; }

    public StoreSchema Entity<T>(Action<EntityMappingBuilder<T>> map, Seq<SchemaSpec<T>> specs = default, Seq<Retirement<T>> retirements = default) where T : class
        => new(_entries.Add(new Entry<T>(map, specs, retirements)), RetiredTables);

    public StoreSchema RetireTable(string name) => new(_entries, RetiredTables.Add(name));

    public Seq<TResult> Entities<TResult>(EntityReader<TResult> reader) => _entries.Map(entry => entry.Accept(reader));

    public static Op<Seq<SchemaStep>> Reconcile(SchemaMode mode)
        => new Planned<Seq<SchemaStep>>(true, (target, scope) => Fault.Unless(scope.IsNone, DataReason.Unsupported, (Mode: mode, Scope: scope)).Bind(_ => target.Reconcile(mode)));

    private static MappingSchema Built(Seq<Entry> entries)
        => entries
            .Fold(new FluentMappingBuilder(entries
                    .Bind(static entry => entry.Columns)
                    .Bind(static column => Optioned(column).ToSeq().Add(column))
                    .Distinct()
                    .Choose(static column => Optioned(column).Map(static inner => (Family: inner.IsValueType ? s_valued : s_referenced, Arguments: new[] { inner }))
                        || StoreCodec.KeyedBy(column).Map(static arguments => (Family: s_keyed, Arguments: arguments)))
                    .Map(static closing => closing.Family.MakeGenericMethod(closing.Arguments).CreateDelegate<Func<MappingSchema, MappingSchema>>())
                    .Fold(new MappingSchema(), static (mapping, register) => register(mapping))),
                static (fluent, entry) => entry.Mapped(fluent))
            .Build()
            .MappingSchema;

    private static Option<Type> Optioned(Type column) => column.IsGenericType && column.GetGenericTypeDefinition() == typeof(Option<>) ? Some(column.GenericTypeArguments[0]) : None;

    private static MethodInfo Family(Func<MappingSchema, MappingSchema> family) => family.Method.GetGenericMethodDefinition();

    private static MappingSchema Keyed<TValue, TKey, TError>(MappingSchema mapping)
        where TValue : IObjectFactory<TValue, TKey, TError>, IConvertible<TKey> where TKey : notnull where TError : class, IValidationError<TError>
        => fun(() => mapping.AddScalarType(typeof(TValue), mapping.GetDataType(typeof(TKey))))()
            .Return(() => mapping
                .SetConvertExpression<TValue, TKey>(item => item.ToValue())
                .SetConvertExpression<TKey, TValue>(key => StoreCodec.FromKey<TValue, TKey, TError>(key)));

    private static MappingSchema Valued<TItem>(MappingSchema mapping) where TItem : struct
        => fun(() => mapping.AddScalarType(typeof(Option<TItem>), Option<TItem>.None, canBeNull: true, mapping.GetDataType(typeof(TItem)).Type.DataType))()
            .Return(() => mapping
                .SetConvertExpression<Option<TItem>, TItem?>(option => option.ToNullable())
                .SetConvertExpression<TItem?, Option<TItem>>(value => Optional(value)));

    private static MappingSchema Referenced<TItem>(MappingSchema mapping) where TItem : class
        => fun(() => mapping.AddScalarType(typeof(Option<TItem>), Option<TItem>.None, canBeNull: true, mapping.GetDataType(typeof(TItem)).Type.DataType))()
            .Return(() => mapping
                .SetConvertExpression<Option<TItem>, TItem?>(option => option.ValueUnsafe())
                .SetConvertExpression<TItem?, Option<TItem>>(value => Optional(value)));

    private abstract record Entry {
        internal abstract Seq<Type> Columns { get; }

        internal abstract TResult Accept<TResult>(EntityReader<TResult> reader);

        internal abstract FluentMappingBuilder Mapped(FluentMappingBuilder fluent);
    }

    private sealed record Entry<T>(Action<EntityMappingBuilder<T>> Map, Seq<SchemaSpec<T>> Specs, Seq<Retirement<T>> Retirements) : Entry where T : class {
        internal override Seq<Type> Columns => toSeq(typeof(T).GetProperties(BindingFlags.Instance | BindingFlags.Public)).Map(static property => property.PropertyType);

        internal override TResult Accept<TResult>(EntityReader<TResult> reader) => reader.Read(Specs, Retirements);

        internal override FluentMappingBuilder Mapped(FluentMappingBuilder fluent) => fun(Map)(fluent.Entity<T>()).Return(() => fluent);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SchemaSpec {
    public static SchemaSpec<T> ForeignKey<T, TTarget>(string name, Seq<(ColumnRef<T> From, ColumnRef<TTarget> To)> columns, DeleteAction onDelete = DeleteAction.Restrict)
        where T : class where TTarget : class
        => new SchemaSpec<T>.ForeignKey(name, typeof(TTarget), columns.Map(static pair => (pair.From, To: pair.To.MemberName)), onDelete);
}
