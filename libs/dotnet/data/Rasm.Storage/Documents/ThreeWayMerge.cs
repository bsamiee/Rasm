using System.Collections.Generic;
using System.Linq.Expressions;
using System.Reflection;
using System.Text.Json;
using System.Text.Json.Nodes;
using System.Text.Json.Serialization.Metadata;

namespace Rasm.Storage.Documents;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MergeOutcome<T>(T Value, Seq<(string Pointer, Option<string> Base, Option<string> Local, Option<string> Remote)> Conflicts);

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
           select new MergeOutcome<T>(draft.Value, merged.Conflicts);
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
            UnaryExpression { NodeType: ExpressionType.Convert or ExpressionType.ConvertChecked or ExpressionType.TypeAs or ExpressionType.Quote, Operand: var inner } => Members(inner),
            MemberExpression { Member: var member, Expression: var owner } => Members(owner).Map(path => path.Add(member)),
            LambdaExpression { Body: var body } => Members(body),
            MethodCallExpression { Arguments: [var source, var selector], Method: var method }
                when (method.DeclaringType == typeof(Enumerable) || method.DeclaringType == typeof(Queryable))
                    && method.Name is nameof(Enumerable.Select) or nameof(Enumerable.SelectMany)
                => from outer in Members(source)
                   from inner in Members(selector)
                   select outer + inner,
            ParameterExpression => Some(Seq<MemberInfo>()),
            _ => None,
        };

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
    internal readonly record struct Side(JsonNode? Node);

    extension(Option<Side> side) {
        internal JsonNode? Node => side.IfNone(default(Side)).Node;
        private Option<Side> Cloned => side.Map(static held => new Side(held.Node?.DeepClone()));
        private Option<string> Text => side.Map(static held => held.Node?.ToJsonString() ?? "null");
        private bool Same(Option<Side> other) => side.IsSome == other.IsSome && JsonNode.DeepEquals(side.Node, other.Node);
    }

    internal sealed record Draft(Option<Side> Value, Seq<(string Pointer, Option<string> Base, Option<string> Local, Option<string> Remote)> Conflicts);

    private sealed record Split(Seq<(string Name, Option<Side> Ancestor, Option<Side> Local, Option<Side> Remote)> Children, Func<string, string> Schema,
        Func<Seq<(string Name, JsonNode? Node)>, JsonNode> Rebuild, Option<(Option<string> Base, Option<string> Local, Option<string> Remote)> OrderConflict);

    internal static string Escaped(string name) => name.Replace("~", "~0", StringComparison.Ordinal).Replace("/", "~1", StringComparison.Ordinal);

    // --- [TRAVERSAL]

    internal static Fin<Draft> Of(Map<string, string> keys, JsonNode? ancestor, JsonNode? local, JsonNode? remote)
        => Merged(keys, "", "", Some(new Side(ancestor)), Some(new Side(local)), Some(new Side(remote))).Run();

    private static Trampoline<Fin<Draft>> Merged(
        Map<string, string> keys, string pointer, string schema, Option<Side> ancestor, Option<Side> local, Option<Side> remote)
        => (Keyed(keys.Find(schema), schema, ancestor, local, remote) ||
                (from mine in Properties(local)
                 from theirs in Properties(remote)
                 from held in Based(ancestor, Properties)
                 let children = Aligned((held + mine + theirs).Map(static row => row.Name), toHashMap(held), toHashMap(mine), toHashMap(theirs))
                 where children
                     .Filter(static child => child.Name is ['$', ..])
                     .ForAll(child => child.Local.Same(child.Remote) && (ancestor.IsNone || child.Ancestor.Same(child.Local)))
                 select (Fin<Split>)new Split(
                     children,
                     name => $"{schema}/{Escaped(name)}",
                     static drafts => new JsonObject(drafts.Map(static draft => KeyValuePair.Create(draft.Name, draft.Node))), None)))
            .Map(candidate => candidate.Match(
                Succ: split => MergedChildren(keys, pointer, split, 0, [], split.OrderConflict
                    .Map(conflict => (pointer, conflict.Base, conflict.Local, conflict.Remote)).ToSeq()),
                Fail: error => Trampoline.Pure<Fin<Draft>>(error)))
            .IfNone(() => Trampoline.Pure<Fin<Draft>>(
                (local.Same(ancestor), remote.Same(ancestor) || remote.Same(local)) switch {
                    (_, true) => new Draft(local.Cloned, []),
                    (true, false) => new Draft(remote.Cloned, []),
                    (false, false) => new Draft(local.Cloned, [(pointer, ancestor.Text, local.Text, remote.Text)]),
                }));

    private static Trampoline<Fin<Draft>> MergedChildren(Map<string, string> keys, string pointer, Split split, int index, Seq<(string Name, JsonNode? Node)> kept,
        Seq<(string Pointer, Option<string> Base, Option<string> Local, Option<string> Remote)> conflicts)
        => index >= split.Children.Count
            ? Trampoline.Pure<Fin<Draft>>(new Draft(Some(new Side(split.Rebuild(kept))), conflicts))
            : Trampoline.More(() => {
                (string name, Option<Side> ancestor, Option<Side> local, Option<Side> remote) = split.Children[index];
                return Merged(keys, $"{pointer}/{Escaped(name)}", split.Schema(name), ancestor, local, remote)
                    .Bind(result => result.Match(
                        Succ: child => MergedChildren(keys, pointer, split, index + 1, child.Value.Fold(kept, (rows, held) => rows.Add((name, held.Node))), conflicts + child.Conflicts),
                        Fail: error => Trampoline.Pure<Fin<Draft>>(error)));
            });

    private static Option<Fin<Split>> Keyed(Option<string> key, string schema, Option<Side> ancestor, Option<Side> local, Option<Side> remote)
        => key.Filter(_ => local.Node is JsonArray && remote.Node is JsonArray && (ancestor.IsNone || ancestor.Node is JsonArray))
            .Map(name => from mine in Elements(local, name).ToFin(Fault.Of(StorageReason.Invalid, (schema, name, Side: nameof(local))))
                         from theirs in Elements(remote, name).ToFin(Fault.Of(StorageReason.Invalid, (schema, name, Side: nameof(remote))))
                         from held in Based(ancestor, side => Elements(side, name)).ToFin(Fault.Of(StorageReason.Invalid, (schema, name, Side: nameof(ancestor))))
                         let order = Ordered(held, mine, theirs)
                         select new Split(
                             order.Children,
                             _ => schema,
                             static drafts => new JsonArray([.. drafts.Map(static draft => draft.Node)]),
                             order.Conflicted ? Some((ancestor.Text, local.Text, remote.Text)) : None));

    // --- [CHILDREN]

    private static Option<Seq<(string Name, Side Child)>> Based(Option<Side> ancestor, Func<Option<Side>, Option<Seq<(string Name, Side Child)>>> read)
        => ancestor.IsNone ? Some(Seq<(string Name, Side Child)>()) : read(ancestor);

    private static Option<Seq<(string Name, Side Child)>> Elements(Option<Side> side, string key)
        => side.Node switch {
            JsonArray elements => toSeq(elements)
                .Traverse(element => element is JsonObject keyed && keyed.TryGetPropertyValue(key, out JsonNode? id)
                    ? Some((Name: id?.ToJsonString() ?? "null", Child: new Side(keyed)))
                    : None)
                .As()
                .Filter(static rows => rows.Map(static row => row.Name).Distinct().Count == rows.Count),
            _ => None,
        };

    private static Option<Seq<(string Name, Side Child)>> Properties(Option<Side> side)
        => side.Node switch {
            JsonObject fields => Some(toSeq(fields).Map(static field => (Name: field.Key, Child: new Side(field.Value)))),
            _ => None,
        };

    private static (Seq<(string Name, Option<Side> Ancestor, Option<Side> Local, Option<Side> Remote)> Children, bool Conflicted) Ordered(
        Seq<(string Name, Side Child)> ancestor, Seq<(string Name, Side Child)> local, Seq<(string Name, Side Child)> remote) {
        HashMap<string, Side> original = toHashMap(ancestor);
        HashMap<string, Side> mine = toHashMap(local);
        HashMap<string, Side> theirs = toHashMap(remote);
        bool Shared(string key) => original.ContainsKey(key) && mine.ContainsKey(key) && theirs.ContainsKey(key);
        Seq<string> localNames = local.Map(static row => row.Name);
        Seq<string> remoteNames = remote.Map(static row => row.Name);
        Seq<string> baseline = ancestor.Map(static row => row.Name).Filter(Shared);
        Seq<string> localOrder = localNames.Filter(Shared);
        Seq<string> remoteOrder = remoteNames.Filter(Shared);
        bool localMoved = localOrder != baseline;
        bool remoteMoved = remoteOrder != baseline;
        bool conflict = localMoved && remoteMoved && localOrder != remoteOrder;
        (Seq<string> spine, Seq<string> grafts, HashMap<string, Side> held) = !localMoved && remoteMoved ? (remoteNames, localNames, theirs) : (localNames, remoteNames, mine);
        HashMap<Option<string>, Seq<string>> runs = grafts
            .Fold(
                (Anchor: Option<string>.None, Runs: HashMap<Option<string>, Seq<string>>()),
                (state, key) => held.ContainsKey(key) ? (Some(key), state.Runs) : (state.Anchor, state.Runs.AddOrUpdate(state.Anchor, run => run.Add(key), Seq(key))))
            .Runs;
        Seq<string> names = runs.Find(Option<string>.None).IfNone(Seq<string>()) + spine.Bind(key => key.Cons(runs.Find(Some(key)).IfNone(Seq<string>())));
        return (Aligned(names, original, mine, theirs), conflict);
    }

    private static Seq<(string Name, Option<Side> Ancestor, Option<Side> Local, Option<Side> Remote)> Aligned(Seq<string> names, HashMap<string, Side> ancestor, HashMap<string, Side> local,
        HashMap<string, Side> remote) => names.Distinct().Map(name => (name, ancestor.Find(name), local.Find(name), remote.Find(name)));
}
