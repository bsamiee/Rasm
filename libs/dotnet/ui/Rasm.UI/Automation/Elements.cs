using Rasm.UI.Input;
using Rasm.UI.Layout;
using Rasm.UI.Rendering;
using Rasm.UI.Styling;
using SkiaSharp;
using SuperLinq;
using Topten.RichTextKit.Utils;

namespace Rasm.UI.Automation;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record AutomationElement(Seq<Key> Id, AccessRole Role, Accessible Accessible, Seq<Act> Actions, HashSet<StyleState> States, SKRect Frame, Seq<AutomationElement> Children) {

    // --- [PROJECTION]

    internal static Seq<AutomationElement> Projected(Scene scene) => Projected(scene, scene.Layout.Cons(scene.Layers), None, Accessible.Empty, Trampoline.Pure).Run();

    internal static Seq<AutomationElement> Flattened(Seq<AutomationElement> tree) => tree.Bind(static root => toSeq(SuperEnumerable.TraverseDepthFirst(root, static element => element.Children)));

    internal static Option<string> Joined(Seq<string> parts) => parts.IsEmpty ? None : Some(string.Join(' ', parts));

    private static Trampoline<Seq<AutomationElement>> Projected(Scene scene, Seq<LayoutNode> layouts, Option<PartOwner> owner, Accessible inherited, Func<Seq<AutomationElement>, Trampoline<Seq<AutomationElement>>> next)
        => layouts.AsEnumerable().AggregateRight(next, (layout, remaining) => elements => scene.Inert.Contains(layout.Path)
            ? Trampoline.More(() => remaining(elements))
            : Trampoline.More(() => Described(scene, layout, scene.PartAt(layout.Path) || owner, inherited, described => remaining(elements + described))))([]);

    private static Trampoline<Seq<AutomationElement>> Described(Scene scene, LayoutNode layout, Option<PartOwner> owning, Accessible inherited, Func<Seq<AutomationElement>, Trampoline<Seq<AutomationElement>>> complete) {
        Seq<PlacedLayer> anchoring = scene.Anchoring(layout.Path);
        Accessible anchored = anchoring.Choose(held => held.Layer.Trigger.Bind(static trigger => trigger.AnchorRole).Map(role => new Accessible { Role = role, Expanded = scene.Open.Contains(held.Layout.Path) })).Fold(Accessible.Empty, static (held, next) => held.Combine(next));
        Accessible described = layout.View.Accessible.Combine(anchored).Combine(owning.IsSome ? Accessible.Empty : layout.View.Link.IsSome ? new Accessible { Role = AccessRole.Link } : layout.View.SwitchPartially(
            (Scene: scene, Layout: layout),
            @default: static (_, _) => Accessible.Empty,
            layer: static (_, layer) => new Accessible { Role = layer.Modal ? AccessRole.Dialog : layer.Trigger.Exists(static trigger => trigger.Acts.IsEmpty) ? AccessRole.Tooltip : AccessRole.Popover },
            scroll: static (held, _) => held.Scene.ScrollerAt(held.Layout.Path)
                .Map(static scroller => new Accessible {
                    Role = AccessRole.ScrollArea,
                    Value = Some(scroller.Overflow.Max).Filter(static extent => extent > 0f).Map<AccessValue>(extent => new AccessValue.Ranged(scroller.Value, 0f, extent)),
                    Orientation = scroller.Axis,
                })
                .IfNone(Accessible.Empty),
            text: static (_, text) => new Accessible { Role = AccessRole.Text, Label = text.Content },
            glyph: static (_, glyph) => Pictured(glyph),
            image: static (_, image) => Pictured(image)));
        Accessible accessible = (from chart in described.Chart
                                 from frame in layout.Plotted(SKPoint.Empty)
                                 let spacing = layout.Within(StyleRole.Tick).Metrics[Metric.Spacing]
                                 select described with {
                                     Chart = chart with {
                                         Axes = chart.Axes.Map(axis => frame.Plane.Dimensions.Find(held => held.Axis == axis.Axis)
                                             .Map(held => axis with { Gridlines = held.Axis.Ticks(spacing / frame.Pixels(held.Along)).Filter(static tick => tick.Major).Map(static tick => tick.Value) })
                                             .IfNone(axis)),
                                     },
                                 }).IfNone(described);
        Accessible passed = accessible.Role.IsSome ? Accessible.Empty : new Accessible { Label = accessible.Label, Help = accessible.Help, Shortcut = accessible.Shortcut }.Combine(inherited);
        return Projected(scene, layout.Children, owning, passed, nested => Trampoline.More(() => complete((nested + Spanned(scene, layout)) switch {
            var children => (from role in accessible.Role
                             from frame in scene.Frame(layout.Path)
                             select new AutomationElement(layout.Path, role, accessible.Combine(new Accessible { Label = role.NamedByContents ? Joined(Texts(layout)) : None }).Combine(inherited),
                                 toSeq((owning.Filter(held => held.Part.Offers(held.Layout, layout.Path)).Map(held => Offered(scene, held, layout.Path)).IfNone([]) + anchoring.Bind(static held => held.Acts)).Distinct()),
                                 layout.Style.States, frame, children))
                .Match(Some: static element => [element], None: () => children),
        })));
    }

    private static Seq<AutomationElement> Spanned(Scene scene, LayoutNode layout)
        => layout.TextNode.Map(text => toSeq(text.Typeset.Parts.AsIterable()).Choose(laid =>
            from owner in scene.PartAt(layout.Path.Add(new Key.Ordinal((uint)laid.Key)))
            let span = text.Typeset.Text.Spans[laid.Key]
            let role = span.Role.Exists(static held => held == StyleRole.Link) ? AccessRole.Link : AccessRole.Button
            select new AutomationElement(owner.Path, role, new Accessible { Role = role, Label = string.Concat(laid.Value.Map(static run => Utf32Utils.FromUtf32(run.Text))).Trim() },
                Offered(scene, owner, owner.Path), layout.Style.States.Union(span.States), owner.Bounds, []))).IfNone([]);

    private static Accessible Pictured(View node) => node.Accessible.Label.Map(static _ => new Accessible { Role = AccessRole.Image }).IfNone(Accessible.Empty);

    private static Seq<string> Texts(LayoutNode layout)
        => toSeq(SuperEnumerable.TraverseDepthFirst(layout, static node => node.Children)).Choose(static node => node.TextNode.Map(static text => text.Typeset.Text.Content));

    // --- [ACTIONS]

    private static Seq<Act> Offered(Scene scene, PartOwner owner, Seq<Key> path)
        => toSeq(Act.Items).Filter(act => act.Offered && owner.Part.Performed(new Gesture.Perform(act), new HitTarget(scene, owner, path)).IsSome);
}

[SmartEnum]
public sealed partial class ElementChange {
    public static readonly ElementChange Value = new(static (prior, next) =>
        prior.Accessible.Value != next.Accessible.Value || prior.Accessible.Expanded != next.Accessible.Expanded || prior.States != next.States);
    public static readonly ElementChange Selection = new(static (prior, next) => Selected(prior) != Selected(next));

    [UseDelegateFromConstructor]
    internal partial bool Differs(AutomationElement prior, AutomationElement next);

    private static HashSet<Seq<Key>> Selected(AutomationElement element)
        => toHashSet(element.Children.Filter(static child => child.States.Contains(StyleState.Selected)).Map(static child => child.Id));
}

[RegularUnion(ConversionFromValue = ConversionOperatorsGeneration.None)]
public abstract partial record AccessibilityNotice {
    public sealed record Announced(string Text, bool Interrupts) : AccessibilityNotice;

    public sealed record Changed(Seq<Key> Element, ElementChange Change) : AccessibilityNotice;

    public sealed record FocusChanged(Seq<Key> Element) : AccessibilityNotice;

    public sealed record LayoutChanged : AccessibilityNotice;

    public sealed record Detent : AccessibilityNotice;
}
