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
using SuperLinq;

namespace Rasm.Grasshopper.Documents;

// --- [MODELS] --------------------------------------------------------------------------

public closed record ObjectQuery {
    public sealed record Everything : ObjectQuery;

    public sealed record Selected(bool IncludeSecondary = false) : ObjectQuery;

    public sealed record Picked(SelectionResult Hit) : ObjectQuery;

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
            Selected { IncludeSecondary: true } => toSeq(document.Objects.PrimaryAndSecondary.Where(static member => member.Selected)).Strict(),
            Selected => toSeq(document.Objects.SelectedObjects).Strict(),
            Picked { Hit: var hit } when ReferenceEquals(hit.Document, document) => new Ids(hit.Kind switch {
                Pick.ForegroundObject or Pick.BackgroundObject => [hit.ObjectUnderPick],
                Pick.Inlet => [hit.InletUnderPick],
                Pick.Outlet => [hit.OutletUnderPick],
                Pick.Wire => [hit.WireUnderPick.Source, hit.WireUnderPick.Target],
                _ => [],
            }).Find(document),
            Picked => [],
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

    private static Func<IDocumentObject, bool> Matches(string wildcard) {
        bool MatchesName(string? name) => !string.IsNullOrEmpty(name) && name.WildcardMatch(wildcard, StringComparison.OrdinalIgnoreCase);
        return member => MatchesName(member.Nomen.Name) || MatchesName(member.UserName) || MatchesName(member.DisplayName) || MatchesName(member.GetType().Name);
    }

    // --- [SELECTION]

    public IO<int> Select(Document document, SelectionMode mode) => IO.lift(() => Select(document, mode, Find(document))).OnMainThread;

    private static int Select(Document document, SelectionMode mode, Seq<IDocumentObject> found) {
        HashSet<Guid> reached = mode is SelectionMode.Promote ? toHashSet(found.Map(static member => member.InstanceId)) : [];
        (IDocumentObject Object, ObjectSelection Selection)[] changes = [..
            from member in mode is SelectionMode.Promote ? document.Objects.PrimaryAndSecondary : found.AsEnumerable()
            let selected = member.Selected
            let wanted = mode switch {
                SelectionMode.Promote => reached.Contains(member.InstanceId),
                SelectionMode.Include => true,
                SelectionMode.Exclude => false,
                SelectionMode.Inverse => !selected,
            }
            where selected != wanted
            select (member, wanted ? ObjectSelection.Selected : ObjectSelection.Unselected)];
        Array.ForEach(changes, static change => change.Object.Selection = change.Selection);
        return changes.Length;
    }

    // --- [COMMANDS]

    public static Seq<CanvasCommand> Commands {
        get {
            static IO<Unit> Search(Canvas canvas)
                => IO.lift(() => {
                    Document document = canvas.Document;
                    Ids prior = new(new Selected(IncludeSecondary: true).Find(document).Map(static member => member.InstanceId));
                    RectangleF frame = canvas.VisibleFrame;
                    float screenScale = 1f / canvas.Projection.Zoom;
                    SizeF size = new(StandardLayout.LargeObjectWidth * screenScale, StandardLayout.ParameterMinHeight * screenScale);
                    canvas.ShowInlineEditor(
                        new RectangleF(new PointF(frame.MiddleX - size.Width / 2f, frame.Top + size.Height), size),
                        "",
                        text => Session.Run(IO.lift(Fin<int> () =>
                            from active in Fault.Unless(ReferenceEquals(document, canvas.Document), RhinoReason.Mismatched, document.Identity)
                            let pattern = text.Trim()
                            let found = pattern.Length is 0 ? prior.Find(document) : new Matching(pattern).Find(document)
                            from any in Fault.Unless(pattern.Length is 0 || !found.IsEmpty, RhinoReason.Missing, pattern)
                            select Select(document, SelectionMode.Promote, found)))
                            .Match(count => (IResult)Result<int>.Succeed(count, text), error => Result<int>.Fail(error.Message, text)),
                        () => ignore(Session.Run(when(ReferenceEquals(document, canvas.Document), prior.Select(document, SelectionMode.Promote).Map(unit)).As())));
                });

            return (from mode in toSeq(Enum.GetValues<SelectionMode>())
                    let phrase = mode switch {
                        SelectionMode.Promote => (Verb: "Select", Info: "Replaces the selection with"),
                        SelectionMode.Include => (Verb: "Add", Info: "Adds to the selection"),
                        SelectionMode.Exclude => (Verb: "Remove", Info: "Removes from the selection"),
                        SelectionMode.Inverse => (Verb: "Toggle", Info: "Toggles in the selection"),
                    }
                    let direct = toSeq(Relationship.Items).Map(relation => (Name: relation.Noun, Relation: relation, Depth: 1))
                    let connected = Seq(("All Upstream Objects", Relationship.Inputs, int.MaxValue), ("All Downstream Objects", Relationship.Outputs, int.MaxValue))
                    let commands = (direct + connected).Map(item => new CanvasCommand(
                        new Nomen($"{phrase.Verb} {item.Name}", $"{phrase.Info} the {item.Name} of the selected objects"),
                        new CanvasAction.Run(canvas => new Related(new Selected(), item.Relation, item.Depth).Select(canvas.Document, mode).Map(unit))))
                    select new CanvasCommand(new Nomen($"{phrase.Verb} Related Objects", $"{phrase.Info} objects related to the selection"), new CanvasAction.Group(commands)) {
                        Places = [new CommandPlace.Menu()],
                        Enabled = static canvas => canvas.AllowedActions.AllowObjectSelect && canvas.Document is { Objects.SelectedCount: > 0 },
                    })
                .Add(new CanvasCommand(new Nomen("Select Connected Objects", "Selects both objects connected by this wire"), new CanvasAction.Picked(static (canvas, hit) =>
                    new Ids(new Picked(hit).Find(canvas.Document).Map(Connectivity.GetConnectiveId)).Select(canvas.Document, SelectionMode.Include).Map(unit))) {
                    Places = [new CommandPlace.Context(Pick.Wire)],
                    Enabled = static canvas => canvas.AllowedActions.AllowObjectSelect,
                })
                .Add(new CanvasCommand(
                    new Nomen("Find Objects", "Selects the objects whose name, nickname or type matches a wildcard pattern"),
                    new CanvasAction.Run(Search)) {
                    Shortcut = Application.Instance.CommonModifier | Keys.F,
                    Places = [new CommandPlace.Menu()],
                    Enabled = static canvas => canvas.AllowedActions.AllowObjectSelect && canvas.Document is not null,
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
        => depth <= 0 || roots.IsEmpty ? [] : toSeq(SuperEnumerable.Generate((Frontier: roots, Seen: toHashSet(roots)), stage => {
            Seq<T> found = next(stage.Frontier).Filter(node => !stage.Seen.Contains(node)).Distinct().Strict();
            return (found, stage.Seen.AddRange(found));
        }).Skip(1).Take(depth).TakeWhile(static stage => !stage.Frontier.IsEmpty).SelectMany(static stage => stage.Frontier));
}
