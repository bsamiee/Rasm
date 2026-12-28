using Grasshopper2.Doc;
using Grasshopper2.Components;
using Grasshopper2.Extensions;
using Grasshopper2.Parameters;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Flex;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;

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
