using System.Linq.Expressions;
using LinqToDB.Mapping;
using Rasm.Storage.Records;

namespace Rasm.Storage.Tests.Contracts;

// --- [FIXTURES] ------------------------------------------------------------------------

internal static class Schemas {
    extension(StoreSchema schema) {
        internal StoreSchema Table<T, TKey>(string name, Expression<Func<T, TKey>> key, Seq<SchemaSpec<T>> specs = default,
            Seq<Retirement<T>> retirements = default) where T : class
            => schema.Entity(map => map.HasAttribute(new TableAttribute(name) { IsColumnAttributeRequired = false }).HasPrimaryKey(key), specs, retirements);
    }
}
