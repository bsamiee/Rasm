using Eto.Drawing;
using Eto.Forms;
using Grasshopper2.Doc;
using Grasshopper2.Doc.Attributes;
using Grasshopper2.Extensions;
using Grasshopper2.Framework;
using Grasshopper2.Parameters;
using Grasshopper2.Parsing;
using Grasshopper2.SpecialObjects;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using Grasshopper2.UI.Flex;
using Rasm.Grasshopper.Canvases;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.Grasshopper.Documents;

// --- [MODELS] --------------------------------------------------------------------------

public closed record ObjectQuery {
    public sealed record Everything : ObjectQuery;

    public sealed record Selected : ObjectQuery;

    public sealed record Ids(params Seq<Guid> Values) : ObjectQuery;

    public sealed record Matching(string Pattern) : ObjectQuery;

    public sealed record Region(WindowSelection Window, float Fuzz = 0f) : ObjectQuery;

    public sealed record Reporting(MessageLevel Level) : ObjectQuery;

    public sealed record Where(Func<IDocumentObject, bool> Holds) : ObjectQuery;

    public sealed record Related(ObjectQuery From, Relationship By, int Depth = int.MaxValue) : ObjectQuery {
        public Func<IDocumentObject, bool> Through { get; init; } = static _ => true;
    }

    public sealed record Either(ObjectQuery A, ObjectQuery B) : ObjectQuery;

    public sealed record Both(ObjectQuery A, ObjectQuery B) : ObjectQuery;

    public sealed record Except(ObjectQuery A, ObjectQuery B) : ObjectQuery;

    // --- [READS]

    public Seq<IDocumentObject> Find(Document document)
        => this switch {
            Everything => toSeq(document.Objects.Forwards).Strict(),
            Selected => toSeq(document.Objects.SelectedObjects).Strict(),
            Ids { Values: var ids } => Conversions.Rows(ids.Distinct().Map(document.Objects.Find)),
            Matching { Pattern: var pattern } => toSeq(document.Objects.Forwards)
                .Filter(Matches(pattern.AsSpan().ContainsAny('*', '?') ? pattern : $"*{pattern}*")).Strict(),
            Region { Window: var window, Fuzz: var fuzz } => toSeq(document.Objects.Forwards)
                .Filter(member => member.Attributes is { } attributes && window.Selects(attributes.Bounds, fuzz)).Strict(),
            Reporting { Level: var level } => toSeq(document.Objects.Forwards).Filter(member => member.IterateOverAllMessages().Any(message => message.Level == level)).Strict(),
            Where { Holds: var holds } => toSeq(document.Objects.Forwards).Filter(holds).Strict(),
            Related related => related.By.Reach(document, related.From.Find(document).Map(member => related.By == Relationship.Pinning
                ? member.InstanceId
                : Connectivity.GetConnectiveId(member)), related.Depth, related.Through),
            Either { A: var a, B: var b } => toSeq(a.Find(document).UnionBy(b.Find(document), static member => member.InstanceId)).Strict(),
            Both { A: var a, B: var b } => toSeq(a.Find(document).IntersectBy(b.Find(document).Map(static member => member.InstanceId), static member => member.InstanceId)).Strict(),
            Except { A: var a, B: var b } => toSeq(a.Find(document).ExceptBy(b.Find(document).Map(static member => member.InstanceId), static member => member.InstanceId)).Strict(),
        };

    private static Func<IDocumentObject, bool> Matches(string wildcard)
        => member => Seq(member.Nomen.Name, member.UserName, member.DisplayName, member.GetType().Name)
            .Exists(name => !string.IsNullOrEmpty(name) && name.WildcardMatch(wildcard, StringComparison.OrdinalIgnoreCase));

    // --- [SELECTION]

    public IO<int> Select(Document document, SelectionMode mode) => IO.lift(() => Select(document, mode, Find(document)));

    private static int Select(Document document, SelectionMode mode, Seq<IDocumentObject> found) {
        HashSet<Guid> reached = toHashSet(found.Map(static member => member.InstanceId));
        Seq<(IDocumentObject Object, ObjectSelection Selection)> changes = toSeq(
            from member in document.Objects.PrimaryAndSecondary
            let selected = member.Selected
            let hit = reached.Contains(member.InstanceId)
            let wanted = mode switch {
                SelectionMode.Promote => hit,
                SelectionMode.Include => selected || hit,
                SelectionMode.Exclude => selected && !hit,
                SelectionMode.Inverse => selected != hit,
            }
            where selected != wanted
            select (member, wanted ? ObjectSelection.Selected : ObjectSelection.Unselected)).Strict();
        changes.Iter(static change => change.Object.Selection = change.Selection);
        return changes.Count;
    }

    // --- [COMMANDS]

    public static Seq<CanvasCommand> Commands {
        get {
            static IO<Unit> Search(Canvas canvas)
                => IO.lift(() => {
                    Document document = canvas.Document;
                    Seq<IDocumentObject> prior = toSeq(document.Objects.PrimaryAndSecondary.Where(static member => member.Selected)).Strict();
                    RectangleF frame = canvas.VisibleFrame;
                    SizeF size = new(StandardLayout.LargeObjectWidth, StandardLayout.ParameterMinHeight);
                    canvas.ShowInlineEditor(
                        new RectangleF(new PointF(frame.MiddleX - size.Width / 2f, frame.Top + size.Height), size),
                        "",
                        text => Session.Run(IO.lift(Fin<int> () => (text.Length is 0 ? prior : new Matching(text).Find(document)) switch {
                            { IsEmpty: true } when text.Length > 0 => Fault.Of(RhinoReason.Missing, text),
                            var found => Select(document, SelectionMode.Promote, found),
                        })).Match(count => (IResult)Result<int>.Succeed(count, text), error => Result<int>.Fail(error.Message, text)),
                        () => ignore(Session.Run(IO.lift(() => Select(document, SelectionMode.Promote, prior)))));
                });

            return (from mode in toSeq(Enum.GetValues<SelectionMode>())
                    let phrase = mode switch {
                        SelectionMode.Promote => (Verb: "Select", Info: "Replaces the selection with"),
                        SelectionMode.Include => (Verb: "Add", Info: "Adds to the selection"),
                        SelectionMode.Exclude => (Verb: "Remove", Info: "Removes from the selection"),
                        SelectionMode.Inverse => (Verb: "Toggle", Info: "Toggles in the selection"),
                    }
                    from relation in toSeq(Relationship.Items)
                    select new CanvasCommand(
                        new Nomen($"{phrase.Verb} {relation.Noun}", $"{phrase.Info} the {relation.Noun} of the selected objects"),
                        new CanvasAction.Run(canvas => new Related(new Selected(), relation, 1).Select(canvas.Document, mode).Map(unit))) {
                        Places = [new CommandPlace.Menu()],
                    })
                .Add(new CanvasCommand(
                    new Nomen("Find Objects", "Selects the objects whose name, nickname or type matches a wildcard pattern"),
                    new CanvasAction.Run(Search)) {
                    Shortcut = Application.Instance.CommonModifier | Keys.F,
                    Places = [new CommandPlace.Menu()],
                });
        }
    }
}

[SmartEnum]
public sealed partial class Relationship {

    // --- [ITEMS]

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
    public partial Seq<Guid> Next(Document document, Lazy<Connectivity> graph, Seq<Guid> ids);

    // --- [TRAVERSALS]

    public Seq<IDocumentObject> Reach(Document document, Seq<Guid> roots, int depth, Func<IDocumentObject, bool> through) {
        Lazy<Connectivity> graph = new(() => document.Objects.Connectivity);
        return Reachability.From(
            Found(document, roots),
            members => Found(document, Next(document, graph, members.Map(static member => member.InstanceId))).Filter(through),
            depth).Strict();
    }

    private static Seq<IDocumentObject> Found(Document document, Seq<Guid> ids) => Conversions.Rows(ids.Distinct().Map(document.Objects.Find));

    private static Seq<Guid> Kin<TKey>(Document document, Seq<Guid> ids, Func<Type, Option<TKey>> key) {
        Func<Type, Option<TKey>> known = memoUnsafe(key);
        HashSet<TKey> shared = toHashSet(Found(document, ids).Choose(member => known(member.GetType())));
        return toSeq(document.Objects.Forwards).Filter(member => known(member.GetType()).Exists(shared.Contains)).Map(static member => member.InstanceId).Strict();
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Reachability {
    public static Seq<T> From<T>(Seq<T> roots, Func<Seq<T>, Seq<T>> next, int depth = int.MaxValue) where T : notnull
        => toSeq(LanguageExt.List.unfold((roots, toHashSet(roots)), (frontier, seen) => {
            Seq<T> found = next(frontier).Filter(node => !seen.Contains(node)).Distinct().Strict();
            return Conversions.Present(!found.IsEmpty, (found, found, seen.AddRange(found)));
        }).Take(depth)).Flatten();
}
