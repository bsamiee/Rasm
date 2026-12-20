using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Parts;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;
using Rasm.Skia.Typography;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Layout;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static partial class Layouts {

    // --- [ARRANGEMENT]

    internal static LayoutNode Arrange(LayoutPass pass, Cascade root, Key pane, View node, SKSize size) {
        LayoutNode built = Built(pass, root, [pane], node, pass.Prior.Find([pane]));
        return Reused(built, pass.Prior).Exists(prior => prior.Frame == SKRect.Create(size))
            ? built : Framed(pass, Shared(built), SKRect.Create(size)).Cornered();
    }

    internal static LayoutNode Framed(LayoutPass pass, LayoutNode layout, SKRect frame)
        => Placed(pass, Placed(pass, layout, PhysicalAxis.Horizontal, frame.Left, frame.Width), PhysicalAxis.Vertical, frame.Top, frame.Height);

    internal static Fin<LayoutNode> Unique(LayoutNode layout, HashMap<Seq<Key>, LayoutNode> prior)
        => Reused(layout, prior).IsSome ? layout : toSeq(SuperEnumerable.TraverseDepthFirst(layout, held => held.Members.Filter(member => Reused(member, prior).IsNone)))
            .Bind(static held => toSeq(held.Children.IndexBy(static member => member.Path)).Filter(static entry => entry.index > 0).Map(static entry => entry.item.Path))
            .Strict() switch {
                { IsEmpty: true } => layout,
                var repeated => Error.Many(repeated.Map(static path => (Error)Fault.Of(SkiaReason.Repeated, path))),
            };

    internal static SKSize Preferred(LayoutPass pass, LayoutNode layout, SKSize offered) {
        LayoutNode shared = Shared(layout);
        LayoutNode wide = Placed(pass, shared, PhysicalAxis.Horizontal,
            0f, float.Min(Basis(shared, PhysicalAxis.Horizontal, offered.Width), offered.Width));
        return new SKSize(wide.Frame.Width, float.Min(Basis(wide, PhysicalAxis.Vertical, offered.Height), offered.Height));
    }

    private static Option<LayoutNode> Reused(LayoutNode layout, HashMap<Seq<Key>, LayoutNode> prior)
        => prior.Find(layout.Path).Filter(layout.SameStructure);

    internal static bool ActionallySame(View prior, View next)
        => ReferenceEquals(prior, next) || (ReferenceEquals(prior.Behavior, next.Behavior) && prior.Spoken == next.Spoken
            && (prior, next) switch {
                (View.Component, View.Component) => false,
                (View.Text a, View.Text b) => a.Spans.Count == b.Spans.Count && a.Spans.Zip(b.Spans).ForAll(static pair => OptionRefEqual(pair.First.Part, pair.Second.Part)),
                (View.List a, View.List b) => ReferenceEquals(a.Element, b.Element) && OptionRefEqual(a.Estimate, b.Estimate),
                (View.Overflowing a, View.Overflowing b) => ReferenceEquals(a.Rest, b.Rest),
                (View.Opening a, View.Opening b) => ReferenceEquals(a.Opened, b.Opened) && OptionRefEqual(a.Dismissed, b.Dismissed),
                (View.Plotted a, View.Plotted b) => OptionRefEqual(a.Hovered, b.Hovered) && OptionRefEqual(a.Pointed, b.Pointed) && OptionRefEqual(a.Crosshair, b.Crosshair),
                _ => true,
            });

    internal static bool VisuallySame(View prior, View next)
        => ReferenceEquals(prior, next) || (prior.BoxSizing == next.BoxSizing && prior.Style == next.Style && prior.Entrance == next.Entrance
            && (prior, next) switch {
                (View.Text a, View.Text b) => a.Spans == b.Spans && a.Role == b.Role && a.MaxLines == b.MaxLines && a.MaxHeight == b.MaxHeight
                    && a.Truncation == b.Truncation && a.Alignment == b.Alignment && a.VerticalAlignment == b.VerticalAlignment && a.Placeholder == b.Placeholder,
                (View.Glyph a, View.Glyph b) => a.Icon == b.Icon,
                (View.Image a, View.Image b) => a.Source == b.Source && a.Rules == b.Rules,
                (View.Mark a, View.Mark b) => a.Figure == b.Figure && a.Inspect == b.Inspect,
                (View.Native a, View.Native b) => a.Control == b.Control,
                (View.Flex a, View.Flex b) => a.Axis == b.Axis && a.Gap == b.Gap && a.Align == b.Align && a.Wraps == b.Wraps && a.Baseline == b.Baseline && a.Views.Count == b.Views.Count,
                (View.Grid a, View.Grid b) => a.Columns == b.Columns && a.Align == b.Align && a.Rows.Count == b.Rows.Count
                    && a.Rows.Zip(b.Rows).ForAll(static pair => pair.First.Count == pair.Second.Count),
                (View.List a, View.List b) => a.Axis == b.Axis && a.Keys == b.Keys && a.Extent == b.Extent && a.Across == b.Across
                    && a.Align == b.Align && ReferenceEquals(a.Rows, b.Rows) && a.VariableExtent == b.VariableExtent && a.Anchor == b.Anchor
                    && ReferenceEquals(a.Element, b.Element) && OptionRefEqual(a.Estimate, b.Estimate),
                (View.Scroll a, View.Scroll b) => a.Axis == b.Axis && a.Snap == b.Snap && a.Follows == b.Follows && a.KeepsEnd == b.KeepsEnd,
                (View.Layers a, View.Layers b) => a.Align == b.Align && a.Views.Count == b.Views.Count,
                (View.Fitted a, View.Fitted b) => a.Along == b.Along && a.Others.Count == b.Others.Count,
                (View.Overflowing a, View.Overflowing b) => a.Axis == b.Axis && a.From == b.From && a.Align == b.Align && a.Kept == b.Kept
                    && a.Views.Count == b.Views.Count && ReferenceEquals(a.Rest, b.Rest),
                (View.Opening a, View.Opening b) => a.Trigger == b.Trigger && a.Tier == b.Tier && a.Side == b.Side && a.Gap == b.Gap && a.Flips == b.Flips,
                (View.Plotted a, View.Plotted b) => a.Plane == b.Plane && a.Guides == b.Guides && a.Views.Count == b.Views.Count
                    && a.Views.Zip(b.Views).ForAll(static pair => pair.First.At == pair.Second.At && pair.First.Span == pair.Second.Span && pair.First.Align == pair.Second.Align),
                _ => false,
            });

    private static bool OptionRefEqual<T>(Option<T> left, Option<T> right) where T : class
        => (left.Case, right.Case) switch {
            (null, null) => true,
            (T first, T second) => ReferenceEquals(first, second),
            _ => false,
        };

    private static Option<Factor> Aspect(LayoutNode layout)
        => layout.View.BoxSizing.Aspect
            | layout.View.Style.Role.Bind(_ => layout.Style.Cascaded.Aspect)
            | layout.View.Case<View.Plotted>().Bind(static plotted => plotted.Plane.Aspect)
            | layout.View.Case<View.Image>().Bind(static image => Factor.Validated(image.Source.Info.Width / (float)image.Source.Info.Height).ToOption());

    // --- [BUILD]

    internal static LayoutNode Built(LayoutPass pass, Cascade cascade, Seq<Key> path, View node, Option<LayoutNode> prior) {
        HashSet<StyleState> live = pass.Live.Find(path).IfNone(HashSet<StyleState>());
        Option<LayoutNode> reusable = prior.Filter(kept => kept.Path == path && !pass.Changed.Contains(path) && kept.Mirrors == pass.Mirrors
            && kept.Cascade.Equals(cascade) && Listed(pass, kept));

        LayoutPass descendants = node is View.Plotted && pass.Mirrors ? pass with { Mirrors = false } : pass;
        return (reusable.Filter(kept => ActionallySame(kept.View, node) && kept.View.Equals(node))
            || reusable.Filter(kept => VisuallySame(kept.View, node)).Bind(Rebind)).IfNone(Build);

        Option<LayoutNode> Rebind(LayoutNode kept)
            => node switch {
                View.Mark or View.Text or View.Glyph or View.Image or View.Native => Some(
                    ((kept, node) switch {
                        (LayoutNode.Text textNode, View.Text textView) => textNode with { View = node, Written = textView },
                        _ => kept with { View = node },
                    }).Cornered()),
                View.List or View.Overflowing or View.Component => None,
                View.Flex or View.Grid or View.Scroll or View.Layers or View.Fitted or View.Opening or View.Plotted =>
                    RebindChildren(kept, FixedMembers(node).Strict()),
            };

        Option<LayoutNode> RebindChildren(LayoutNode kept, Seq<(Key Segment, View View, int Ordinal)> segments)
            => segments.Count != kept.Members.Count ? None
                : Some(segments.Zip(kept.Members)
                    .Map(pair => Built(descendants, kept.Inner, path.Add(pair.First.Segment), pair.First.View, Some(pair.Second)))
                    .Strict()).Filter(members => members.Zip(kept.Members).ForAll(static pair => pair.First.SameStructure(pair.Second)))
                    .Map(members => (kept.WithMembers(members) with { View = node }).Cornered());

        LayoutNode Build() {
            Cascade inner = cascade.Entered(node with { Style = node.Style with { States = node.Style.States.Union(live) } });
            LayoutNode shell = node.Written.Match(
                Some: text => {
                    (Passage passage, Inking inking) = Typesetting.Composed(pass.Shaping, inner, text,
                        node.Behavior.Part.Bind(static Option<TextSelection> (part) => part switch {
                            Part.Select { Selection.Value: var selection } => selection,
                            Part.Enter { Selection: var selection } => selection.Bind(static bound => bound.Value),
                            Part.Press or Part.Choose or Part.Drag or Part.Navigate or Part.Trace or Part.Chord or Part.Browse => None,
                        }), pass.Format.Culture);
                    Paragraph paragraph = prior.Bind(static held => held.TextNode).Map(static held => held.Typeset.Paragraph)
                        .Filter(held => held.Passage == passage).IfNone(() => new Paragraph(passage));
                    return (LayoutNode)new LayoutNode.Text(text, paragraph.Natural, inking) {
                        Path = path,
                        View = node, Cascade = cascade, Inner = inner, Style = inner.Enclosing, Live = live,
                    };
                },
                None: () => new LayoutNode.Box { Path = path, View = node, Cascade = cascade, Inner = inner, Style = inner.Enclosing, Live = live });
            LayoutNode carrying = node.Case<View.List>().Filter(static list => list.UsesVariableExtent).Map(list => {
                HashSet<Key> active = toHashSet(list.Keys);
                return shell with {
                    MeasuredExtents = prior.Map(held => held.MeasuredExtents.Filter((key, _) => active.Contains(key))).IfNone([]),
                };
            }).IfNone(shell);
            HashMap<Seq<Key>, LayoutNode> earlier = prior.Map(static held => HashMap<Seq<Key>, LayoutNode>()
                .AddOrUpdateRange(held.Members.Map(static child => (child.Path, child)))).IfNone([]);
            Seq<(LayoutNode Layout, int Ordinal)> built = (node switch {
                View.List list => Visible(pass, prior.IfNone(carrying), list)
                    .Map(held => (held.Key, Element: list.Element(held.Key), held.Index))
                    .Map(held => (Segment: held.Key, View: held.Element with {
                        Style = held.Element.Style
                        with { Role = held.Element.Style.Role | Some(list.Rows) },
                    }, Ordinal: held.Index)),
                View.Overflowing overflowing => Collapsible(overflowing),
                View.Component component => Segments([component.Drawn(new Context(cascade.Theme, inner.Enclosing.Phase, pass.Tier, pass.Format, pass.Width) {
                    Enclosing = inner,
                    Hovered = pass.Hovered.Filter(hover => hover.StartsWith(path)).Map(hover => hover.Skip(path.Count).Strict()),
                })]),
                View.Flex or View.Grid or View.Scroll or View.Layers or View.Fitted or View.Opening or View.Plotted
                    or View.Mark or View.Text or View.Glyph or View.Image or View.Native => FixedMembers(node),
            }).Map(member => (Member: member, At: path.Add(member.Segment)))
                .Map(held => (Layout: Built(descendants, inner, held.At, held.Member.View, pass.Prior.Find(held.At) || earlier.Find(held.At)), held.Member.Ordinal))
                .Strict();
            Seq<LayoutNode> members = built.Map(static member => member.Layout).Strict();
            LayoutNode layout = carrying with {
                Mirrors = pass.Mirrors,
                Members = members,
                Children = members.Take((node.Case<View.Overflowing>().Map(static overflowing => overflowing.Views.Count)
                    | node.Case<View.Fitted>().Map(static _ => 1)).IfNone(members.Count)).Strict(),
                Ordinals = built.Map(static member => member.Ordinal).Strict(),
            };
            return Measured(layout);
        }
    }

    private static Seq<(Key Segment, View View, int Ordinal)> FixedMembers(View node)
        => node switch {
            View.Flex { Views: var views } => Segments(views),
            View.Grid { Rows: var rows } => Segments(rows.Flatten()),
            View.Scroll { Content: var content } => Segments([content])
                .Add((Key.Slot.Handle, new View.Layers { Key = Key.Slot.Handle, Style = new(StyleRole.Scrollbar) }, 1)),
            View.Layers { Views: var views } => Segments(views),
            View.Fitted { First: var first, Others: var others } => Segments(first.Cons(others)),
            View.Opening { Owner: var owner } => Segments([owner]),
            View.Plotted { Views: var views } => Segments(views.Map(static pinned => pinned.View)),
            View.List or View.Overflowing or View.Mark or View.Text or View.Glyph or View.Image or View.Native or View.Component => [],
        };

    private static LayoutNode Measured(LayoutNode layout) {
        float width = (from aspect in Aspect(layout)
                       from height in layout.Sized(PhysicalAxis.Vertical).Definite(layout.Cascade.Theme)
                       select height * (float)aspect).IfNone(() => IntrinsicSize.MaxContent.Boxed(layout, PhysicalAxis.Horizontal, float.PositiveInfinity));
        return layout with {
            Intrinsic = new SKSize(width, IntrinsicHeight(layout, width)),
            Least = new Lazy<float>(() => IntrinsicSize.MinContent.Boxed(layout, PhysicalAxis.Horizontal, float.PositiveInfinity)),
        };
    }

    private static LayoutNode Shared(LayoutNode root) {
        HashMap<Key, HashMap<int, float>> groups = Lattice.Columns(root);
        return groups.IsEmpty ? root : Resized(root);

        LayoutNode Resized(LayoutNode node) {
            HashMap<int, float> widths = node.View.Case<View.Grid>().Bind(static grid => grid.Columns.Shared).Bind(groups.Find).IfNone([]);
            Seq<LayoutNode> members = node.Members.Map(Resized).Strict();
            return members == node.Members && widths == node.Columns ? node : Measured(node.WithMembers(members) with { Columns = widths });
        }
    }

    private static Seq<(Key Segment, View View, int Ordinal)> Segments(Seq<View> nodes)
        => nodes.Map(static (node, index) => (Segment: node.Key.IfNone(() => new Key.Position((uint)index)), View: node, Ordinal: index));

    // --- [FITS]

    [SmartEnum]
    internal sealed partial class IntrinsicSize {
        public static readonly IntrinsicSize MinContent = new(Tight);
        public static readonly IntrinsicSize MaxContent = new(static (child, along) => Basis(child, along, float.PositiveInfinity));

        private static float Tight(LayoutNode child, PhysicalAxis along) {
            Sizing sizing = child.Sized(along);
            return sizing.Limits.Clamped(sizing.Definite(child.Cascade.Theme).IfNone(() => along == PhysicalAxis.Horizontal
                ? child.Least.Value : MinContent.Boxed(child, along, child.Frame.Width)), child.Cascade.Theme);
        }

        [UseDelegateFromConstructor]
        public partial float Reach(LayoutNode child, PhysicalAxis along);

        public float Widest(Seq<LayoutNode> children, PhysicalAxis along) => children.Map(child => Reach(child, along)).Max(0f);

        public float Boxed(LayoutNode layout, PhysicalAxis along, float measure)
            => layout.CachedMeasurement(this == MinContent, along, measure, held => ComputeBoxed(held, along, measure));

        private float ComputeBoxed(LayoutNode layout, PhysicalAxis along, float measure) {
            float boxed = 2f * layout.Inset + (this == MinContent && layout.View.Shrinks, layout) switch {
                (true, _) => 0f,
                (false, LayoutNode.Text text) when this == MinContent && along == PhysicalAxis.Horizontal => text.Typeset.Paragraph.MinContent,
                (false, LayoutNode.Text text) => along.Of(text.Typeset.Size),
                (false, LayoutNode.Box { View: View.Flex stack } box) when stack.Axis == along && (!stack.Wraps || this == MaxContent)
                    => Summed(box.Children.Map(child => Reach(child, along)), Gap(box)),
                (false, LayoutNode.Box { View: View.Flex { Wraps: true } stack } box)
                    => Summed(Broken(box.Children, stack.Axis, measure, 2f * box.Inset, Gap(box)).Map(line => Widest(line, along)), Gap(box)),
                (false, LayoutNode.Box { View: View.Flex } box) => Summed([Widest(box.Children, along)], Gap(box)),
                (false, LayoutNode.Box { View: View.Overflowing overflowing } box) => Extent(this, box, overflowing, along),
                (false, LayoutNode.Box { View: View.Grid grid } box) => Lattice.Of(box, grid).Extent(along),
                (false, LayoutNode.Box { View: View.List list } box) => Listed(box, list).Extent(along),
                (false, LayoutNode.Box { View: View.Layers or View.Component } box) => Widest(box.Children, along),
                (false, LayoutNode.Box { View: View.Fitted fitted } box) => Widest((box.Members.Last.Filter(_ => this == MinContent)
                    | box.Members.Head.Filter(_ => along == fitted.Along.IfNone(PhysicalAxis.Horizontal) || along == PhysicalAxis.Horizontal) | box.Children.Head).ToSeq(), along),
                (false, LayoutNode.Box { View: View.Scroll } box) => Widest(Scroller.Panes(box), along),
                (false, LayoutNode.Box { View: View.Opening } box) => Widest(box.Children, along),
                (false, LayoutNode.Box { View: View.Glyph } box) => box.Style[StyleLength.Icon],
                (false, LayoutNode.Box { View: View.Image image }) => along.Of(Points(image)),
                (false, LayoutNode.Box { View: View.Plotted or View.Mark or View.Text or View.Native }) => 0f,
            };
            return layout.View.Style.Role.IsNone ? boxed
                : float.Max(layout.Style[StyleLength.Extent],
                    along == PhysicalAxis.Horizontal ? layout.Style.Resolved(StyleLength.Measure).Fold(boxed, float.Min) : boxed);
        }
    }

    internal static SKSize Points(View.Image image) => new(image.Source.Info.Width / (float)image.Rules.Density, image.Source.Info.Height / (float)image.Rules.Density);

    private static float IntrinsicHeight(LayoutNode layout, float width)
        => Aspect(layout).Map(aspect => width / (float)aspect).IfNone(() => IntrinsicSize.MaxContent.Boxed(layout, PhysicalAxis.Vertical, width));

    internal static float Basis(LayoutNode layout, PhysicalAxis along, float space) => layout.Sized(along).Based(along.Of(layout.Intrinsic), space, layout.Cascade.Theme);

    private static float Cross(LayoutNode layout, PhysicalAxis along, float space) {
        Sizing sizing = layout.Sized(along);
        return sizing.Limits.Clamped(sizing.Stretches ? space : float.Min(Basis(layout, along, space), space), layout.Cascade.Theme);
    }

    internal static float Gap(LayoutNode layout)
        => layout.View.Case<View.Flex>()
            .Filter(_ => !(layout.View.Style.Role.IsSome && layout.Style.Cascaded.Lengths.ContainsKey(StyleLength.Gap)))
            .Map(stack => layout.Cascade.Theme.Points(stack.Gap))
            .IfNone(() => layout.Style[StyleLength.Gap]);

    // --- [PLACEMENT]

    internal static LayoutNode Placed(LayoutPass pass, LayoutNode layout, PhysicalAxis along, float start, float extent)
        => Reused(layout, pass.Prior).Filter(held => along.Of(held.Frame.Size).CompareTo(extent) is 0).Map(_ => Moved(layout, along, start)).IfNone(() => {
            LayoutNode framed = layout with { Frame = along.Spanned(layout.Frame, start, extent) };
            AvailableSpace available = new(pass, framed, along);
            LayoutNode arranged = framed.View switch {
                View.Flex stack => Stacked(available, stack),
                View.Grid grid => Shown(framed, Lattice.Of(framed, grid).Guttered(available)),
                View.List list => ArrangedList(available, framed, list),
                View.Scroll scroll => Scroller.Arranged(available, scroll),
                View.Layers layers => Shown(framed, (framed.Members.Take(1).Map(first => Filled(available, first))
                    + Across(available, framed.Members.Tail, None, along.Of(layers.Align), available.Band)).Strict()),
                View.Fitted fitted => Chosen(available, fitted),
                View.Overflowing overflowing when along == overflowing.Axis
                    => framed.Members.At(overflowing.Views.Count)
                        .Map(rest => Fitted(available, overflowing, framed.Members.Take(overflowing.Views.Count).Strict(), rest)).IfNone(framed),
                View.Overflowing overflowing when along == PhysicalAxis.Horizontal
                    && Across(available, framed.Members, None, along.Of(overflowing.Align), available.Band) is var placed
                    => framed with { Members = placed, Children = placed.Take(overflowing.Views.Count).Strict() },
                View.Overflowing overflowing => framed with { Children = Across(available, framed.Children, None, along.Of(overflowing.Align), available.Band) },
                View.Plotted plotted => Gutter.Plot(available, plotted),
                View.Component or View.Opening or View.Mark or View.Text or View.Glyph or View.Image or View.Native
                    => Shown(framed, framed.Members.Map(member => Filled(available, member)).Strict()),
            };
            return along.Switch(
                (Room: available, Layout: arranged),
                horizontal: static held => Settled(Wrapped(held.Room, held.Layout)),
                vertical: static held => held.Layout switch {
                    LayoutNode.Text { ContentBox: var box } text => text with {
                        Origin = new SKPoint(box.Left, box.Top
                        + float.Max(0f, box.Height - text.Typeset.Size.Height) * (float)text.Written.VerticalAlignment),
                    },
                    LayoutNode.Box box => box,
                });
        });

    private static LayoutNode ArrangedList(AvailableSpace available, LayoutNode framed, View.List list) {
        bool variable = list.UsesVariableExtent && available.Along == list.Axis;
        LayoutNode updated = variable ? framed with {
            MeasuredExtents = framed.MeasuredExtents.AddOrUpdateRange(framed.Members.Choose(member =>
                from key in member.Path.Last
                let value = Basis(member, list.Axis, float.PositiveInfinity)
                where float.IsFinite(value) && value > 0f
                select (key, value))),
        } : framed;
        Lattice lattice = Listed(updated, list);
        LayoutNode withIndex = variable ? updated with { Virtual = lattice.Variable } : updated;
        return Shown(withIndex, lattice.Arranged(available with { Layout = withIndex }));
    }

    private static LayoutNode Settled(LayoutNode layout) => layout with { Intrinsic = new SKSize(layout.Intrinsic.Width, IntrinsicHeight(layout, layout.Frame.Width)) };

    private static LayoutNode Wrapped(AvailableSpace available, LayoutNode layout)
        => layout switch {
            LayoutNode.Text wrapped when wrapped.Typeset.Width.CompareTo(available.Space) is not 0 => wrapped with {
                Typeset = available.Pass.Prior.Find(wrapped.Path)
                    .Bind(static held => held.TextNode)
                    .Map(static held => held.Typeset)
                    .Filter(held => held.Width.CompareTo(available.Space) is 0 && ReferenceEquals(held.Paragraph, wrapped.Typeset.Paragraph))
                    .IfNone(() => wrapped.Typeset.Paragraph.At(available.Space)),
            },
            LayoutNode.Text or LayoutNode.Box => layout,
        };

    private static LayoutNode Moved(LayoutNode layout, PhysicalAxis along, float start)
        => along.Of(layout.Frame.Location).CompareTo(start) is 0
            ? layout
            : layout with { Frame = along.Spanned(layout.Frame, start, along.Of(layout.Frame.Size)) };

    private static LayoutNode Shown(LayoutNode layout, Seq<LayoutNode> placed) => layout with { Members = placed, Children = placed };

    internal static LayoutNode Filled(AvailableSpace available, LayoutNode child) => Placed(available.Pass, child, available.Along, available.Start, available.Space);

    internal static LayoutNode Aligned(AvailableSpace available, LayoutNode child, float start, float space, float align) {
        float extent = Cross(child, available.Along, space);
        return Placed(available.Pass, child, available.Along, available.Flowed(start + (space - extent) * align, extent), extent);
    }
}
