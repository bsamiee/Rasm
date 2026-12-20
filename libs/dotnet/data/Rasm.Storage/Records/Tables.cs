using System.Collections.Generic;
using System.Linq.Expressions;
using System.Reflection;
using LinqToDB;
using LinqToDB.Linq;
using LinqToDB.Mapping;

namespace Rasm.Storage.Records;

// --- [TYPES] ---------------------------------------------------------------------------

public enum SortOrder {
    Ascending,
    Descending,
}

public enum NullOrder {
    First,
    Last,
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

public sealed record RowSort<T>(ColumnRef<T> Column, SortOrder Order, NullOrder Nulls = NullOrder.Last) where T : class;

public sealed record RowCursor<T>(Seq<(ColumnRef<T> Column, Option<FilterValue> Value)> Values) where T : class;

public sealed record FieldUpdate<T>(ColumnRef<T> Column, Option<FilterValue> Value) where T : class {
    private static readonly MethodInfo s_assign = StoreCodec.Family(Assign<object>);
    private static readonly FrozenDictionary<Type, Func<ColumnRef<T>, Expression, Func<IUpdatable<T>, IUpdatable<T>>>> s_setters = ColumnRef.Properties(typeof(T))
        .Select(static property => property.PropertyType)
        .Distinct()
        .ToFrozenDictionary(
            static type => type,
            static type => StoreCodec.Closed<Func<ColumnRef<T>, Expression, Func<IUpdatable<T>, IUpdatable<T>>>>(s_assign, [type]));

    internal Fin<Func<IUpdatable<T>, IUpdatable<T>>> Assignment(MappingSchema mapping) => Column.Constant(Value, mapping).Map(value => s_setters[Column.Member.PropertyType](Column, value));

    private static Func<IUpdatable<T>, IUpdatable<T>> Assign<TValue>(ColumnRef<T> column, Expression value) {
        ParameterExpression row = column.Selector.Parameters[0];
        Expression<Func<T, TValue>> extract = Expression.Lambda<Func<T, TValue>>(column.Access(row), row);
        Expression<Func<TValue>> assigned = Expression.Lambda<Func<TValue>>(value);
        return updatable => updatable.Set(extract, assigned);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class RowSort {
    public static RowSort<T> Asc<T, TValue>(Expression<Func<T, TValue>> member, NullOrder nulls = NullOrder.Last) where T : class
        => new(ColumnRef.Of(member), SortOrder.Ascending, nulls);

    public static RowSort<T> Desc<T, TValue>(Expression<Func<T, TValue>> member, NullOrder nulls = NullOrder.Last) where T : class
        => new(ColumnRef.Of(member), SortOrder.Descending, nulls);
}

public static class FieldUpdate {
    public static FieldUpdate<T> Set<T, TValue>(Expression<Func<T, TValue>> member, TValue value) where T : class where TValue : notnull => new(ColumnRef.Of(member), FilterValue.Optioned(value));

    public static FieldUpdate<T> Clear<T, TValue>(Expression<Func<T, Option<TValue>>> member) where T : class => new(ColumnRef.Of(member), None);
}

public static class Tables {
    public static Fin<RowCursor<T>> Cursor<T>(T row, Seq<RowSort<T>> order) where T : class => Cursor(row, order.Map(static sort => sort.Column));

    public static Fin<RowCursor<T>> Cursor<T>(T row, Seq<ColumnRef<T>> columns) where T : class
        => row is null
            ? Fault.Of(StorageReason.Invalid, (Row: typeof(T), Columns: columns.Map(static column => column.MemberName)))
            : columns.Traverse(column => column.ReadValue(row).Map(value => (Column: column, Value: value)))
                .As()
                .Map(static values => new RowCursor<T>(values.Strict()));

    public static Operation<Seq<T>> Select<T>(Option<Filter<T>> where = default, Seq<(ColumnRef<T> Column, SortOrder Order)> order = default, Option<int> limit = default)
        where T : class => new(Replay.Idempotent, (target, scope, _) => target.SelectRows(where, order, limit, scope));

    public static Operation<Seq<T>> Select<T>(Seq<RowSort<T>> sortBy, Option<Filter<T>> where = default, Option<RowCursor<T>> after = default, Option<int> limit = default)
        where T : class => new(Replay.Idempotent, (target, scope, _) => target.SelectRows(where, sortBy, after, limit, scope));

    public static Operation<long> Count<T>(Option<Filter<T>> where = default) where T : class
        => new(Replay.Idempotent, (target, scope, _) => target.CountRows(where, scope));

    public static Operation<bool> Exists<T>(Option<Filter<T>> where = default) where T : class
        => new(Replay.Idempotent, (target, scope, _) => target.ExistsRows(where, scope));

    public static Operation<Seq<TResult>> Query<TResult>(Func<IDataContext, IQueryable<TResult>> build) => new(Replay.Idempotent, (target, scope, _) => target.QueryRows(build, scope));

    /// <summary>Consumes rows while the query session is open. Pass the supplied cancellation token to the enumerator.</summary>
    public static Operation<TResult> Query<TRow, TResult>(Func<IDataContext, IQueryable<TRow>> build,
        Func<IAsyncEnumerable<TRow>, CancellationToken, ValueTask<TResult>> consume)
        => new(Replay.Once, (target, scope, _) => target.StreamRows(build, consume, scope));

    /// <summary>Inserts rows from an asynchronous source using the provider's bulk loader.</summary>
    public static Operation<long> BulkCopy<TRow>(IAsyncEnumerable<TRow> rows) where TRow : class
        => new(Replay.Once, (target, scope, _) => Scope.Writable(scope).Bind(_ => target.CopyRows(rows, scope)));

    /// <summary>Inserts a projection into the mapped table in one SQL statement.</summary>
    public static Operation<long> Insert<TSource, TRow>(Func<IDataContext, IQueryable<TSource>> source, Expression<Func<TSource, TRow>> project) where TRow : class
        => Operation.For<SqlInterpreter, long>(Replay.Atomic, (engine, scope) => Scope.Writable(scope)
            .Bind(_ => engine.Session(SqlAccess.Write, db => SqlTables.Insert(db, source, project), scope: scope)));

    public static Operation<long> Write<T>(WriteMode mode, Seq<T> rows) where T : class
        => new(mode is WriteMode.Insert or WriteMode.BulkCopy ? Replay.Atomic : Replay.Idempotent,
            (target, scope, _) => Scope.Writable(scope).Bind(_ => target.WriteRows(mode, rows, scope)));

    public static Operation<long> Update<T>(Filter<T> where, Seq<FieldUpdate<T>> updates) where T : class
        => new(Replay.Idempotent, (target, scope, _) => Scope.Writable(scope).Bind(_ => target.UpdateRows(where, updates, scope)));

    public static Operation<long> Delete<T>(Filter<T> where) where T : class => new(Replay.Idempotent, (target, scope, _) => Scope.Writable(scope).Bind(_ => target.DeleteRows(where, scope)));
}
