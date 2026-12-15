using System.Collections.Generic;
using System.Linq.Expressions;
using System.Reflection;
using LinqToDB;
using LinqToDB.Async;
using LinqToDB.Linq;
using LinqToDB.Mapping;
using MessagePack;

namespace Rasm.Data.Records;

// --- [TYPES] ---------------------------------------------------------------------------

public enum SortOrder {
    Ascending,
    Descending,
}

public enum WriteMode {
    Insert,
    Update,
    Upsert,
    Delete,
    Merge,
    BulkCopy,
}

// --- [MODELS] --------------------------------------------------------------------------

[MessagePackObject(true, AllowPrivate = true)]
public sealed record FieldUpdate<T> where T : class {
    private static readonly MethodInfo s_assign = ((Func<ColumnRef<T>, Func<IUpdatable<T>, Expression, IUpdatable<T>>>)Assign<object>).Method.GetGenericMethodDefinition();
    private static readonly FrozenDictionary<string, Func<IUpdatable<T>, Expression, IUpdatable<T>>> s_setters = typeof(T)
        .GetProperties(BindingFlags.Instance | BindingFlags.Public)
        .Where(static property => property.GetIndexParameters() is [])
        .DistinctBy(static property => property.Name, StringComparer.Ordinal)
        .ToFrozenDictionary(
            static property => property.Name,
            static property => s_assign.MakeGenericMethod(property.PropertyType).CreateDelegate<Func<ColumnRef<T>, Func<IUpdatable<T>, Expression, IUpdatable<T>>>>()(new(property)),
            StringComparer.Ordinal);

    [SerializationConstructor]
    internal FieldUpdate(ColumnRef<T> column, Option<FilterValue> value) => (Column, Value) = (column, value);

    internal ColumnRef<T> Column { get; }

    internal Option<FilterValue> Value { get; }

    internal Fin<Func<IUpdatable<T>, IUpdatable<T>>> Assignment(MappingSchema mapping)
        => (Column.Constant(Value, mapping), Optional(s_setters.GetValueOrDefault(Column.MemberName)).ToFin(Fault.Of(DataReason.Invalid, (Row: typeof(T), Column: Column.MemberName))))
            .Apply(static (constant, setter) => (Func<IUpdatable<T>, IUpdatable<T>>)(updatable => setter(updatable, constant)))
            .As();

    private static Func<IUpdatable<T>, Expression, IUpdatable<T>> Assign<TV>(ColumnRef<T> column) {
        Expression<Func<T, TV>> extract = Expression.Lambda<Func<T, TV>>(column.Access, ColumnRef<T>.Row);
        return (updatable, value) => updatable.Set(extract, Expression.Lambda<Func<TV>>(value));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class FieldUpdate {
    public static FieldUpdate<T> Set<T, TValue>(Expression<Func<T, TValue>> member, TValue value) where T : class where TValue : notnull
        => new(ColumnRef.Of(member), FilterValue.Of(value));

    public static FieldUpdate<T> Clear<T, TValue>(Expression<Func<T, Option<TValue>>> member) where T : class => new(ColumnRef.Of(member), None);
}

public static class Tables {
    public static Op<Seq<T>> Select<T>(Option<Filter<T>> where = default, Seq<(ColumnRef<T> Column, SortOrder Order)> order = default, Option<int> limit = default)
        where T : class
        => new Planned<Seq<T>>(true, (target, scope) => target.SelectRows(where, order, limit, scope));

    public static Op<Seq<TResult>> Query<TResult>(Func<IDataContext, IQueryable<TResult>> build)
        => new Planned<Seq<TResult>>(true, (target, scope) => target.Connected(
            scope,
            db => StoreInterpreter.Statement(typeof(TResult), token => build(db).ToArrayAsync(token)).Map(static rows => toSeq(rows))));

    public static Op<long> Write<T>(WriteMode mode, Seq<T> rows) where T : class
        => new Planned<long>(mode is not (WriteMode.Insert or WriteMode.BulkCopy), (target, scope) => target.WriteRows(mode, rows, scope));

    public static Op<long> Update<T>(Filter<T> where, Seq<FieldUpdate<T>> updates) where T : class
        => new Planned<long>(true, (target, scope) => target.UpdateRows(where, updates, scope));

    public static Op<long> Delete<T>(Filter<T> where) where T : class => new Planned<long>(true, (target, scope) => target.DeleteRows(where, scope));
}
