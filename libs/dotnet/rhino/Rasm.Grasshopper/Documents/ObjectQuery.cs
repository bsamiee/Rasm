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
using Rasm.Grasshopper.Canvases;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;

namespace Rasm.Grasshopper.Documents;

// --- [MODELS] --------------------------------------------------------------------------

public closed record ObjectQuery {
    public sealed record Everything : ObjectQuery;

    public sealed record Selected : ObjectQuery;

    public sealed record Ids(params Seq<Guid> Values) : ObjectQuery;

    public sealed record Matching(string Pattern) : ObjectQuery {
        internal string Wildcard => Pattern.AsSpan().ContainsAny('*', '?') ? Pattern : $"*{Pattern}*";
    }

    public sealed record Region(RectangleF Box, bool Crossing = true) : ObjectQuery;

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
            Ids { Values: var ids } => Conversions.Rows(ids.Map(document.Objects.Find)),
            Matching matching => toSeq(document.Objects.Forwards)
                .Filter(member => Seq(member.Nomen.Name, member.UserName, member.DisplayName, member.GetType().Name)
                    .Exists(name => !string.IsNullOrEmpty(name) && name.WildcardMatch(matching.Wildcard, StringComparison.OrdinalIgnoreCase)))
                .Strict(),
            Region { Box: var box, Crossing: var crossing } => toSeq(document.Objects.Forwards)
                .Filter(member => member.Attributes is { Bounds: var bounds } && (crossing ? box.Intersects(bounds) : box.Contains(bounds)))
                .Strict(),
            Reporting { Level: var level } => toSeq(document.Objects.Forwards).Filter(member => member.IterateOverAllMessages().Any(message => message.Level == level)).Strict(),
            Where { Holds: var holds } => toSeq(document.Objects.Forwards).Filter(holds).Strict(),
            Related related => related.By.Reach(
                document, related.From.Find(document).Map(static member => Connectivity.GetConnectiveId(member)).Distinct(), related.Depth, related.Through),
            Either { A: var a, B: var b } => toSeq(a.Find(document).UnionBy(b.Find(document), static member => member.InstanceId)).Strict(),
            Both { A: var a, B: var b } => toSeq(a.Find(document).IntersectBy(b.Find(document).Map(static member => member.InstanceId), static member => member.InstanceId)).Strict(),
            Except { A: var a, B: var b } => toSeq(a.Find(document).ExceptBy(b.Find(document).Map(static member => member.InstanceId), static member => member.InstanceId)).Strict(),
        };

    // --- [SELECTION]

    public IO<int> Select(Document document, SelectionMode mode)
        => from sets in IO.lift(() => (
               Prior: toHashSet(toSeq(document.Objects.PrimaryAndSecondary).Filter(static member => member.Selected).Map(static member => member.InstanceId)),
               Reached: toHashSet(Find(document).Map(static member => member.InstanceId))))
           let chosen = mode switch {
               SelectionMode.Promote => sets.Reached,
               SelectionMode.Include => sets.Prior.Union(sets.Reached),
               SelectionMode.Exclude => sets.Prior.Except(sets.Reached),
               SelectionMode.Inverse => sets.Prior.SymmetricExcept(sets.Reached),
           }
           from changed in IO.lift(() => toSeq(document.Objects.PrimaryAndSecondary).Filter(member => member.Selected != chosen.Contains(member.InstanceId)).Strict())
           from toggled in IO.lift(() => changed.Iter(static member => member.Selection = member.Selected ? ObjectSelection.Unselected : ObjectSelection.Selected))
           select changed.Count;

    // --- [COMMANDS]

    public static Seq<CanvasCommand> Commands
        => (from relation in toSeq(Relationship.Items)
            from mode in toSeq(Enum.GetValues<SelectionMode>())
            let phrase = mode switch {
                SelectionMode.Promote => (Verb: "Select", Info: "Replaces the selection with"),
                SelectionMode.Include => (Verb: "Add", Info: "Adds to the selection"),
                SelectionMode.Exclude => (Verb: "Remove", Info: "Removes from the selection"),
                SelectionMode.Inverse => (Verb: "Toggle", Info: "Toggles in the selection"),
            }
            select new CanvasCommand(
                new Nomen($"{phrase.Verb} {relation.Noun}", $"{phrase.Info} the {relation.Noun} of the selected objects"),
                new CanvasAction.Run(canvas => new Related(new Selected(), relation, 1).Select(canvas.Document, mode).Map(static _ => unit))) {
                Places = [new CommandPlace.Menu()],
            })
            .Add(new CanvasCommand(
                new Nomen("Find Objects", "Selects the objects whose name, nickname or type matches a wildcard pattern"),
                new CanvasAction.Run(static canvas =>
                    from document in IO.lift(() => canvas.Document)
                    from prior in IO.lift(() => toSeq(document.Objects.SelectedObjects).Map(static member => member.InstanceId).Strict())
                    from frame in IO.lift(() => canvas.VisibleFrame)
                    let size = new SizeF(StandardLayout.LargeObjectWidth, StandardLayout.ParameterMinHeight)
                    let anchor = new RectangleF(new PointF(frame.MiddleX - size.Width / 2f, frame.Top + size.Height), size)
                    from editing in IO.lift(() => canvas.ShowInlineEditor(
                        anchor,
                        "",
                        text => Session.Run(
                                (text.Length is 0
                                    ? IO.pure(prior)
                                    : IO.lift(() => new Matching(text).Find(document).Map(static member => member.InstanceId) switch {
                                        { IsEmpty: true } => Fin.Fail<Seq<Guid>>(Fault.Of(RhinoReason.Missing, text)),
                                        var found => found,
                                    }))
                                .Bind(ids => new Ids(ids).Select(document, SelectionMode.Promote))
                                .Map(count => (IResult)Result<int>.Succeed(count, text)))
                            .IfFail(error => Result<int>.Fail(error.Message, text)),
                        () => Session.Run(new Ids(prior).Select(document, SelectionMode.Promote)).IfFail(0)))
                    select unit)) {
                Shortcut = Application.Instance.CommonModifier | Keys.F,
                Places = [new CommandPlace.Menu()],
            });
}

[SmartEnum]
public sealed partial class Relationship {

    // --- [ITEMS]

    public static readonly Relationship Inputs = new("Sources", static (_, connectivity, ids) =>
        toSeq(connectivity.FindNodes(ids).SelectMany(connectivity.FindImmediateInputs).Select(static node => node.Id)));
    public static readonly Relationship Outputs = new("Recipients", static (_, connectivity, ids) =>
        toSeq(connectivity.FindNodes(ids).SelectMany(connectivity.FindImmediateOutputs).Select(static node => node.Id)));
    public static readonly Relationship Neighbours = new("Neighbours", static (document, connectivity, ids) => Inputs.Next(document, connectivity, ids) + Outputs.Next(document, connectivity, ids));
    public static readonly Relationship Content = new("Group Content", static (_, connectivity, ids) =>
        toSeq(connectivity.FindNodes(ids).OfType<ConnectiveGroup>().SelectMany(static group => group.Contents)));
    public static readonly Relationship Groups = new("Containing Groups", static (document, _, ids) =>
        ids.Bind(id => toSeq(document.Objects.ContainingGroups(id))).Map(static group => group.InstanceId));
    public static readonly Relationship Type = new("Objects Of Same Type", static (document, _, ids) => Kin(document, ids, static type => Some(type)));
    public static readonly Relationship Plugin = new("Objects Of Same Plug-in", static (document, _, ids) => Kin(document, ids, static type =>
        Optional(GrasshopperIO.IO.TryGetIoId(type, out Guid id) && ObjectProxies.FindById(id) is { Type: var registered } proxy && registered == type
            ? proxy.Plugin
            : PluginServer.FindPluginForObject(type)).Map(static owner => owner.Id)));
    public static readonly Relationship Pins = new("Pins", static (document, _, ids) => Found(document, ids).Bind(member => member switch {
        IPinCushion cushion => toSeq(cushion.Pins.AboveAndBelow).Map(static pin => pin.InstanceId),
        IPin pin => Optional(Grasshopper2.Parameters.Pins.FindObject(pin, document)).Map(static cushion => cushion.InstanceId).ToSeq(),
        _ => [],
    }));
    public static readonly Relationship Jumps = new("Jump Partners", static (document, _, ids) => Found(document, ids).Bind(member => member switch {
        JumpObject jump => toSeq(jump.Loop()).Filter(partner => partner != jump).Map(static partner => partner.InstanceId),
        _ => [],
    }));

    public string Noun { get; }

    [UseDelegateFromConstructor]
    public partial Seq<Guid> Next(Document document, Connectivity connectivity, Seq<Guid> ids);

    // --- [TRAVERSALS]

    public Seq<IDocumentObject> Reach(Document document, Seq<Guid> roots, int depth, Func<IDocumentObject, bool> through) {
        Connectivity connectivity = document.Objects.Connectivity;
        return Reachability.From(
            Found(document, roots),
            members => Found(document, Next(document, connectivity, members.Map(static member => member.InstanceId))).Filter(through),
            depth).Strict();
    }

    private static Seq<IDocumentObject> Found(Document document, Seq<Guid> ids) => Conversions.Rows(ids.Map(document.Objects.Find));

    private static Seq<Guid> Kin<TKey>(Document document, Seq<Guid> ids, Func<System.Type, Option<TKey>> key) {
        Func<System.Type, Option<TKey>> known = memoUnsafe(key);
        LanguageExt.HashSet<TKey> shared = toHashSet(Found(document, ids).Choose(member => known(member.GetType())));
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
