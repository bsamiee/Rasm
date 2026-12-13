using System.Collections.Generic;
using System.Globalization;
using System.Numerics;
using System.Numerics.Tensors;
using Rasm.UI.Media;
using Rasm.UI.Plotting;
using Rasm.UI.Styling;
using Rasm.UI.Typography;
using SkiaSharp;
using SuperLinq;
using Wacton.Unicolour;

namespace Rasm.UI.Layout;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record LayoutPass(HashMap<Seq<Key>, LayoutNode> Prior, HashMap<Seq<Key>, float> Offsets, Shaping Shaping, CultureInfo Culture);

internal sealed record AvailableSpace(LayoutPass Pass, LayoutNode Layout, PhysicalAxis Along, float Start, float Space);

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static partial class Layouts {

    // --- [ARRANGEMENT]

    internal static LayoutNode Arrange(LayoutPass pass, Cascade root, View node, SKSize size) => WithCorners(Framed(pass, Built(pass, root, [], node, pass.Prior.Find([])), SKRect.Create(size)), None);

    internal static LayoutNode Framed(LayoutPass pass, LayoutNode layout, SKRect frame) =>
        Placed(pass, Placed(pass, layout, PhysicalAxis.Horizontal, frame.Left, frame.Width), PhysicalAxis.Vertical, frame.Top, frame.Height);

    internal static Fin<LayoutNode> Unique(LayoutNode layout, HashMap<Seq<Key>, LayoutNode> prior) =>
        toSeq(SuperEnumerable.TraverseDepthFirst((Layout: layout, Reused: Reused(layout, prior).IsSome), held => held.Reused ? []
            : (held.Layout.Members + held.Layout.Layers).Map(member => (Layout: member, Reused: Reused(member, prior).IsSome))))
            .Filter(static held => !held.Reused)
            .Bind(static held => toSeq((held.Layout.Children + held.Layout.Layers).IndexBy(static member => member.Path)))
            .Filter(static entry => entry.index > 0).Map(static entry => entry.item.Path) switch {
                { IsEmpty: true } => layout,
                var repeated => Error.Many(repeated.Map(static path => (Error)Fault.Of(UIReason.Repeated, path))),
            };

    internal static SKSize Preferred(LayoutPass pass, LayoutNode layout, SKSize offered) {
        LayoutNode wide = Placed(pass, layout, PhysicalAxis.Horizontal, 0f, float.Min(Basis(layout, PhysicalAxis.Horizontal, offered.Width), offered.Width));
        return new SKSize(wide.Frame.Width, float.Min(Basis(wide, PhysicalAxis.Vertical, offered.Height), offered.Height));
    }

    private static Option<LayoutNode> Reused(LayoutNode layout, HashMap<Seq<Key>, LayoutNode> prior) => prior.Find(layout.Path).Filter(held => ReferenceEquals(held, layout));

    // --- [QUERIES]

    private static Sizing Sized(View node, PhysicalAxis along) =>
        SuperEnumerable.TraverseBreadthFirst(node, static current => current.Inner.AsEnumerable())
            .Select(current => along.Map(horizontal: current.Width, vertical: current.Height)).FirstOrDefault(static sizing => sizing.IsSome).IfNone(Sizing.Fit.Content);

    private static Option<Factor> Aspect(View node) =>
        node.Aspect | node.Plotted.Bind(static plane => plane.Aspect)
        | node.SwitchPartially(@default: static _ => None, image: static image => Factor.Validated(image.Source.Info.Width / (float)image.Source.Info.Height).ToOption());

    // --- [BUILD]

    internal static Option<LayoutNode> Held(LayoutPass pass, Seq<LayoutNode> earlier, Seq<Key> path) => pass.Prior.Find(path) | earlier.Find(member => member.Path == path);

    internal static LayoutNode Built(LayoutPass pass, Cascade cascade, Seq<Key> path, View node, Option<LayoutNode> prior) =>
        prior.Filter(kept => kept.View.Equals(node) && kept.Cascade.Equals(cascade)).IfNone(() => {
            Cascade pushed = node.Sheet.Styles.IsEmpty ? cascade : cascade with { Sheet = cascade.Sheet.Combine(node.Sheet) };
            RoleStyle style = (node.Role | (node.States.IsEmpty ? None : Some(cascade.Enclosing.Role)))
                .Map(role => pushed.Resolve(role, node.Role.IsNone || node.Inherits ? node.States.Union(cascade.Enclosing.States) : node.States))
                .IfNone(cascade.Enclosing);
            Cascade inner = pushed with {
                Sheet = node.Role.IsSome && !style.Cascaded.Within.IsEmpty ? pushed.Sheet.Combine(new StyleSheet(style.Cascaded.Within)) : pushed.Sheet,
                Enclosing = style,
                Background = node.Role.IsSome && node.AcceptsBackground
                    ? style.Solid.Bind(value => cascade.Theme.Color(value, style)).Map(color => color.ToUnicolour().Blend(cascade.Background.ToUnicolour(), BlendMode.Normal).ToSKColorF()).IfNone(cascade.Background)
                    : cascade.Background,
            };
            Seq<LayoutNode> earlier = prior.Map(static held => held.Members + held.Layers).IfNone([]);
            Seq<LayoutNode> members = node.SwitchPartially(
                @default: static held => Segments(held.Inner.ToSeq()),
                flex: static flex => Segments(flex.Children),
                grid: static grid => Segments(grid.Rows.Flatten()),
                lazy: static lazy => lazy.Items.Choose(key => lazy.Realized.Find(key).Map(realized => (Segment: key, View: realized with { Role = realized.Role | Some(lazy.Rows) }))),
                overlay: static overlay => Segments(overlay.Base.Cons(overlay.Above)),
                layer: static layer => (layer.Modal ? Seq<(Key Segment, View View)>((LayerStack.s_scrim, new View.Box { Role = StyleRole.Scrim })) : []) + Segments([layer.Content]),
                choice: static choice => Segments(choice.Alternatives),
                scroll: static scroll => Segments([scroll.Content]).Add((new Key.Handle(), new View.Box { Key = new Key.Handle(), Role = StyleRole.Scrollbar })),
                plot: static plot => Segments(plot.Children)).Map(member => path.Add(member.Segment) switch {
                    var at => Built(pass, inner, at, member.View, Held(pass, earlier, at)),
                }).Strict();
            LayoutNode.Box box = new() { Path = path, View = node, Cascade = cascade, Inner = inner, Style = inner.Enclosing, Members = members.Filter(static member => member.View is not View.Layer) };
            LayoutNode built = node.SwitchPartially(
                (Pass: pass, Box: box with { Children = box.Members }),
                @default: static (held, _) => held.Box,
                choice: static (held, _) => held.Box with { Children = held.Box.Members.Take(1) },
                mark: static (held, mark) => mark.Figure is Figure.Label label ? TextNode(held.Pass, held.Box, new View.Text(label.Spans)) : held.Box,
                text: static (held, text) => (LayoutNode)TextNode(held.Pass, held.Box, text)) with {
                Layers = members.Filter(static member => member.View is View.Layer),
            };
            float width = (from aspect in Aspect(built.View)
                           from height in Sized(built.View, PhysicalAxis.Vertical).Definite
                           select height * (float)aspect).IfNone(() => Boxed(built, PhysicalAxis.Horizontal, float.PositiveInfinity, least: false));
            return built with { Intrinsic = new SKSize(width, IntrinsicHeight(built, width)) };
        });

    private static LayoutNode.Text TextNode(LayoutPass pass, LayoutNode box, View.Text text) =>
        new(Typesetting.Set(pass.Shaping, text, box.Inner, Typesetting.Resolve(pass.Shaping, box.Inner, box.Style), float.PositiveInfinity, pass.Culture)) {
            Path = box.Path, View = box.View, Cascade = box.Cascade, Inner = box.Inner, Style = box.Style,
        };

    private static Seq<(Key Segment, View View)> Segments(Seq<View> nodes) => nodes.Map(static (node, index) => (Segment: node.Key.IfNone(() => new Key.Ordinal((uint)index)), View: node));

    // --- [FITS]

    private static float IntrinsicHeight(LayoutNode layout, float width) => Aspect(layout.View).Map(aspect => width / (float)aspect).IfNone(() => Boxed(layout, PhysicalAxis.Vertical, width, least: false));

    private static float Least(LayoutNode layout) => Sized(layout.View, PhysicalAxis.Horizontal).Definite.IfNone(() => Boxed(layout, PhysicalAxis.Horizontal, float.PositiveInfinity, least: true));

    private static float Boxed(LayoutNode layout, PhysicalAxis along, float measure, bool least) =>
        ((2f * layout.Inset) + layout.Switch(
            (Along: along, Measure: measure, Least: least),
            box: static (held, box) => box.View.SwitchPartially(
                (Layout: box, held.Along, held.Measure, held.Least),
                @default: static (held, _) => Widest(held.Layout.Children, held.Along, held.Least),
                flex: static (held, flex) => Gap(held.Layout) switch {
                    var gap when flex.Axis == held.Along && !(held.Least && flex.Wraps) => Summed(held.Layout.Children.Map(child => Reach(child, held.Along, held.Least)), gap),
                    var gap => Summed((flex.Wraps ? Broken(held.Layout.Children, flex.Axis, held.Measure, 2f * held.Layout.Inset, gap) : [held.Layout.Children]).Map(line => Widest(line, held.Along, held.Least)), gap),
                },
                grid: static (held, grid) => held.Least ? 0f : Lattice.Of(held.Layout, grid).Extent(held.Layout, held.Along),
                lazy: static (held, lazy) => held.Least ? 0f : Lattice.Of(held.Layout, lazy).Extent(held.Layout, held.Along),
                overlay: static (held, _) => Widest(held.Layout.Children.Head.ToSeq(), held.Along, held.Least),
                choice: static (held, choice) => Widest(
                    held.Least ? held.Layout.Members.Last.ToSeq() : (held.Along == choice.Axis ? held.Layout.Members : held.Along.Map(horizontal: held.Layout.Members, vertical: held.Layout.Children)).Take(1),
                    held.Along, held.Least),
                scroll: static (held, _) => held.Least ? 0f : Widest(Panes(held.Layout), held.Along),
                plot: static (held, _) => held.Least ? 0f : Widest(held.Layout.Children.Filter(static child => child.View.Pinned.IsNone), held.Along),
                glyph: static (held, _) => held.Layout.Style.Metrics[Metric.Icon],
                image: static (held, image) => held.Least ? 0f : held.Along.Of(image.Source.Info.Size) / (float)image.Density),
            text: static (held, text) => held.Least ? text.Typeset.MinContent : MathF.Ceiling(held.Along.Of(text.Typeset.Size))), layout.View.Role.IsSome, along == PhysicalAxis.Horizontal && !least) switch {
                (var boxed, false, _) => boxed,
                (var boxed, true, true) => float.Max(float.Min(boxed, layout.Style.Metrics[Metric.Measure]), layout.Style.Metrics[Metric.Extent]),
                (var boxed, true, false) => float.Max(boxed, layout.Style.Metrics[Metric.Extent]),
            };

    private static float Reach(LayoutNode child, PhysicalAxis along, bool least) => least ? Sized(child.View, PhysicalAxis.Horizontal).Floor(Least(child)) : Basis(child, along, float.PositiveInfinity);

    private static float Widest(Seq<LayoutNode> children, PhysicalAxis along, bool least = false) => children.Map(child => Reach(child, along, least)).Max(0f);

    private static float Summed(Seq<float> extents, float gap) => TensorPrimitives.Sum<float>([.. extents]) + (gap * float.Max(0, extents.Count - 1));

    private static float Basis(LayoutNode layout, PhysicalAxis along, float space) => Based(Sized(layout.View, along), along.Of(layout.Intrinsic), space);

    internal static float Based(Sizing sizing, float fit, float space) =>
        sizing.Limits.Clamped(sizing.Switch(
            (Fit: fit, Space: space),
            @fixed: static (_, held) => held.Extent,
            fit: static (state, _) => state.Fit,
            grow: static (state, _) => state.Fit,
            percent: static (state, held) => float.IsFinite(state.Space) ? (float)held.Fraction * state.Space : state.Fit));

    private static float Cross(LayoutNode layout, PhysicalAxis along, float space) =>
        Sized(layout.View, along) switch {
            { Stretches: true } sizing => sizing.Limits.Clamped(space),
            var sizing => sizing.Limits.Clamped(float.Min(Based(sizing, along.Of(layout.Intrinsic), space), space)),
        };

    private static float Gap(LayoutNode layout) => layout.Style.Metrics[Metric.Gap];

    // --- [PLACEMENT]

    private static LayoutNode Placed(LayoutPass pass, LayoutNode layout, PhysicalAxis along, float start, float extent) =>
        Reused(layout, pass.Prior).Filter(held => along.Of(held.Frame.Size).CompareTo(extent) is 0).Map(held => Moved(held, along, start)).IfNone(() => {
            LayoutNode framed = layout with { Frame = along.Spanned(layout.Frame, start, extent) };
            SKRect box = framed.ContentBox;
            AvailableSpace available = new(pass, framed, along, along.Of(box.Location), along.Of(box.Size));
            return along.Switch(
                (Room: available, Layout: Arranged(available)),
                horizontal: static held => Wrapped(held.Room, held.Layout) switch {
                    var set => set with { Intrinsic = new SKSize(set.Intrinsic.Width, IntrinsicHeight(set, set.Frame.Width)) },
                },
                vertical: static held => held.Layout.Switch(
                    box: static box => (LayoutNode)box,
                    text: static text => text.ContentBox switch {
                        var box => text with { Origin = new SKPoint(box.Left, box.Top + (float.Max(0f, box.Height - text.Typeset.Size.Height) * (float)text.Typeset.Text.Align.Y)) },
                    }));
        });

    private static LayoutNode Wrapped(AvailableSpace available, LayoutNode layout) =>
        layout.Switch(
            available,
            box: static (_, box) => (LayoutNode)box,
            text: static (available, wrapped) => wrapped.Typeset.Width.CompareTo(available.Space) is 0
                ? wrapped
                : wrapped with {
                    Typeset = available.Pass.Prior.Find(wrapped.Path)
                        .Bind(static held => held.TextNode)
                        .Map(static held => held.Typeset)
                        .Filter(held => held.Width.CompareTo(available.Space) is 0 && held.Text.Equals(wrapped.Typeset.Text) && held.Style.Equals(wrapped.Typeset.Style))
                        .IfNone(() => Typesetting.Set(available.Pass.Shaping, wrapped.Typeset.Text, wrapped.Inner, wrapped.Typeset.Style, available.Space, available.Pass.Culture)),
                });

    private static Option<float> Baseline(LayoutNode layout, Baseline baseline) =>
        toSeq(SuperEnumerable.TraverseDepthFirst((Layout: layout, Offset: 0f), static held => held.Layout.Children.Map(child => (Layout: child, Offset: held.Offset + child.Frame.Top))))
            .Choose(held => from text in held.Layout.TextNode
                            from at in text.Typeset.At(baseline)
                            select held.Offset + text.Origin.Y + at) switch {
                                var lines => baseline.Line.IsFromEnd ? lines.Last : lines.Head,
                            };

    private static LayoutNode Moved(LayoutNode layout, PhysicalAxis along, float start) =>
        along.Of(layout.Frame.Location).CompareTo(start) is 0
            ? layout
            : layout with { Frame = along.Spanned(layout.Frame, start, along.Of(layout.Frame.Size)) };

    private static LayoutNode Shown(LayoutNode layout, Seq<LayoutNode> placed) => layout with { Members = placed, Children = placed };

    internal static LayoutNode Filled(AvailableSpace available, LayoutNode child) => Placed(available.Pass, child, available.Along, available.Start, available.Space);

    private static LayoutNode Layered(AvailableSpace available, LayoutNode child) => Aligned(available, child, available.Start, available.Space, child.View.Align.Of(available.Along));

    private static LayoutNode Aligned(AvailableSpace available, LayoutNode child, float start, float space, float align) {
        float extent = Cross(child, available.Along, space);
        return Placed(available.Pass, child, available.Along, start + ((space - extent) * align), extent);
    }

    private static LayoutNode Arranged(AvailableSpace available) =>
        available.Layout.View.SwitchPartially(
            available,
            @default: static (held, _) => Shown(held.Layout, held.Layout.Members.Map(member => Filled(held, member))),
            flex: static (held, flex) => Flexed(held, flex) switch {
                var placed => Shown(held.Layout, Gutter.Shared(held, placed.Map(static item => item.Child), flex.Axis.Cross, index => placed[index].Line)),
            },
            grid: static (held, grid) => Lattice.Of(held.Layout, grid) switch {
                var lattice => Shown(held.Layout, Gutter.Shared(held, Gutter.Shared(held, lattice.Arranged(held), PhysicalAxis.Vertical, index => lattice.Cells[index].Line), PhysicalAxis.Horizontal, index => lattice.Cells[index].Track)),
            },
            lazy: static (held, lazy) => Shown(held.Layout, Lattice.Of(held.Layout, lazy).Arranged(held)),
            overlay: static (held, _) => Shown(held.Layout, Overlaid(held)),
            choice: static (held, choice) => Chosen(held, choice),
            scroll: static (held, scroll) => Scrolled(held, scroll),
            plot: static (held, plot) => Gutter.Empty.Plot(held, plot));

    private static Seq<(LayoutNode Child, int Line)> Flexed(AvailableSpace available, View.Flex flex) =>
        ((flex.Wraps, available.Along == flex.Axis, flex.Axis == PhysicalAxis.Vertical) switch {
            (false, true, _) => Seq<Seq<LayoutNode>>(Along(available, available.Layout.Members)),
            (false, false, _) or (true, false, true) => Seq<Seq<LayoutNode>>(Across(available, available.Layout.Members, flex.Baseline)),
            (true, true, var upright) => Stacked(available.Layout, flex).Map(line => Along(available, upright
                ? line.Members.Map(child => Aligned(available with { Along = flex.Axis.Cross }, child, line.Start, line.Extent, child.View.Align.Of(flex.Axis.Cross)))
                : line.Members)),
            (true, false, false) => Stacked(available.Layout, flex).Map(line => Across(available with { Start = line.Start, Space = line.Extent }, line.Members, flex.Baseline)),
        }).Map(static (line, index) => line.Map(child => (Child: child, Line: index))).Flatten();

    private static Seq<Seq<LayoutNode>> Broken(Seq<LayoutNode> children, PhysicalAxis along, float extent, float inset, float gap) =>
        children.Fold((Lines: Seq<Seq<LayoutNode>>(), Line: Seq<LayoutNode>(), Width: 0d), (held, child) => Basis(child, along, extent - inset) switch {
            var basis when held.Line.IsEmpty => (held.Lines, Seq(child), (double)basis),
            var basis when held.Width + gap + basis + inset <= extent => (held.Lines, held.Line.Add(child), held.Width + gap + basis),
            var basis => (held.Lines.Add(held.Line), Seq(child), (double)basis),
        }) switch {
            (var lines, { IsEmpty: true }, _) => lines,
            (var lines, var line, _) => lines.Add(line),
        };

    private static Seq<(Seq<LayoutNode> Members, float Start, float Extent)> Stacked(LayoutNode layout, View.Flex flex) {
        Seq<(Seq<LayoutNode> Members, float Extent)> lines = Broken(layout.Members, flex.Axis, flex.Axis.Of(layout.Frame.Size), 2f * layout.Inset, Gap(layout))
            .Map(line => (Members: line, Extent: Widest(line, flex.Axis.Cross))).Strict();
        SKRect box = layout.ContentBox;
        float share = float.Max(0f, flex.Axis.Cross.Of(box.Size) - Summed(lines.Map(static line => line.Extent), Gap(layout))) / int.Max(1, lines.Count);
        return lines.Zip(Started(layout, lines.Map(line => line.Extent + share)))
            .Map(held => (held.First.Members, Start: flex.Axis.Cross.Of(box.Location) + held.Second.Start, held.Second.Extent));
    }

    private static Seq<LayoutNode> Along(AvailableSpace available, Seq<LayoutNode> children) {
        float gap = Gap(available.Layout);
        float space = available.Space - (gap * float.Max(0, children.Count - 1));
        Seq<float> extents = Distribute(children.Map(child => Sized(child.View, available.Along) switch {
            var sizing => (Sizing: sizing, Basis: Basis(child, available.Along, space), Floor: sizing.Floor(available.Along.Map(horizontal: Least(child), vertical: 0f))),
        }), space);
        return children.Zip(extents.Zip(extents.Scan(available.Start, (start, extent) => start + extent + gap)))
            .Map(placed => Placed(available.Pass, placed.First, available.Along, placed.Second.Second, placed.Second.First));
    }

    private static Seq<LayoutNode> Across(AvailableSpace available, Seq<LayoutNode> children, Option<Baseline> baseline) {
        Seq<LayoutNode> layered = children.Map(member => Layered(available, member));
        return (from line in baseline
                where available.Along == PhysicalAxis.Vertical
                let lines = layered.Map(child => (Child: child, Line: Baseline(child, line))).Strict()
                let most = lines.Choose(static held => held.Line).Max(0f)
                select lines.Map(held => held.Line.Map(at => Moved(held.Child, available.Along, available.Start + most - at)).IfNone(held.Child))).IfNone(layered);
    }

    private static LayoutNode Chosen(AvailableSpace available, View.Choice choice) =>
        available.Along == choice.Axis
            ? (available.Layout.Members.Find(alternative => Sized(alternative.View, available.Along) switch {
                var sizing => (sizing.Stretches && available.Along == PhysicalAxis.Horizontal ? sizing.Floor(Least(alternative)) : Basis(alternative, available.Along, float.PositiveInfinity)) <= available.Space,
            }) | available.Layout.Members.Last)
                .Map(chosen => available.Layout with { Children = [Filled(available, chosen)] })
                .IfNone(available.Layout)
            : available.Along.Switch(
                available,
                horizontal: static held => Shown(held.Layout, held.Layout.Members.Map(member => Filled(held, member))),
                vertical: static held => held.Layout with { Children = held.Layout.Children.Map(child => Filled(held, child)) });

    private static Seq<LayoutNode> Overlaid(AvailableSpace available) =>
        available.Layout.Members.Match(
            Empty: static () => Seq<LayoutNode>(),
            Tail: (baseNode, above) => available.Layout.ContentBox switch {
                var box => SKMatrix.CreateScaleTranslation(box.Width, box.Height, box.Left, box.Top) switch {
                    var placed => Filled(available, baseNode).Cons(Pins(available, box, above, at => placed.MapPoint(at), Layered)),
                },
            });

    internal static Seq<LayoutNode> Pins(AvailableSpace available, SKRect box, Seq<LayoutNode> members, Func<Vector2, SKPoint> at, Func<AvailableSpace, LayoutNode, LayoutNode> unpinned) =>
        members.Map(member => member.View.Pinned.Match(
            Some: pin => available.Along == PhysicalAxis.Horizontal ? member : Pinned(available, box, member, pin, at),
            None: () => unpinned(available, member)));

    private static LayoutNode Pinned(AvailableSpace available, SKRect box, LayoutNode member, View.Pin pin, Func<Vector2, SKPoint> at) {
        SKPoint point = at(pin.At);
        Option<SKPoint> end = pin.Span.Map(span => at(pin.At + span));
        return toSeq(PhysicalAxis.Items).Fold(member, (held, axis) => end.Match(
            Some: to => Placed(available.Pass, held, axis, float.Min(axis.Of(point), axis.Of(to)), MathF.Abs(axis.Of(to) - axis.Of(point))),
            None: () => Cross(held, axis, axis.Of(box.Size)) switch {
                var extent => Placed(available.Pass, held, axis, Sized(held.View, axis).Stretches ? axis.Of(box.Location) : axis.Of(point) - (pin.Align.Of(axis) * extent), extent),
            }));
    }

    // --- [CORNER]

    internal static LayoutNode WithCorners(LayoutNode layout, Option<(Corners Corners, SKRect Frame)> background) {
        Corners corners = (layout.View.Role.IsSome, layout.Style.Shape) switch {
            (false, _) => Corners.Square,
            (true, Shape.Capsule) => Corners.Round(float.Min(layout.Frame.Width, layout.Frame.Height) / 2f),
            (true, _) => background.Filter(_ => !layout.Style.Cascaded.Metrics.ContainsKey(Metric.Radius)).Map(outer => outer.Corners.Within(outer.Frame, layout.Frame))
                .IfNone(() => Corners.Round(layout.Style.Metrics[Metric.Radius])).Fitted(layout.Frame.Size),
        };
        Option<(Corners Corners, SKRect Frame)> inner = (layout.HasBackground ? Some<(Corners Corners, SKRect Frame)>((corners, layout.Frame)) : background)
            .Map(held => (held.Corners, Frame: SKRect.Create(held.Frame.Location - layout.Frame.Location, held.Frame.Size)));
        HashMap<LayoutNode, LayoutNode> children = toHashMap(layout.Children.Map(child => (child, WithCorners(child, inner))));
        return layout.Corners == corners && children.ForAll(static (was, now) => ReferenceEquals(was, now))
            ? layout
            : layout with {
                Corners = corners,
                Children = layout.Children.Map(child => children[child]),
                Members = layout.Members.Map(member => children.Find(member).IfNone(member)),
            };
    }

    // --- [DISTRIBUTION]

    internal static Seq<float> Distribute(Seq<(Sizing Sizing, float Basis, float Floor)> items, float space) {
        double[] extents = [.. items.Map(static item => (double)item.Basis)];
        return (float.IsFinite(space), space - TensorPrimitives.Sum(extents)) switch {
            (false, _) => items.Map(static item => item.Basis).Strict(),
            (true, >= 0d and var free) => Grown(items, extents, free),
            (true, _) => toSeq(toSeq(items.Map(static item => item.Sizing.ShrinkTier).Somes().Distinct().Order())
                .Fold(extents, (held, tier) => Shrunk(items, held, TensorPrimitives.Sum(held) - space, tier))).Map(static extent => (float)extent).Strict(),
        };
    }

    private static double[] Shrunk(Seq<(Sizing Sizing, float Basis, float Floor)> items, double[] extents, double deficit, int tier) {
        double[] room = [.. items.Map((item, index) => item.Sizing.ShrinkTier == Some(tier) ? double.Max(0d, extents[index] - item.Floor) : 0d)];
        double total = TensorPrimitives.Sum(room);
        TensorPrimitives.MultiplyAdd(room, total switch { > 0d => -double.Clamp(deficit, 0d, total) / total, _ => 0d }, extents, room);
        return room;
    }

    private static Seq<float> Grown(Seq<(Sizing Sizing, float Basis, float Floor)> items, double[] extents, double free) {
        IEnumerable<(double Capacity, double Weight, double Limit)> active = items.Map((item, index) => (Capacity: (double)item.Sizing.Limits.Max - extents[index], Weight: (double)item.Sizing.GrowWeight))
            .Filter(static item => item.Capacity > 0d && item.Weight > 0d).Map(static item => (item.Capacity, item.Weight, Limit: item.Capacity / item.Weight)).OrderBy(static item => item.Limit);
        double scale = toSeq(active.ScanRight(static (item, later) => (item.Capacity, item.Weight + later.Weight, item.Limit)))
            .Scan((Free: free, Scale: 0d, Done: false), static (held, item) => (held.Free / item.Weight) switch {
                var share when share <= item.Limit => (held.Free, share, true),
                _ => (held.Free - item.Capacity, item.Limit, false),
            }).TakeUntil(static held => held.Done).Last().Scale;
        return items.Map((item, index) => (float)double.Min(item.Sizing.Limits.Max, extents[index] + (scale * item.Sizing.GrowWeight))).Strict();
    }
}
