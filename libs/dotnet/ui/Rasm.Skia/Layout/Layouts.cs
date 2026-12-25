using Rasm.Skia.Editing;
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
        LayoutPass offered = pass with { Width = size.Width, Height = size.Height };
        LayoutNode built = Built(offered, root, [pane], node, pass.Prior.Find([pane]), Some(size));
        return Reused(built, offered.Prior).Exists(prior => prior.Frame == SKRect.Create(size))
            ? built : Framed(offered, built, SKRect.Create(size)).Cornered();
    }

    internal static LayoutNode Framed(LayoutPass pass, LayoutNode layout, SKRect frame) {
        return pass.Adapts ? Arranged() : Axes(pass, layout);

        LayoutNode Arranged() {
            HashMap<Key, HashMap<int, float>> groups = Lattice.Columns(layout);
            LayoutNode placed = Axes(pass with { SharedColumns = groups }, Shared(layout, groups));
            HashMap<Key, HashMap<int, float>> settled = Lattice.Columns(placed);
            return settled == groups ? placed : Axes(pass with { SharedColumns = settled }, Shared(placed, settled));
        }

        LayoutNode Axes(LayoutPass scoped, LayoutNode node) => Placed(scoped,
            Placed(scoped, node, PhysicalAxis.Horizontal, frame.Left, frame.Width), PhysicalAxis.Vertical, frame.Top, frame.Height);
    }

    internal static Fin<LayoutNode> Unique(LayoutNode layout, HashMap<Seq<Key>, LayoutNode> prior)
        => Reused(layout, prior).IsSome ? layout : toSeq(SuperEnumerable.TraverseDepthFirst(layout, held => held.Members.Filter(member => Reused(member, prior).IsNone)))
            .Bind(static held => toSeq(held.Children.IndexBy(static member => member.Path)).Filter(static entry => entry.index > 0).Map(static entry => entry.item.Path))
            .Strict() switch {
                { IsEmpty: true } => layout,
                var repeated => Error.Many(repeated.Map(static path => (Error)Fault.Of(SkiaReason.Repeated, path))),
            };

    internal static SKSize Preferred(LayoutPass pass, LayoutNode layout, SKSize offered) {
        LayoutPass measured = pass with { Height = offered.Height };
        LayoutNode candidate = layout.View is View.Component && layout.Offer != offered
            ? Built(measured, layout.Cascade, layout.Path, layout.View, Some(layout), Some(offered)) : layout;
        HashMap<Key, HashMap<int, float>> groups = Lattice.Columns(candidate);
        LayoutNode shared = Shared(candidate, groups);
        LayoutNode wide = Placed(measured with { SharedColumns = groups }, shared, PhysicalAxis.Horizontal,
            0f, float.Min(Basis(shared, PhysicalAxis.Horizontal, offered.Width), offered.Width));
        return new SKSize(wide.Frame.Width, float.Min(Basis(wide, PhysicalAxis.Vertical, offered.Height), offered.Height));
    }

    // --- [COMPARISON]

    private static Option<LayoutNode> Reused(LayoutNode layout, HashMap<Seq<Key>, LayoutNode> prior)
        => prior.Find(layout.Path).Filter(layout.SameStructure);

    private static bool ActionallySame(View prior, View next)
        => ReferenceEquals(prior, next) || (ReferenceEquals(prior.Behavior, next.Behavior) && prior.Spoken == next.Spoken
            && (prior, next) switch {
                (View.Component, View.Component) => false,
                (View.Text a, View.Text b) => a.Spans.Count == b.Spans.Count && a.Spans.Zip(b.Spans).ForAll(static pair => OptionRefEqual(pair.First.Part, pair.Second.Part)),
                (View.List a, View.List b) => ReferenceEquals(a.Element, b.Element) && OptionRefEqual(a.Estimate, b.Estimate) && OptionRefEqual(a.ExactExtent, b.ExactExtent),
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
                    && ReferenceEquals(a.Element, b.Element) && OptionRefEqual(a.Estimate, b.Estimate) && OptionRefEqual(a.ExactExtent, b.ExactExtent),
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

    internal static bool OptionRefEqual<T>(Option<T> left, Option<T> right) where T : class
        => (left.Case, right.Case) switch {
            (null, null) => true,
            (T first, T second) => ReferenceEquals(first, second),
            _ => false,
        };

    // --- [CONSTRUCTION]

    internal static LayoutNode Built(LayoutPass pass, Cascade cascade, Seq<Key> path, View node, Option<LayoutNode> prior, Option<SKSize> allocated = default) {
        HashSet<StyleState> live = pass.Live.Find(path).IfNone(HashSet<StyleState>());
        bool changed = pass.Changed.Contains(path);
        SKSize offer = node is View.Component ? allocated.IfNone(Provisional) : SKSize.Empty;
        Option<LayoutNode> reusable = prior.Filter(kept => kept.Path == path && !changed && kept.Mirrors == pass.Mirrors
            && kept.Cascade.Equals(cascade) && (node is not View.Component || kept.Offer == offer) && Listed(pass, kept));

        LayoutPass descendants = node is View.Plotted && pass.Mirrors ? pass with { Mirrors = false } : pass;
        return (reusable.Filter(kept => ActionallySame(kept.View, node) && kept.View.Equals(node))
            || reusable.Filter(kept => VisuallySame(kept.View, node)).Bind(Rebind)).IfNone(() => Build([]));

        SKSize Provisional() {
            SKSize available = prior.Filter(kept => !changed && ReferenceEquals(kept.View, node)).Map(static kept => kept.Offer)
                .IfNone(new SKSize(pass.Width, pass.Height));
            return new SKSize(node.BoxSizing.Width.Definite(cascade.Theme).IfNone(available.Width),
                node.BoxSizing.Height.Definite(cascade.Theme).IfNone(available.Height));
        }

        Option<LayoutNode> Rebind(LayoutNode kept)
            => node switch {
                View.Mark or View.Text or View.Glyph or View.Image or View.Native => Some(
                    ((kept, node) switch {
                        (LayoutNode.Text textNode, View.Text textView) => textNode with { View = node, Written = textView },
                        _ => kept with { View = node },
                    }).Cornered()),
                View.List or View.Overflowing or View.Component => None,
                View.Flex or View.Grid or View.Scroll or View.Layers or View.Fitted or View.Opening or View.Plotted => FixedMembers(node).Strict() switch {
                    var segments when segments.Count != kept.Members.Count => None,
                    var segments => segments.Zip(kept.Members).Map(pair => (pair.First.View, At: path.Add(pair.First.Segment), Member: pair.Second))
                        .Map(held => Built(descendants, kept.Inner, held.At, held.View, pass.Prior.Find(held.At) || Some(held.Member).Filter(member => member.Path == held.At)))
                        .Strict() switch {
                            var members when members.Zip(kept.Members).ForAll(static pair => pair.First.SameStructure(pair.Second))
                                => (kept.WithMembers(members) with { View = node }).Cornered(),
                            var members => Build(members),
                        },
                },
            };

        LayoutNode Build(Seq<LayoutNode> rebound) {
            Cascade inner = cascade.Entered(node with { Style = node.Style with { States = node.Style.States.Union(live) } });
            LayoutNode shell = node.Written.Match(
                Some: text => {
                    (Passage passage, Inking inking) = Typesetting.Composed(pass.Shaping, inner, text,
                        node.Behavior.Part.Bind(Option<TextSelection> (part) => part switch {
                            Part.Select select => select.Share(text.Content),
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
            Option<Lattice> window = node.Case<View.List>().Map(list => Listed(shell with {
                Frame = prior.Map(static held => held.Frame).IfNone(SKRect.Empty),
                Members = prior.Map(static held => held.Members).IfNone([]),
                Virtual = prior.Filter(held => held.Inner.Equals(inner) && held.View is View.List previous
                    && previous.Axis == list.Axis && previous.Across == list.Across && ReferenceEquals(previous.Rows, list.Rows))
                    .Bind(static held => held.Virtual),
            }, list));
            HashMap<Seq<Key>, LayoutNode> earlier = prior.Map(static held => HashMap<Seq<Key>, LayoutNode>()
                .AddOrUpdateRange(held.Members.Map(static child => (child.Path, child)))).IfNone([]);
            LayoutPass nearby = node is View.Component ? descendants with {
                Width = float.MaxNumber(0f, (float.IsFinite(offer.Width) ? offer.Width : pass.Width) - 2f * shell.Inset),
                Height = float.MaxNumber(0f, offer.Height - 2f * shell.Inset),
            } : descendants;
            Seq<(LayoutNode Layout, int Ordinal)> built = (node switch {
                View.List list => window.Map(held => Visible(pass, held, list)).IfNone([])
                    .Map(held => (held.Key, Element: list.Element(held.Key), held.Index))
                    .Map(held => (Segment: held.Key, View: held.Element with {
                        Style = held.Element.Style
                        with { Role = held.Element.Style.Role | Some(list.Rows) },
                    }, Ordinal: held.Index)),
                View.Overflowing overflowing => Collapsible(overflowing),
                View.Component component => Segments([new Context.Measurement(nearby, path).Drawn(component, new Context(cascade.Theme, inner.Enclosing.Phase, pass.Tier, pass.Format, nearby.Width) {
                    Enclosing = inner,
                    Height = nearby.Height,
                    Hovered = pass.Hovered.Filter(hover => hover.StartsWith(path)).Map(hover => hover.Skip(path.Count).Strict()),
                })]),
                View.Flex or View.Grid or View.Scroll or View.Layers or View.Fitted or View.Opening or View.Plotted
                    or View.Mark or View.Text or View.Glyph or View.Image or View.Native => FixedMembers(node),
            }).Map(member => (Member: member, At: path.Add(member.Segment)))
                .Map((held, index) => (Layout: rebound.At(index)
                    .IfNone(() => Built(nearby, inner, held.At, held.Member.View, pass.Prior.Find(held.At) || earlier.Find(held.At))), held.Member.Ordinal))
                .Strict();
            Seq<LayoutNode> members = built.Map(static member => member.Layout).Strict();
            LayoutNode layout = shell with {
                Frame = window.Map(static held => held.Layout.Frame).IfNone(SKRect.Empty),
                Virtual = window.Bind(static held => held.Layout.Virtual),
                Mirrors = pass.Mirrors,
                Offer = offer,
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
                       select height * aspect).IfNone(() => Measure(layout, PhysicalAxis.Horizontal, float.PositiveInfinity));
        return layout with { Intrinsic = new SKSize(width, IntrinsicHeight(layout, width)) };
    }

    private static LayoutNode Shared(LayoutNode root, HashMap<Key, HashMap<int, float>> groups) {
        return groups.IsEmpty ? root : Resized(root);

        LayoutNode Resized(LayoutNode node) {
            HashMap<int, float> widths = node.View.Case<View.Grid>().Bind(static grid => grid.Columns.Shared).Bind(groups.Find).IfNone([]);
            Seq<LayoutNode> members = node.Members.Map(child => child.HasSharedColumns ? Resized(child) : child).Strict();
            return members == node.Members && widths == node.Columns ? node : Measured(node.WithMembers(members) with { Columns = widths });
        }
    }

    private static Seq<(Key Segment, View View, int Ordinal)> Segments(Seq<View> nodes)
        => nodes.Map(static (node, index) => (Segment: node.Key.IfNone(() => new Key.Position((uint)index)), View: node, Ordinal: index));

    // --- [MEASUREMENT]

    internal static float Measure(LayoutNode layout, PhysicalAxis along, float offer, bool minimum = false) {
        float Reach(LayoutNode child) => minimum ? MinimumWidth(child) : Basis(child, along, float.PositiveInfinity);
        float Widest(Seq<LayoutNode> children) => children.Map(Reach).Max(0f);

        float content = layout switch {
            { View.Shrinks: true } when minimum => 0f,
            LayoutNode.Text text => minimum ? text.Typeset.Paragraph.MinContent : along.Of(text.Typeset.Size),
            LayoutNode.Box { View: View.Flex stack } box when stack.Axis == along => minimum && stack.Wraps
                ? Widest(box.Children) : Summed(box.Children.Map(Reach), Gap(box)),
            LayoutNode.Box { View: View.Flex { Wraps: true } stack } box
                => Summed(Broken(box.Children, stack.Axis, offer, 2f * box.Inset, Gap(box)).Map(line => LineExtent(line, along, stack.Baseline, Reach)), Gap(box)),
            LayoutNode.Box { View: View.Flex stack } box => LineExtent(box.Children, along, stack.Baseline, Reach),
            LayoutNode.Box { View: View.Overflowing overflowing } box => Extent(box, overflowing, along, minimum, Reach),
            LayoutNode.Box { View: View.Grid grid } box => Lattice.Of(box, grid).Extent(along),
            LayoutNode.Box { View: View.List list } box => Listed(box, list).Extent(along),
            LayoutNode.Box { View: View.Fitted fitted } box => ((minimum ? box.Members.Last
                : along == PhysicalAxis.Horizontal || along == fitted.Along.IfNone(PhysicalAxis.Horizontal) ? box.Members.Head : None)
                || box.Children.Head).Map(Reach).IfNone(0f),
            LayoutNode.Box { View: View.Scroll } box => Widest(Scroller.Panes(box)),
            LayoutNode.Box { View: View.Glyph } box => box.Style[StyleLength.Icon],
            LayoutNode.Box { View: View.Image image } => along.Of(image.Rules.NaturalSize(image.Source.Info.Size)),
            LayoutNode.Box { View: View.Layers or View.Component or View.Opening } box => Widest(box.Children),
            LayoutNode.Box { View: View.Plotted or View.Mark or View.Text or View.Native } => 0f,
        };
        float boxed = 2f * layout.Inset + content;
        return layout.View.Style.Role.IsNone ? boxed : float.Max(layout.Style[StyleLength.Extent],
            along == PhysicalAxis.Horizontal ? layout.Style.Resolved(StyleLength.Measure).Fold(boxed, float.Min) : boxed);
    }

    private static float MinimumWidth(LayoutNode child) {
        Sizing sizing = child.Sized(PhysicalAxis.Horizontal);
        SolvedTheme theme = child.Cascade.Theme;
        return sizing.Definite(theme).IfNone(() => sizing.Limits.Clamped(child.Least.Value, theme));
    }

    private static float IntrinsicHeight(LayoutNode layout, float width)
        => Aspect(layout).Map(aspect => width / aspect).IfNone(() => Measure(layout, PhysicalAxis.Vertical, width));

    private static Option<float> Aspect(LayoutNode layout)
        => (layout.View.BoxSizing.Aspect
                || layout.View.Style.Role.Bind(_ => layout.Style.Cascaded.Aspect)
                || layout.View.Case<View.Plotted>().Bind(static plotted => plotted.Plane.Aspect)).Map(static ratio => (float)ratio)
            || layout.View.Case<View.Image>().Map(static image => image.Rules.NaturalSize(image.Source.Info.Size))
                .Map(static size => size.Width / size.Height).Filter(static ratio => ratio is > 0f and < float.PositiveInfinity);

    internal static float Basis(LayoutNode layout, PhysicalAxis along, float space) => layout.Sized(along).Based(along.Of(layout.Intrinsic), space, layout.Cascade.Theme);

    private static float Cross(LayoutNode layout, PhysicalAxis along, float space) {
        (float basis, float most, float weight, float least, _) = layout.Sized(along).Track(along.Of(layout.Intrinsic), space, layout.Cascade.Theme);
        return float.Min(most, float.MaxNumber(least, weight > 0f ? space : float.Min(basis, space)));
    }

    internal static float Gap(LayoutNode layout)
        => layout.View.Case<View.Flex>()
            .Filter(_ => !(layout.View.Style.Role.IsSome && layout.Style.Cascaded.Lengths.ContainsKey(StyleLength.Gap)))
            .Map(stack => layout.Cascade.Theme.Points(stack.Gap))
            .IfNone(() => layout.Style[StyleLength.Gap]);

    // --- [PLACEMENT]

    internal static LayoutNode Placed(LayoutPass pass, LayoutNode layout, PhysicalAxis along, float start, float extent) {
        SKRect frame = along.Spanned(layout.Frame, start, extent);
        SKSize offer = along == PhysicalAxis.Horizontal ? new SKSize(extent, layout.Offer.Height) : new SKSize(layout.Offer.Width, extent);
        return pass.Adapts && layout.View is View.Component && layout.Offer != offer ? Redrawn()
            : Reused(layout, pass.Prior).Filter(held => held.Frame.Size == layout.Frame.Size && along.Of(layout.Frame.Size).CompareTo(extent) is 0)
                .Map(_ => Moved(layout, along, start)).IfNone(() => PlacedAxis(pass, layout with { Frame = frame }, along));

        LayoutNode Redrawn() {
            LayoutNode built = Built(pass, layout.Cascade, layout.Path, layout.View, Some(layout), Some(offer)) with { Frame = frame };
            LayoutNode fitted = built.HasSharedColumns ? Shared(built, pass.SharedColumns) : built;
            return PlacedAxis(pass, along == PhysicalAxis.Vertical ? PlacedAxis(pass, fitted, PhysicalAxis.Horizontal) : fitted, along);
        }
    }

    private static LayoutNode PlacedAxis(LayoutPass pass, LayoutNode framed, PhysicalAxis along) {
        AvailableSpace available = new(pass, framed, along);
        LayoutNode arranged = framed.View switch {
            View.Flex stack => Stacked(available, stack),
            View.Grid grid => Shown(framed, Lattice.Of(framed, grid).Arranged(available)),
            View.List list => ArrangedList(available, list),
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
            horizontal: static held => {
                LayoutNode wrapped = Wrapped(held.Room, held.Layout);
                return wrapped with { Intrinsic = new SKSize(wrapped.Intrinsic.Width, IntrinsicHeight(wrapped, wrapped.Frame.Width)) };
            },
            vertical: static held => held.Layout switch {
                LayoutNode.Text { ContentBox: var box } text => text with {
                    Origin = new SKPoint(box.Left, box.Top + float.Max(0f, box.Height - text.Typeset.Size.Height) * (float)text.Written.VerticalAlignment),
                },
                LayoutNode.Box box => box,
            });
    }

    private static LayoutNode ArrangedList(AvailableSpace available, View.List list) {
        LayoutNode framed = available.Layout;
        bool measured = list.VariableExtent || list.Estimate.IsSome;
        Lattice lattice = Listed(framed, list, measured && available.Along == list.Axis ? Measures(framed) : []);
        LayoutNode placed = Shown(lattice.Layout, lattice.Arranged(available));
        return measured && available.Along != list.Axis && list.Axis == PhysicalAxis.Horizontal ? Reflow(placed) : placed;

        Seq<(Key Key, float Extent)> Measures(LayoutNode layout)
            => layout.Members.Choose(member =>
                from key in member.Path.Last
                let value = Basis(member, list.Axis, float.PositiveInfinity)
                where value is > 0f and < float.PositiveInfinity
                select (Key: key, Extent: value));

        LayoutNode Reflow(LayoutNode layout) {
            Seq<LayoutNode> members = layout.Members.Map(static member => {
                float height = member.ContentBox.Height;
                return Aspect(member).Filter(_ => height > 0f).Map(aspect => height * aspect + 2f * member.Inset)
                    .Filter(width => width.CompareTo(member.Intrinsic.Width) is not 0)
                    .Map(width => member with { Intrinsic = new SKSize(width, member.Intrinsic.Height) }).IfNone(member);
            }).Strict();
            LayoutNode fitted = members == layout.Members ? layout : layout.WithMembers(members);
            Lattice settled = Listed(fitted, list, Measures(fitted));
            return ReferenceEquals(fitted, layout) && settled.Layout.Virtual == layout.Virtual ? layout
                : Shown(settled.Layout, settled.Arranged(available with { Layout = settled.Layout, Along = list.Axis }));
        }
    }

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
