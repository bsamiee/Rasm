using System.Collections.Generic;
using System.Linq.Expressions;
using System.Reflection;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization.Metadata;

namespace Rasm.Storage.Documents;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record MergeOutcome<T> {
    public sealed record Merged(T Value) : MergeOutcome<T>;

    public sealed record Conflicted(T Draft, Seq<(string Pointer, Option<string> Base, Option<string> Local, Option<string> Remote)> Conflicts) : MergeOutcome<T>;
}

public sealed record ThreeWayMerge<T>(JsonTypeInfo<T> Info) {
    private Fin<Map<string, string>> Keys { get; init; } = Map<string, string>();

    public ThreeWayMerge<T> Keyed<TItem, TKey>(Expression<Func<T, IEnumerable<TItem>>> array, Expression<Func<TItem, TKey>> key)
        => this with {
            Keys = from held in (Keys, ElementKey.Of(Info, array, key)).Apply(static (keys, added) => (Known: keys, Added: added)).As()
                   from single in Fault.Unless(
                       held.Known.Find(held.Added.Pointer).ForAll(name => string.Equals(name, held.Added.Name, StringComparison.Ordinal)),
                       StorageReason.Invalid,
                       held)
                   select held.Known.AddOrUpdate(held.Added.Pointer, held.Added.Name),
        };

    public Fin<MergeOutcome<T>> Merge(T ancestor, T local, T remote)
        => from keys in Keys
           from trees in Try.lift(() => (Ancestor: JsonSerializer.SerializeToNode(ancestor, Info), Local: JsonSerializer.SerializeToNode(local, Info),
                   Remote: JsonSerializer.SerializeToNode(remote, Info)))
               .Run()
               .MapFail(error => Fault.Of(StorageReason.Invalid, typeof(T), inner: error))
           from merged in TreeMerge.Of(keys, trees.Ancestor, trees.Local, trees.Remote)
           from draft in Try.lift(() => Optional(merged.Value.Node.Deserialize(Info)))
               .Run()
               .MapFail(error => Fault.Of(StorageReason.Unreadable, typeof(T), inner: error))
               .Bind(found => found.Match<Fin<(T Value, Unit Tag)>>(
                   Some: static value => (value, unit),
                   None: () => merged.Value.Node is null && trees.Local is null ? (local, unit)
                       : merged.Value.Node is null && trees.Remote is null ? (remote, unit)
                       : Fault.Of(StorageReason.Unreadable, typeof(T))))
           select merged.Conflicts switch {
               { IsEmpty: true } => (MergeOutcome<T>)new MergeOutcome<T>.Merged(draft.Value),
               var conflicts => new MergeOutcome<T>.Conflicted(draft.Value, conflicts),
           };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

file static class ElementKey {
    internal static Fin<(string Pointer, string Name)> Of<T, TItem, TKey>(JsonTypeInfo info, Expression<Func<T, IEnumerable<TItem>>> array, Expression<Func<TItem, TKey>> key)
        => from path in Members(array.Body).ToFin(Fault.Of(StorageReason.Invalid, (Merge: typeof(T), Array: array.ToString())))
           from found in path.FoldM((Info: info, Pointer: ""), static (held, member) => Entered(held.Info, held.Pointer, member)).As()
           from items in Fault.Unless(
               found.Info is { Kind: JsonTypeInfoKind.Enumerable, ElementType: { } element } && typeof(TItem).IsAssignableFrom(element),
               StorageReason.Invalid,
               (Merge: typeof(T), Array: array.ToString(), Item: typeof(TItem)))
           from member in Members(key.Body).Filter(static path => path.Count is 1).Bind(static path => path.Head)
               .ToFin(Fault.Of(StorageReason.Invalid, (Item: typeof(TItem), Key: key.ToString())))
           from item in Element(found.Info)
           from named in Named(item, member)
           select (found.Pointer, named.Name);

    private static Fin<(JsonTypeInfo Info, string Pointer)> Entered(JsonTypeInfo info, string pointer, MemberInfo member)
        => from owner in Element(info)
           from property in Named(owner, member)
           from described in Described(owner.Options, property.PropertyType)
           select (Info: described, Pointer: $"{pointer}/{TreeMerge.Escaped(property.Name)}");

    private static Option<Seq<MemberInfo>> Members(Expression? node)
        => node switch {
            UnaryExpression { NodeType: ExpressionType.Convert or ExpressionType.ConvertChecked or ExpressionType.TypeAs, Operand: var inner } => Members(inner),
            MemberExpression { Member: var member, Expression: var owner } => Members(owner).Map(path => path.Add(member)),
            MethodCallExpression { Arguments: [.., LambdaExpression { Body: var items }] } call when IsProjection(call) => Nested(call, items),
            MethodCallExpression { Arguments: [.., UnaryExpression { NodeType: ExpressionType.Quote, Operand: LambdaExpression { Body: var items } }] } call when IsProjection(call) => Nested(call, items),
            ParameterExpression => Some(Seq<MemberInfo>()),
            _ => None,
        };

    private static bool IsProjection(MethodCallExpression call)
        => call.Method.DeclaringType == typeof(Enumerable)
            && call.Method.Name is nameof(Enumerable.Select) or nameof(Enumerable.SelectMany)
            && call.Arguments.Count is 2;

    private static Option<Seq<MemberInfo>> Nested(MethodCallExpression call, Expression items)
        => from outer in Members(call.Object ?? call.Arguments[0])
           from inner in Members(items)
           select outer + inner;

    private static Fin<JsonTypeInfo> Element(JsonTypeInfo info)
        => info switch {
            { Kind: JsonTypeInfoKind.Enumerable, ElementType: { } element } => Described(info.Options, element),
            _ => info,
        };

    private static Fin<JsonTypeInfo> Described(JsonSerializerOptions options, Type type)
        => options.TryGetTypeInfo(type, out JsonTypeInfo? found) ? found : Fault.Of(StorageReason.Invalid, type);

    private static Fin<JsonPropertyInfo> Named(JsonTypeInfo owner, MemberInfo member)
        => toSeq(owner.Properties)
            .Find(property => property.AttributeProvider is MemberInfo declared && declared.HasSameMetadataDefinitionAs(member))
            .ToFin(Fault.Of(StorageReason.Invalid, (owner.Type, Member: member.Name)));
}

file static class TreeMerge {
    internal closed record Side {
        internal sealed record Held(JsonNode? Value) : Side;

        internal sealed record Absent : Side;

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
    }

    internal sealed record Draft(Side Value, Seq<(string Pointer, Option<string> Base, Option<string> Local, Option<string> Remote)> Conflicts);

    private sealed record Split(Seq<(string Name, Side Ancestor, Side Local, Side Remote)> Children, Func<string, Option<string>> Schema,
        Func<Seq<(string Name, JsonNode? Node)>, JsonNode> Rebuild, Option<(Option<string> Base, Option<string> Local, Option<string> Remote)> OrderConflict);

    internal static Fin<Draft> Of(Map<string, string> keys, JsonNode? ancestor, JsonNode? local, JsonNode? remote)
        => Merged(keys, "", Some(""), new Side.Held(ancestor), new Side.Held(local), new Side.Held(remote)).Run();

    internal static string Escaped(string name) => name.Replace("~", "~0", StringComparison.Ordinal).Replace("/", "~1", StringComparison.Ordinal);

    private static Trampoline<Fin<Draft>> Merged(
        Map<string, string> keys, string pointer, Option<string> schema, Side ancestor, Side local, Side remote)
        => (Keyed(schema.Bind(keys.Find), schema, ancestor, local, remote) ||
                (from mine in Properties(local)
                 from theirs in Properties(remote)
                 from held in Based(ancestor, Properties)
                 let children = Aligned((held + mine + theirs).Map(static row => row.Name), toHashMap(held), toHashMap(mine), toHashMap(theirs))
                 where children
                     .Filter(static child => child.Name is ['$', ..])
                     .ForAll(child => child.Local.Same(child.Remote) && (ancestor is Side.Absent || child.Ancestor.Same(child.Local)))
                 select (Fin<Split>)new Split(
                     children,
                     name => schema.Map(path => $"{path}/{Escaped(name)}"),
                     static drafts => new JsonObject(drafts.Map(static draft => KeyValuePair.Create(draft.Name, draft.Node))), None)))
            .Map(candidate => candidate.Match(
                Succ: split => MergedChildren(keys, pointer, split, 0, [], split.OrderConflict.Match(
                    Some: conflict => Seq((pointer, conflict.Base, conflict.Local, conflict.Remote)),
                    None: static () => Seq<(string, Option<string>, Option<string>, Option<string>)>())),
                Fail: error => Trampoline.Pure<Fin<Draft>>(error)))
            .IfNone(() => Trampoline.Pure<Fin<Draft>>(
                (local.Same(ancestor), remote.Same(ancestor) || remote.Same(local)) switch {
                    (_, true) => new Draft(local.Cloned, []),
                    (true, false) => new Draft(remote.Cloned, []),
                    (false, false) => new Draft(local.Cloned, [(pointer, ancestor.Text, local.Text, remote.Text)]),
                }));

    private static Trampoline<Fin<Draft>> MergedChildren(
        Map<string, string> keys,
        string pointer,
        Split split,
        int index,
        Seq<(string Name, JsonNode? Node)> kept,
        Seq<(string Pointer, Option<string> Base, Option<string> Local, Option<string> Remote)> conflicts)
        => index >= split.Children.Count
            ? Trampoline.Pure<Fin<Draft>>(
                new Draft(new Side.Held(split.Rebuild(kept)), conflicts))
            : Trampoline.More(() => {
                (string name, Side childAncestor, Side childLocal, Side childRemote) = split.Children[index];
                return Merged(keys, $"{pointer}/{Escaped(name)}", split.Schema(name), childAncestor, childLocal, childRemote)
                    .Bind(result => result.Match(Succ: child => MergedChildren(
                        keys,
                        pointer,
                        split,
                        index + 1,
                        child.Value switch {
                            Side.Held { Value: var value } => kept.Add((name, value)),
                            Side.Absent => kept,
                        },
                        conflicts + child.Conflicts),
                        Fail: error => Trampoline.Pure<Fin<Draft>>(error)));
            });

    private static Option<Fin<Split>> Keyed(Option<string> key, Option<string> schema, Side ancestor, Side local, Side remote)
        => key.Filter(_ => local.Node is JsonArray && remote.Node is JsonArray && (ancestor is Side.Absent || ancestor.Node is JsonArray))
            .Map(name => from mine in Elements(local, name).ToFin(Fault.Of(StorageReason.Invalid, (schema, name, Side: nameof(local))))
                         from theirs in Elements(remote, name).ToFin(Fault.Of(StorageReason.Invalid, (schema, name, Side: nameof(remote))))
                         from held in Based(ancestor, side => Elements(side, name)).ToFin(Fault.Of(StorageReason.Invalid, (schema, name, Side: nameof(ancestor))))
                         let order = Ordered(held.Map(static row => row.Name), mine.Map(static row => row.Name), theirs.Map(static row => row.Name))
                         select new Split(
                             Aligned(order.Names, toHashMap(held), toHashMap(mine), toHashMap(theirs)),
                             _ => schema,
                             static drafts => new JsonArray([.. drafts.Map(static draft => draft.Node)]),
                             order.Conflicted ? Some((ancestor.Text, local.Text, remote.Text)) : None));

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

    private static (Seq<string> Names, bool Conflicted) Ordered(Seq<string> ancestor, Seq<string> local, Seq<string> remote) {
        LanguageExt.HashSet<string> original = toHashSet(ancestor);
        LanguageExt.HashSet<string> mine = toHashSet(local);
        LanguageExt.HashSet<string> theirs = toHashSet(remote);
        bool Shared(string key) => original.Contains(key) && mine.Contains(key) && theirs.Contains(key);
        Seq<string> baseline = ancestor.Filter(Shared);
        Seq<string> localOrder = local.Filter(Shared);
        Seq<string> remoteOrder = remote.Filter(Shared);
        bool localMoved = localOrder != baseline;
        bool remoteMoved = remoteOrder != baseline;
        bool conflict = localMoved && remoteMoved && localOrder != remoteOrder;
        (Seq<string> spine, Seq<string> grafts, LanguageExt.HashSet<string> held) = !localMoved && remoteMoved ? (remote, local, theirs) : (local, remote, mine);
        HashMap<Option<string>, Seq<string>> runs = grafts
            .Fold(
                (Anchor: Option<string>.None, Runs: HashMap<Option<string>, Seq<string>>()),
                (state, key) => held.Contains(key) ? (Some(key), state.Runs) : (state.Anchor, state.Runs.AddOrUpdate(state.Anchor, run => run.Add(key), Seq(key))))
            .Runs;
        return (runs.Find(Option<string>.None).IfNone(Seq<string>()) + spine.Bind(key => key.Cons(runs.Find(Some(key)).IfNone(Seq<string>()))), conflict);
    }

    private static Seq<(string Name, Side Ancestor, Side Local, Side Remote)> Aligned(Seq<string> names, HashMap<string, Side> ancestor, HashMap<string, Side> local,
        HashMap<string, Side> remote) => names.Distinct().Map(name => (name, Found(ancestor, name), Found(local, name), Found(remote, name)));

    private static Side Found(HashMap<string, Side> side, string name) => side.Find(name).IfNone(static () => new Side.Absent());
}
