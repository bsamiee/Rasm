using System.Collections.Generic;
using Grasshopper2.Components;
using Grasshopper2.Doc;
using Grasshopper2.Extensions;
using Grasshopper2.Framework;
using Grasshopper2.Parameters;
using Grasshopper2.Parameters.Special;
using Grasshopper2.SpecialObjects;
using Grasshopper2.UI.Flex;
using Rasm.RhinoCommon;
using Rasm.Traversals;

namespace Rasm.Grasshopper.Documents;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union ObjectQuery(IDocumentObject, Seq<IDocumentObject>, Seq<Guid>, Func<Document, bool, Fin<Seq<IDocumentObject>>>) {
    public static ObjectQuery Everything { get; } = new(static (document, _) => toSeq(document.Objects.Forwards));

    // --- [SEARCHES]

    public static ObjectQuery Selected(bool secondary = false)
        => new((document, _) => toSeq(secondary ? document.Objects.PrimaryAndSecondary.Where(static member => member.Selected) : document.Objects.SelectedObjects));

    public static ObjectQuery Picked(SelectionResult hit)
        => new((document, _) => !ReferenceEquals(hit.Document, document) ? Seq<IDocumentObject>() : Relationship.Found(document, hit.Kind switch {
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
        => new ObjectQuery(start).Mapped((document, _) => start.Cons(GraphSearch.Reach(Seq(start), members => members
            .Filter(member => member == start || member.Kind is Kind.Floating)
            .Bind(member => WireGraph.Ends(document, side is Side.Input ? member.Inputs : member.Outputs)))).Map<IDocumentObject>(static member => member));

    // --- [COMBINING]

    public ObjectQuery Where(Func<IDocumentObject, bool> holds) => Mapped((_, members) => members.Filter(holds));

    public ObjectQuery Related(Relationship by, Option<int> depth = default, Func<IDocumentObject, bool>? through = null)
        => Mapped((document, members) => by.Reach(document, members.Map(member => by == Relationship.Pinning
            ? member.InstanceId : Connectivity.GetConnectiveId(member)), depth, through ?? (static _ => true)));

    public static ObjectQuery operator |(ObjectQuery left, ObjectQuery right)
        => Combined(left, right, static (a, b) => a.UnionBy(b, static member => member.InstanceId));

    public static ObjectQuery operator &(ObjectQuery left, ObjectQuery right)
        => Combined(left, right, static (a, b) => a.IntersectBy(b.Map(static member => member.InstanceId), static member => member.InstanceId));

    public static ObjectQuery operator -(ObjectQuery left, ObjectQuery right)
        => Combined(left, right, static (a, b) => a.ExceptBy(b.Map(static member => member.InstanceId), static member => member.InstanceId));

    private ObjectQuery Mapped(Func<Document, Seq<IDocumentObject>, Seq<IDocumentObject>> map) {
        ObjectQuery source = this;
        return new((document, strict) => source.Resolved(document, strict).Map(members => map(document, members)));
    }

    private static ObjectQuery Combined(ObjectQuery left, ObjectQuery right, Func<Seq<IDocumentObject>, Seq<IDocumentObject>, IEnumerable<IDocumentObject>> combine)
        => new((document, strict) =>
            from a in left.Resolved(document, strict)
            from b in right.Resolved(document, strict)
            select toSeq(combine(a, b)));

    // --- [READING]

    public Seq<IDocumentObject> Find(Document document) => Resolved(document, strict: false).IfFail(Seq<IDocumentObject>());

    internal Fin<Seq<IDocumentObject>> Resolved(Document document, bool strict = true) {
        Fin<Seq<IDocumentObject>> Members(Seq<IDocumentObject> members)
            => toSeq(members.Distinct<IDocumentObject>(ReferenceEqualityComparer.Instance)).Traverse(member => DocumentEdit.Member(document, member).Map(_ => member)).As();

        return this switch {
            IDocumentObject member => DocumentEdit.Member(document, member).Map(_ => Seq(member)),
            Seq<IDocumentObject> members => Members(members),
            Seq<Guid> ids when !strict => Relationship.Found(document, ids),
            Seq<Guid> ids => ids.Distinct().Traverse(id => Conversions.Required(document.Objects.Find(id), subject: id)).As(),
            Func<Document, bool, Fin<Seq<IDocumentObject>>> search => search(document, strict).Bind(Members),
            null => Seq<IDocumentObject>(),
        };
    }

    public IO<int> Select(Document document, SelectionMode mode) {
        ObjectQuery query = this;
        return IO.lift(() => Conversions.Known(mode).Bind(known => query.Resolved(document, strict: false).Map(found => Changed(document, known, found)))).OnMainThread;
    }

    internal static int Changed(Document document, SelectionMode mode, Seq<IDocumentObject> found) {
        LanguageExt.HashSet<Guid> reached = mode is SelectionMode.Promote ? toHashSet(found.Map(static member => member.InstanceId)) : [];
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
    public static readonly Relationship Inputs = new("Sources", static (document, wires, _, members) =>
        members.Bind(member => toSeq(wires.Value.FindImmediateInputs(member.InstanceId))).Map(static node => node.Id)
            + toSeq(members.OfType<Listen>().SelectMany(listen => Sources(document, listen))));

    public static readonly Relationship Outputs = new("Recipients", static (_, wires, listeners, members) =>
        members.Bind(member => toSeq(wires.Value.FindImmediateOutputs(member.InstanceId))).Map(static node => node.Id)
            + toSeq(members.OfType<Shout>().SelectMany(shout => listeners.Value[shout.InstanceId])));

    public static readonly Relationship Neighbours = new("Neighbours", static (document, wires, listeners, members) =>
        Inputs.Next(document, wires, listeners, members) + Outputs.Next(document, wires, listeners, members));

    public static readonly Relationship Content = new("Group Content", static (_, _, _, members) =>
        toSeq(members.OfType<GroupObject>().SelectMany(static group => group.ContentIds)));

    public static readonly Relationship Groups = new("Containing Groups", static (document, _, _, members) =>
        members.Bind(member => toSeq(document.Objects.ContainingGroups(member.InstanceId))).Map(static group => group.InstanceId));

    public static readonly Relationship Type = new("Objects Of Same Type", static (document, _, _, members) => Kin(document, members, static type => Some(type)));

    public static readonly Relationship Plugin = new("Objects Of Same Plug-in", static (document, _, _, members) => Kin(document, members, static type =>
        (Optional(ObjectProxies.FindByType(type)).Bind(static proxy => Optional(proxy.Plugin)) || Optional(PluginServer.FindPluginForObject(type))).Map(static owner => owner.Id)));

    public static readonly Relationship Pinning = new("Pins", static (document, _, _, members) => members.Bind(member => member switch {
        IPinCushion cushion => toSeq(cushion.Pins.AboveAndBelow).Map(static pin => pin.InstanceId),
        IPin pin => Optional(Pins.FindObject(pin, document)).Map(static cushion => cushion.InstanceId).ToSeq(),
        _ => [],
    }));

    public static readonly Relationship Jumps = new("Jump Partners", static (_, _, _, members) =>
        toSeq(members.OfType<JumpObject>().SelectMany(jump => jump.Loop().Where(partner => partner != jump))).Map(static partner => partner.InstanceId));

    public string Noun { get; }

    [UseDelegateFromConstructor]
    private partial Seq<Guid> Next(Document document, Lazy<Connectivity> wires, Lazy<ILookup<Guid, Guid>> listeners, Seq<IDocumentObject> members);

    internal Seq<IDocumentObject> Reach(Document document, Seq<Guid> roots, Option<int> depth, Func<IDocumentObject, bool> through) {
        Lazy<Connectivity> wires = new(() => document.Objects.Connectivity);
        Lazy<ILookup<Guid, Guid>> listeners = new(() => Listeners(document));
        return GraphSearch.Reach(Found(document, roots), members => Found(document, Next(document, wires, listeners, members)).Filter(through), depth);
    }

    internal static Seq<IDocumentObject> Found(Document document, Seq<Guid> ids) => Conversions.Rows(ids.Distinct().Map(document.Objects.Find));

    internal static ILookup<Guid, Guid> Listeners(Document document)
        => document.Objects.ForwardsOfT<Listen>().SelectMany(listen => Sources(document, listen), static (listen, source) => (Source: source, Target: listen.InstanceId))
            .ToLookup(static pair => pair.Source, static pair => pair.Target);

    private static Seq<Guid> Sources(Document document, Listen listen)
        => !Local(listen) ? [] : listen.ShoutId == Guid.Empty
            ? toSeq(document.Globals.FindShouts(listen.UserName)).Map(static shout => shout.InstanceId)
            : Conversions.Present(document.Objects.Find(listen.ShoutId) is Shout, listen.ShoutId).ToSeq();

    internal static bool Local(Listen listen)
        => listen is { ClusterInput: false, ClusterIndex: false, UserName.Length: > 0, CurrentDependencyPath: null };

    private static Seq<Guid> Kin<TKey>(Document document, Seq<IDocumentObject> members, Func<Type, Option<TKey>> key) {
        Func<Type, Option<TKey>> known = memoUnsafe(key);
        LanguageExt.HashSet<TKey> shared = toHashSet(members.Choose(member => known(member.GetType())));
        return toSeq(document.Objects.Forwards).Filter(member => known(member.GetType()).Exists(shared.Contains)).Map(static member => member.InstanceId).Strict();
    }
}
