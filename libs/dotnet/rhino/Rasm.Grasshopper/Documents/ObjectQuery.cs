using System.ComponentModel;
using Grasshopper2.Components;
using Grasshopper2.Doc;
using Grasshopper2.Extensions;
using Grasshopper2.Framework;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Special;
using Grasshopper2.SpecialObjects;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Flex;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using SuperLinq;

namespace Rasm.Grasshopper.Documents;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union ObjectQuery(IDocumentObject, Seq<IDocumentObject>, Seq<Guid>, Func<Document, Seq<IDocumentObject>>) {

    // --- [SEARCHES]

    public static ObjectQuery Everything { get; } = Of(static document => toSeq(document.Objects.Forwards));

    public static ObjectQuery Of(Func<Document, Seq<IDocumentObject>> search) => new(search);

    public static ObjectQuery Selected(bool secondary = false)
        => Of(document => toSeq(secondary ? document.Objects.PrimaryAndSecondary.Where(static member => member.Selected) : document.Objects.SelectedObjects));

    public static ObjectQuery Picked(SelectionResult hit)
        => Of(document => !ReferenceEquals(hit.Document, document) ? [] : Relationship.Found(document, hit.Kind switch {
            Pick.ForegroundObject or Pick.BackgroundObject => [hit.ObjectUnderPick],
            Pick.Inlet => [hit.InletUnderPick],
            Pick.Outlet => [hit.OutletUnderPick],
            Pick.Wire => [hit.WireUnderPick.Source, hit.WireUnderPick.Target],
            _ => [],
        }));

    public static ObjectQuery Matching(string pattern) {
        string wildcard = pattern.AsSpan().ContainsAny('*', '?') ? pattern : $"*{pattern}*";
        bool Matches(string? name) => !string.IsNullOrEmpty(name) && name.WildcardMatch(wildcard, StringComparison.OrdinalIgnoreCase);
        return Everything.Where(member => Matches(member.Nomen.Name) || Matches(member.UserName) || Matches(member.DisplayName) || Matches(member.GetType().Name));
    }

    public static ObjectQuery Within(WindowSelection window, float fuzz = 0f)
        => Everything.Where(member => member.Attributes is { } attributes && window.Selects(attributes.Bounds, fuzz));

    public static ObjectQuery Reporting(MessageLevel level)
        => Everything.Where(member => member.IterateOverAllMessages().Any(message => message.Level == level));

    public static ObjectQuery Wired(IParameter start, Side side)
        => Of(document => start.Document != document ? [] : start.Cons(Reachability.From(Seq(start), members => members
            .Filter(member => member == start || member.Kind is Kind.Floating)
            .Bind(member => WireGraph.Ends(document, side is Side.Input ? member.Inputs : member.Outputs)))).Map<IDocumentObject>(static member => member));

    // --- [COMBINING]

    public ObjectQuery Where(Func<IDocumentObject, bool> holds) {
        ObjectQuery source = this;
        return Of(document => source.Find(document).Filter(holds));
    }

    public ObjectQuery Related(Relationship by, int depth = int.MaxValue, Func<IDocumentObject, bool>? through = null) {
        ObjectQuery source = this;
        return Of(document => by.Reach(document, source.Find(document).Map(member => by == Relationship.Pinning
            ? member.InstanceId
            : Connectivity.GetConnectiveId(member)), depth, through ?? (static _ => true)));
    }

    public static ObjectQuery operator |(ObjectQuery left, ObjectQuery right)
        => Of(document => toSeq(left.Find(document).UnionBy(right.Find(document), static member => member.InstanceId)));

    public static ObjectQuery operator &(ObjectQuery left, ObjectQuery right)
        => Of(document => toSeq(left.Find(document).IntersectBy(right.Find(document).Map(static member => member.InstanceId), static member => member.InstanceId)));

    public static ObjectQuery operator -(ObjectQuery left, ObjectQuery right)
        => Of(document => toSeq(left.Find(document).ExceptBy(right.Find(document).Map(static member => member.InstanceId), static member => member.InstanceId)));

    // --- [READING]

    public Seq<IDocumentObject> Find(Document document)
        => this switch {
            IDocumentObject member => Relationship.Found(document, [member.InstanceId]),
            Seq<IDocumentObject> members => Relationship.Found(document, members.Map(static member => member.InstanceId)),
            Seq<Guid> ids => Relationship.Found(document, ids),
            Func<Document, Seq<IDocumentObject>> search => search(document).Strict(),
            null => [],
        };

    internal Fin<Seq<IDocumentObject>> Resolved(Document document)
        => this switch {
            IDocumentObject member => DocumentEdit.Member(document, member).Map(_ => Seq(member)),
            Seq<IDocumentObject> members => toSeq(members.DistinctBy(static member => member.InstanceId))
                .Traverse(member => DocumentEdit.Member(document, member).Map(_ => member)).As(),
            Seq<Guid> ids => ids.Distinct().Traverse(id => Conversions.Required(document.Objects.Find(id), subject: id)).As(),
            Func<Document, Seq<IDocumentObject>> search => search(document).Strict(),
            null => Seq<IDocumentObject>(),
        };

    public IO<int> Select(Document document, SelectionMode mode) {
        ObjectQuery query = this;
        return IO.lift(() => Conversions.Known(mode).Map(known => Changed(document, known, query.Find(document)))).OnMainThread;
    }

    private static int Changed(Document document, SelectionMode mode, Seq<IDocumentObject> found) {
        HashSet<Guid> reached = mode is SelectionMode.Promote ? toHashSet(found.Map(static member => member.InstanceId)) : [];
        Seq<(IDocumentObject Object, ObjectSelection Selection)> changes = toSeq(
            from member in mode is SelectionMode.Promote ? document.Objects.PrimaryAndSecondary : found.AsEnumerable()
            let selected = member.Selected
            let wanted = mode switch {
                SelectionMode.Promote => reached.Contains(member.InstanceId),
                SelectionMode.Include => true,
                SelectionMode.Exclude => false,
                SelectionMode.Inverse => !selected,
            }
            where selected != wanted
            select (member, wanted ? ObjectSelection.Selected : ObjectSelection.Unselected)).Strict();
        return changes.Iter(static change => change.Object.Selection = change.Selection).Return(changes.Count);
    }
}

[SmartEnum]
public sealed partial class Relationship {
    public static readonly Relationship Inputs = new("Sources", static (document, graph, ids) =>
        toSeq(graph.Value.FindNodes(ids).SelectMany(graph.Value.FindImmediateInputs).Select(static node => node.Id))
            + Found(document, ids).Choose(Heard));
    public static readonly Relationship Outputs = new("Recipients", static (document, graph, ids) =>
        toSeq(graph.Value.FindNodes(ids).SelectMany(graph.Value.FindImmediateOutputs).Select(static node => node.Id))
            + Found(document, ids).Filter(static member => member is Shout).Bind(shout => toSeq(document.Objects.Forwards)
                .Filter(member => Heard(member) == Some(shout.InstanceId)).Map(static listen => listen.InstanceId)));
    public static readonly Relationship Neighbours = new("Neighbours", static (document, graph, ids) => Inputs.Next(document, graph, ids) + Outputs.Next(document, graph, ids));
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

    [Description("Grasshopper draws no wire from a Shout to what listens to it, and its connectivity has none either")]
    private static Option<Guid> Heard(IDocumentObject member)
        => member is Listen { DependencyIndex: Listen.Dependency.Local, ShoutId: var shout } ? Conversions.Present(shout) : None;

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
