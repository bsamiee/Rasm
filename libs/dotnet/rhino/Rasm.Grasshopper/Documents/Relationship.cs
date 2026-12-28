using Grasshopper2.Doc;
using Grasshopper2.Framework;
using Grasshopper2.Parameters;
using Grasshopper2.SpecialObjects;
using Rasm.RhinoCommon.Documents.Host;
using SuperLinq;

namespace Rasm.Grasshopper.Documents;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class Relationship {
    public static readonly Relationship Inputs = new("Sources", static (_, graph, ids) =>
        toSeq(graph.Value.FindNodes(ids).SelectMany(graph.Value.FindImmediateInputs).Select(static node => node.Id)));
    public static readonly Relationship Outputs = new("Recipients", static (_, graph, ids) =>
        toSeq(graph.Value.FindNodes(ids).SelectMany(graph.Value.FindImmediateOutputs).Select(static node => node.Id)));
    public static readonly Relationship Neighbours = new("Neighbours", static (_, graph, ids) =>
        toSeq(graph.Value.FindNodes(ids).SelectMany(node => graph.Value.FindImmediateInputs(node).Concat(graph.Value.FindImmediateOutputs(node))).Select(static node => node.Id)));
    public static readonly Relationship Content = new("Group Content", static (_, graph, ids) =>
        toSeq(graph.Value.FindNodes(ids).OfType<ConnectiveGroup>().SelectMany(static group => group.Contents)));
    public static readonly Relationship Groups = new("Containing Groups", static (document, _, ids) =>
        ids.Bind(id => toSeq(document.Objects.ContainingGroups(id))).Map(static group => group.InstanceId));
    public static readonly Relationship Type = new("Objects Of Same Type", static (document, _, ids) => Kin(document, ids, static type => Some(type)));
    public static readonly Relationship Plugin = new("Objects Of Same Plug-in", static (document, _, ids) => Kin(document, ids, static type =>
        (Optional(ObjectProxies.FindByType(type)).Bind(static proxy => Optional(proxy.Plugin)) || Optional(PluginServer.FindPluginForObject(type))).Map(static owner => owner.Id)));
    public static readonly Relationship Pinning = new("Pins", static (document, _, ids) => Found(document, ids).Bind(member => member switch {
        IPinCushion cushion => toSeq(cushion.Pins.AboveAndBelow).Map(static pin => pin.InstanceId),
        IPin pin => Optional(Pins.FindObject(pin, document)).Map(static cushion => cushion.InstanceId).ToSeq(),
        _ => [],
    }));
    public static readonly Relationship Jumps = new("Jump Partners", static (document, _, ids) => Found(document, ids).Bind(member => member switch {
        JumpObject jump => toSeq(jump.Loop()).Filter(partner => partner != jump).Map(static partner => partner.InstanceId),
        _ => [],
    }));

    public string Noun { get; }

    [UseDelegateFromConstructor]
    internal partial Seq<Guid> Next(Document document, Lazy<Connectivity> graph, Seq<Guid> ids);

    internal Seq<IDocumentObject> Reach(Document document, Seq<Guid> roots, int depth, Func<IDocumentObject, bool> through) {
        Lazy<Connectivity> graph = new(() => document.Objects.Connectivity);
        return Reachability.From(Found(document, roots),
            members => Found(document, Next(document, graph, members.Map(static member => member.InstanceId))).Filter(through), depth).Strict();
    }

    internal static Seq<IDocumentObject> Found(Document document, Seq<Guid> ids) => Conversions.Rows(ids.Distinct().Map(document.Objects.Find));

    private static Seq<Guid> Kin<TKey>(Document document, Seq<Guid> ids, Func<Type, Option<TKey>> key) {
        Func<Type, Option<TKey>> known = memoUnsafe(key);
        HashSet<TKey> shared = toHashSet(Found(document, ids).Choose(member => known(member.GetType())));
        return toSeq(document.Objects.Forwards).Filter(member => known(member.GetType()).Exists(shared.Contains)).Map(static member => member.InstanceId).Strict();
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Reachability {
    public static Seq<T> From<T>(Seq<T> roots, Func<Seq<T>, Seq<T>> next, int depth = int.MaxValue) where T : notnull
        => depth <= 0 || roots.IsEmpty ? [] : toSeq(SuperEnumerable.Generate((Frontier: roots, Seen: toHashSet(roots)), stage => {
            Seq<T> found = next(stage.Frontier).Filter(node => !stage.Seen.Contains(node)).Distinct().Strict();
            return (found, stage.Seen.AddRange(found));
        }).Skip(1).Take(depth).TakeWhile(static stage => !stage.Frontier.IsEmpty).SelectMany(static stage => stage.Frontier));
}
