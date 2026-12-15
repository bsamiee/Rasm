using System.Collections.Generic;
using System.Linq.Expressions;
using System.Reflection;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization.Metadata;
using MessagePack;
using NodaTime;

namespace Rasm.Data.Documents;

// --- [MODELS] --------------------------------------------------------------------------

[MessagePackObject(true)]
public sealed record Stored<T>(string Key, T Value, Revision Revision, Instant UpdatedAt, long ByteCount, Option<int> SchemaVersion);

public closed record MergeOutcome<T> {
    public sealed record Merged(T Value) : MergeOutcome<T>;

    public sealed record Conflicted(T Draft, Seq<(string Pointer, Option<string> Base, Option<string> Local, Option<string> Remote)> Conflicts) : MergeOutcome<T>;
}

public sealed record KeyRule<T> {
    internal KeyRule(Func<JsonTypeInfo, Fin<(string Pointer, string Key)>> resolve) => Resolve = resolve;

    internal Func<JsonTypeInfo, Fin<(string Pointer, string Key)>> Resolve { get; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class KeyRule {
    public static KeyRule<T> Of<T, TItem, TKey>(Expression<Func<T, IEnumerable<TItem>>> array, Expression<Func<TItem, TKey>> key)
        => new(info => from path in Members(array.Body).Filter(static path => !path.IsEmpty).ToFin(Fault.Of(DataReason.Invalid, (Rule: typeof(T), Array: array.ToString())))
                       from found in path.FoldM(
                               (Info: info, Pointer: string.Empty),
                               (held, member) => Named(Element(held.Info), member)
                                   .Map(property => (Info: info.Options.GetTypeInfo(property.PropertyType), Pointer: $"{held.Pointer}/{Escaped(property.Name)}")))
                           .As()
                       from items in Fault.Unless(
                           found.Info is { Kind: JsonTypeInfoKind.Enumerable, ElementType: { } element } && typeof(TItem).IsAssignableFrom(element),
                           DataReason.Invalid,
                           (Rule: typeof(T), Array: array.ToString(), Item: typeof(TItem)))
                       from member in Members(key.Body).Filter(static path => path.Count is 1).Bind(static path => path.Head)
                           .ToFin(Fault.Of(DataReason.Invalid, (Rule: typeof(TItem), Key: key.ToString())))
                       from named in Named(info.Options.GetTypeInfo(typeof(TItem)), member)
                       select (found.Pointer, named.Name));

    internal static string Escaped(string name) => name.Replace("~", "~0", StringComparison.Ordinal).Replace("/", "~1", StringComparison.Ordinal);

    private static Option<Seq<MemberInfo>> Members(Expression? node)
        => node switch {
            UnaryExpression { NodeType: ExpressionType.Convert or ExpressionType.ConvertChecked or ExpressionType.TypeAs, Operand: var inner } => Members(inner),
            MemberExpression { Member: var member, Expression: var owner } => Members(owner).Map(path => path.Add(member)),
            MethodCallExpression { Arguments: [.., LambdaExpression { Body: var items }] } call => Nested(call, items),
            MethodCallExpression { Arguments: [.., UnaryExpression { NodeType: ExpressionType.Quote, Operand: LambdaExpression { Body: var items } }] } call => Nested(call, items),
            ParameterExpression => Some(Seq<MemberInfo>()),
            _ => None,
        };

    private static Option<Seq<MemberInfo>> Nested(MethodCallExpression call, Expression items)
        => from outer in Members(call.Object ?? call.Arguments[0])
           from inner in Members(items)
           select outer + inner;

    private static JsonTypeInfo Element(JsonTypeInfo info)
        => info switch {
            { Kind: JsonTypeInfoKind.Enumerable, ElementType: { } element } => info.Options.GetTypeInfo(element),
            _ => info,
        };

    private static Fin<JsonPropertyInfo> Named(JsonTypeInfo owner, MemberInfo member)
        => toSeq(owner.Properties)
            .Find(property => property.AttributeProvider is MemberInfo declared && declared.HasSameMetadataDefinitionAs(member))
            .ToFin(Fault.Of(DataReason.Invalid, (owner.Type, Member: member.Name)));
}

public static class Document {

    // --- [OPERATIONS]

    public static Op<Option<Stored<Either<EncodedBytes, T>>>> Get<T>(string collection, string key, StoreCodec<T> codec, Option<int> maxSchemaVersion = default)
        => new Planned<Option<Stored<Either<EncodedBytes, T>>>>(true, (target, _) => target.GetDocument(collection, key).Then(found => IO.lift(found
            .Traverse(stored => (stored.SchemaVersion.Exists(version => maxSchemaVersion.Exists(max => version > max))
                    ? Fin.Succ(Left<EncodedBytes, T>(stored.Value))
                    : codec.Decode(stored.Value).Map(Right<EncodedBytes, T>))
                .Map(value => new Stored<Either<EncodedBytes, T>>(stored.Key, value, stored.Revision, stored.UpdatedAt, stored.ByteCount, stored.SchemaVersion)))
            .As())));

    public static Op<Revision> Put<T>(string collection, string key, T value, StoreCodec<T> codec, Option<Precondition> when = default, Option<int> schemaVersion = default)
        => codec.Encode(value).Hooked<Revision>(when.IsNone, (target, content) => target.PutDocument(collection, key, content, schemaVersion, when));

    public static Op<Revision> Put(string collection, string key, EncodedBytes content, Option<Precondition> when = default, Option<int> schemaVersion = default)
        => new Planned<Revision>(when.IsNone, (target, _) => target.PutDocument(collection, key, content, schemaVersion, when));

    public static Op<bool> Delete(string collection, string key, Option<Precondition> when = default)
        => new Planned<bool>(when.IsNone, (target, _) => target.DeleteDocument(collection, key, when));

    public static Op<Seq<Stored<Unit>>> List(string collection, Option<string> prefix = default, Option<int> limit = default)
        => new Planned<Seq<Stored<Unit>>>(true, (target, _) => target.ListDocuments(collection, prefix, limit));

    // --- [MERGES]

    public static Fin<MergeOutcome<T>> Merge<T>(T ancestor, T local, T remote, JsonTypeInfo<T> info, Seq<KeyRule<T>> keyRules = default)
        => from rules in keyRules.Traverse(rule => rule.Resolve(info)).As().Map(static resolved => toMap(resolved))
           from trees in Try.lift(() => (Ancestor: JsonSerializer.SerializeToNode(ancestor, info), Local: JsonSerializer.SerializeToNode(local, info),
                   Remote: JsonSerializer.SerializeToNode(remote, info)))
               .Run()
               .MapFail(error => Fault.Of(DataReason.Invalid, typeof(T), inner: error))
           let merged = Merged(rules, string.Empty, Some(string.Empty), new Side.Held(trees.Ancestor), new Side.Held(trees.Local), new Side.Held(trees.Remote)).Run()
           from draft in Try.lift(() => Optional(JsonSerializer.Deserialize(merged.Value.Node, info)))
               .Run()
               .MapFail(error => Fault.Of(DataReason.Unreadable, typeof(T), inner: error))
               .Bind(found => found.ToFin(Fault.Of(DataReason.Unreadable, typeof(T))))
           select merged.Output switch {
               { IsEmpty: true } => (MergeOutcome<T>)new MergeOutcome<T>.Merged(draft),
               var conflicts => new MergeOutcome<T>.Conflicted(draft, conflicts),
           };

    private static Writer<Seq<(string Pointer, Option<string> Base, Option<string> Local, Option<string> Remote)>, Side> Merged(
        Map<string, string> rules, string pointer, Option<string> schema, Side ancestor, Side local, Side remote)
        => (Keyed(schema.Bind(rules.Find), schema, ancestor, local, remote) || Fields(schema, ancestor, local, remote))
            .Map(split => split.Children
                .Traverse(child => Merged(rules, $"{pointer}/{KeyRule.Escaped(child.Name)}", split.Schema(child.Name), child.Ancestor, child.Local, child.Remote)
                    .Map(draft => (child.Name, Draft: draft)))
                .As()
                .Map(Side (drafts) => new Side.Held(split.Rebuild(drafts.Choose(static draft => draft.Draft switch {
                    Side.Held { Value: var value } => Some((draft.Name, Node: value)),
                    Side.Absent => None,
                })))))
            .IfNone(() => Writer.write<Seq<(string Pointer, Option<string> Base, Option<string> Local, Option<string> Remote)>, Side>(
                (local.Same(ancestor), remote.Same(ancestor) || remote.Same(local)) switch {
                    (_, true) => (local.Cloned, []),
                    (true, false) => (remote.Cloned, []),
                    (false, false) => (local.Cloned, [(pointer, ancestor.Text, local.Text, remote.Text)]),
                }));

    private static Option<Split> Keyed(Option<string> key, Option<string> schema, Side ancestor, Side local, Side remote)
        => from name in key
           from mine in Elements(local, name)
           from theirs in Elements(remote, name)
           from held in Based(ancestor, side => Elements(side, name))
           select new Split(
               Aligned(
                   Ordered(held.Map(static row => row.Name), mine.Map(static row => row.Name), theirs.Map(static row => row.Name)),
                   toHashMap(held),
                   toHashMap(mine),
                   toHashMap(theirs)),
               _ => schema,
               static drafts => new JsonArray([.. drafts.Map(static draft => draft.Node)]));

    private static Option<Split> Fields(Option<string> schema, Side ancestor, Side local, Side remote)
        => from mine in Properties(local)
           from theirs in Properties(remote)
           from held in Based(ancestor, Properties)
           let children = Aligned((held + mine + theirs).Map(static row => row.Name), toHashMap(held), toHashMap(mine), toHashMap(theirs))
           where children
               .Filter(static child => child.Name.StartsWith('$'))
               .ForAll(child => child.Local.Same(child.Remote) && (ancestor is Side.Absent || child.Ancestor.Same(child.Local)))
           select new Split(
               children,
               name => schema.Map(path => $"{path}/{KeyRule.Escaped(name)}"),
               static drafts => new JsonObject(drafts.Map(static draft => KeyValuePair.Create(draft.Name, draft.Node))));

    private static Option<Seq<(string Name, Side Child)>> Based(Side ancestor, Func<Side, Option<Seq<(string Name, Side Child)>>> read)
        => ancestor switch {
            Side.Absent => Some(Seq<(string Name, Side Child)>()),
            Side.Held => read(ancestor),
        };

    private static Option<Seq<(string Name, Side Child)>> Elements(Side side, string key)
        => side.Node switch {
            JsonArray elements => toSeq(elements)
                .Traverse(element => element is JsonObject keyed && keyed.TryGetPropertyValue(key, out JsonNode? id)
                    ? Some((Name: id?.ToJsonString() ?? "null", Child: (Side)new Side.Held(keyed)))
                    : None)
                .As()
                .Filter(static rows => rows.Map(static row => row.Name).Distinct().Count == rows.Count),
            _ => None,
        };

    private static Option<Seq<(string Name, Side Child)>> Properties(Side side)
        => side.Node switch {
            JsonObject fields => Some(toSeq(fields).Map(static field => (Name: field.Key, Child: (Side)new Side.Held(field.Value)))),
            _ => None,
        };

    private static Seq<string> Ordered(Seq<string> ancestor, Seq<string> local, Seq<string> remote) {
        (Seq<string> spine, Seq<string> grafts) = (Moved(ancestor, local), Moved(ancestor, remote)) switch {
            (false, true) => (remote, local),
            (_, _) => (local, remote),
        };
        LanguageExt.HashSet<string> held = toHashSet(spine);
        HashMap<Option<string>, Seq<string>> runs = grafts
            .Fold(
                (Anchor: Option<string>.None, Runs: HashMap<Option<string>, Seq<string>>()),
                (state, key) => held.Contains(key) ? (Some(key), state.Runs) : (state.Anchor, state.Runs.AddOrUpdate(state.Anchor, run => run.Add(key), Seq(key))))
            .Runs;
        return runs.Find(Option<string>.None).IfNone(Seq<string>()) + spine.Bind(key => key.Cons(runs.Find(Some(key)).IfNone(Seq<string>())));
    }

    private static bool Moved(Seq<string> ancestor, Seq<string> side)
        => toHashSet(ancestor) is var before && toHashSet(side) is var after && side.Filter(key => before.Contains(key)) != ancestor.Filter(key => after.Contains(key));

    private static Seq<(string Name, Side Ancestor, Side Local, Side Remote)> Aligned(Seq<string> names, HashMap<string, Side> ancestor, HashMap<string, Side> local,
        HashMap<string, Side> remote)
        => names.Distinct().Map(name => (name, Found(ancestor, name), Found(local, name), Found(remote, name)));

    private static Side Found(HashMap<string, Side> side, string name) => side.Find(name).IfNone(static () => new Side.Absent());

    // --- [TREES]

    private closed record Side {
        internal JsonNode? Node
            => this switch {
                Held { Value: var value } => value,
                Absent => null,
            };

        internal Side Cloned
            => this switch {
                Held { Value: var value } => new Held(value?.DeepClone()),
                Absent absent => absent,
            };

        internal Option<string> Text
            => this switch {
                Held { Value: var value } => Some(value?.ToJsonString() ?? "null"),
                Absent => None,
            };

        internal bool Same(Side other)
            => (this, other) switch {
                (Held { Value: var left }, Held { Value: var right }) => JsonNode.DeepEquals(left, right),
                (Absent, Absent) => true,
                (Held, Absent) or (Absent, Held) => false,
            };

        internal sealed record Held(JsonNode? Value) : Side;

        internal sealed record Absent : Side;
    }

    private sealed record Split(Seq<(string Name, Side Ancestor, Side Local, Side Remote)> Children, Func<string, Option<string>> Schema,
        Func<Seq<(string Name, JsonNode? Node)>, JsonNode> Rebuild);
}

public static class KeyValue {
    public static Op<Option<T>> Get<T>(string keyspace, string key, StoreCodec<T> codec)
        => new Planned<Option<T>>(true, (target, _) => target.GetValue(keyspace, key).Then(found => IO.lift(found.Traverse(codec.Decode).As())));

    public static Op<Unit> Set<T>(string keyspace, string key, T value, StoreCodec<T> codec, Option<Precondition> when = default, Option<NodaTime.Duration> expiry = default)
        => codec.Encode(value).Hooked<Unit>(when.IsNone, (target, bytes) => target.SetValue(keyspace, key, bytes, when, expiry));

    public static Op<bool> Remove(string keyspace, string key, Option<Precondition> when = default)
        => new Planned<bool>(when.IsNone, (target, _) => target.RemoveValue(keyspace, key, when));

    public static Op<Seq<string>> Scan(string keyspace, Option<string> prefix = default, Option<int> limit = default)
        => new Planned<Seq<string>>(true, (target, _) => target.ScanValues(keyspace, prefix, limit));
}
