using System.Numerics;
using System.Reflection;
using Rasm.Editing;
using Rasm.Skia.Figures;
using Rasm.Skia.Interactions;
using Rasm.Skia.Styling;
using Rasm.Skia.Text;
using Rasm.Typography;
using SkiaSharp;
using SuperLinq;

namespace Rasm.Skia.Layout;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Layouts {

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
        LayoutNode candidate = layout.Adapts(measured, offered)
            ? Built(measured, layout.Cascade, layout.Path, layout.View, Some(layout), Some(offered)) : layout;
        HashMap<Key, HashMap<int, float>> groups = Lattice.Columns(candidate);
        LayoutNode shared = Shared(candidate, groups);
        LayoutNode wide = Placed(measured with { SharedColumns = groups }, shared, PhysicalAxis.Horizontal,
            0f, float.Min(shared.Basis(PhysicalAxis.Horizontal, offered.Width), offered.Width));
        return new SKSize(wide.Frame.Width, float.Min(wide.Basis(PhysicalAxis.Vertical, offered.Height), offered.Height));
    }

    private static Option<LayoutNode> Reused(LayoutNode layout, HashMap<Seq<Key>, LayoutNode> prior)
        => prior.Find(layout.Path).Filter(layout.SameStructure);

    // --- [CONSTRUCTION]

    internal static LayoutNode Built(LayoutPass pass, Cascade cascade, Seq<Key> path, View node, Option<LayoutNode> prior, Option<SKSize> allocated = default) {
        HashSet<StyleState> live = pass.Live.Find(path).IfNone(HashSet<StyleState>());
        bool changed = pass.Changed.Contains(path);
        SKSize offer = node is View.Component ? allocated.IfNone(Provisional) : SKSize.Empty;
        Option<LayoutNode> reusable = prior.Filter(kept => kept.Path == path && !changed && kept.Mirrors == pass.Mirrors
            && kept.Cascade.Equals(cascade) && !kept.Adapts(pass, offer) && Lattice.Covers(pass, kept));

        LayoutPass descendants = node is View.Plotted && pass.Mirrors ? pass with { Mirrors = false } : pass;
        return (reusable.Filter(kept => ViewComparison.SameActions(kept.View, node) && kept.View.Equals(node))
            || reusable.Filter(kept => ViewComparison.SameLook(kept.View, node)).Bind(Rebind)).IfNone(() => Build([]));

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
                    (Passage passage, Inking inking) = Typesetting.Composed(pass.Fonts, inner, text,
                        node.Behavior.Interaction.Bind(Option<TextSelection> (part) => part switch {
                            Interaction.Select select => select.Share(text.Content),
                            Interaction.Enter { Selection: var selection } => selection.Bind(static bound => bound.Value),
                            Interaction.Press or Interaction.Choose or Interaction.Drag or Interaction.Navigate or Interaction.Trace or Interaction.Chord or Interaction.Browse => None,
                        }), pass.Format.Culture);
                    Paragraph paragraph = prior.Bind(static held => held.TextNode).Map(static held => held.Typeset.Paragraph)
                        .Filter(held => held.Passage == passage).IfNone(() => new Paragraph(passage));
                    return (LayoutNode)new LayoutNode.Text(text, paragraph.Natural, inking) {
                        Path = path,
                        View = node, Cascade = cascade, Inner = inner, Style = inner.Enclosing, Live = live,
                    };
                },
                None: () => new LayoutNode.Box { Path = path, View = node, Cascade = cascade, Inner = inner, Style = inner.Enclosing, Live = live });
            Option<Lattice> window = node.Case<View.List>().Map(list => Lattice.Of(shell with {
                Frame = prior.Map(static held => held.Frame).IfNone(SKRect.Empty),
                Members = prior.Map(static held => held.Members).IfNone([]),
                Virtual = prior.Filter(held => held.Inner.Equals(inner) && held.View is View.List previous
                    && previous.Axis == list.Axis && previous.Across == list.Across && ReferenceEquals(previous.Rows, list.Rows))
                    .Bind(static held => held.Virtual),
            }, list));
            HashMap<Seq<Key>, LayoutNode> earlier = prior.Map(static held => HashMap<Seq<Key>, LayoutNode>()
                .AddOrUpdateRange(held.Members.Map(static child => (child.Path, child)))).IfNone([]);
            Option<Context.Measurement> scope = node.Case<View.Component>().Map(_ => shell.Room(pass, offer))
                .Map(room => new Context.Measurement(descendants with { Width = room.Width, Height = room.Height }, path,
                    prior.Bind(static held => held.Scope).Map(static held => held.Memory).IfNone(static () => Atom(HashMap<MethodInfo, object>()))));
            LayoutPass nearby = scope.Map(static held => held.Pass).IfNone(descendants);
            Seq<(LayoutNode Layout, int Ordinal)> built = (node switch {
                View.List list => window.Map(held => held.Visible(pass, list)).IfNone([])
                    .Map(held => (held.Key, Element: list.Element(held.Key), held.Index))
                    .Map(held => (Segment: held.Key, View: held.Element with {
                        Style = held.Element.Style
                        with { Role = held.Element.Style.Role | Some(list.Rows) },
                    }, Ordinal: held.Index)),
                View.Overflowing overflowing => CollapsedItems.Members(overflowing),
                View.Component component => Segments(scope.Map(held => held.Drawn(component, new Context(cascade.Theme, inner.Enclosing.Phase, pass.Tier, pass.Format, nearby.Width) {
                    Enclosing = inner,
                    Height = nearby.Height,
                    Layout = pass.Layout,
                    Hovered = pass.Hovered.Filter(hover => hover.StartsWith(path)).Map(hover => hover.Skip(path.Count).Strict()),
                })).ToSeq()),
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
                Scope = scope,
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
                .Add((View.Handle, new View.Layers { Key = View.Handle, Style = StyleRole.Scrollbar }, 1)),
            View.Layers { Views: var views } => Segments(views),
            View.Fitted { First: var first, Others: var others } => Segments(first.Cons(others)),
            View.Opening { Owner: var owner } => Segments([owner]),
            View.Plotted { Views: var views } => Segments(views.Map(static pinned => pinned.View)),
            View.List or View.Overflowing or View.Mark or View.Text or View.Glyph or View.Image or View.Native or View.Component => [],
        };

    private static LayoutNode Measured(LayoutNode layout) {
        float width = (from aspect in layout.Aspect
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

    internal static Seq<(Key Segment, View View, int Ordinal)> Segments(Seq<View> nodes)
        => nodes.Map(static (node, index) => (Segment: node.Key.IfNone(() => new Key.Position((uint)index)), View: node, Ordinal: index));

    // --- [MEASUREMENT]

    internal static float Measure(LayoutNode layout, PhysicalAxis along, float offer, bool minimum = false) {
        float Reach(LayoutNode child) => minimum ? child.MinimumWidth : child.Basis(along, float.PositiveInfinity);
        float Widest(Seq<LayoutNode> children) => children.Map(Reach).Max(0f);

        float content = layout switch {
            { View.Shrinks: true } when minimum => 0f,
            LayoutNode.Text text => minimum ? text.Typeset.Paragraph.MinContent : along.Of(text.Typeset.Size),
            LayoutNode.Box { View: View.Flex stack } box => FlexLines.Extent(box, stack, along, offer, minimum, Reach),
            LayoutNode.Box { View: View.Overflowing overflowing } box => CollapsedItems.Extent(box, overflowing, along, minimum, Reach),
            LayoutNode.Box { View: View.Grid grid } box => Lattice.Of(box, grid).Extent(along),
            LayoutNode.Box { View: View.List list } box => Lattice.Of(box, list).Extent(along),
            LayoutNode.Box { View: View.Fitted fitted } box => ((minimum ? box.Members.Last
                : along == PhysicalAxis.Horizontal || along == fitted.Along.IfNone(PhysicalAxis.Horizontal) ? box.Members.Head : None)
                || box.Children.Head).Map(Reach).IfNone(0f),
            LayoutNode.Box { View: View.Scroll } box => Widest(Scroller.Panes(box)),
            LayoutNode.Box { View: View.Glyph } box => box.Style[LengthProperty.Icon],
            LayoutNode.Box { View: View.Image image } => along.Of(image.Rules.NaturalSize(image.Source.Info.Size)),
            LayoutNode.Box { View: View.Layers or View.Component or View.Opening } box => Widest(box.Children),
            LayoutNode.Box { View: View.Plotted or View.Mark or View.Text or View.Native } => 0f,
        };
        float boxed = 2f * layout.Inset + content;
        return layout.View.Style.Role.IsNone ? boxed : float.Max(layout.Style[LengthProperty.Extent],
            along == PhysicalAxis.Horizontal ? layout.Style.Resolved(LengthProperty.Measure).Fold(boxed, float.Min) : boxed);
    }

    private static float IntrinsicHeight(LayoutNode layout, float width)
        => layout.Aspect.Map(aspect => width / aspect).IfNone(() => Measure(layout, PhysicalAxis.Vertical, width));

    // --- [PLACEMENT]

    internal static LayoutNode Placed(LayoutPass pass, LayoutNode layout, PhysicalAxis along, float start, float extent) {
        SKRect frame = along.Spanned(layout.Frame, start, extent);
        SKSize offer = along == PhysicalAxis.Horizontal ? new SKSize(extent, layout.Offer.Height) : new SKSize(layout.Offer.Width, extent);
        return pass.Adapts && layout.Adapts(pass, offer) ? Redrawn()
            : Reused(layout, pass.Prior).Filter(held => held.Frame.Size == layout.Frame.Size && along.Of(layout.Frame.Size).CompareTo(extent) is 0)
                .Map(_ => layout.Moved(along, start)).IfNone(() => PlacedAxis(pass, layout with { Frame = frame, Offer = offer }, along));

        LayoutNode Redrawn() {
            LayoutNode built = Built(pass, layout.Cascade, layout.Path, layout.View, Some(layout), Some(offer)) with { Frame = frame };
            LayoutNode fitted = built.HasSharedColumns ? Shared(built, pass.SharedColumns) : built;
            return PlacedAxis(pass, along == PhysicalAxis.Vertical ? PlacedAxis(pass, fitted, PhysicalAxis.Horizontal) : fitted, along);
        }
    }

    private static LayoutNode PlacedAxis(LayoutPass pass, LayoutNode framed, PhysicalAxis along) {
        AvailableSpace available = new(pass, framed, along);
        LayoutNode arranged = framed.View switch {
            View.Flex stack => FlexLines.Arranged(available, stack),
            View.Grid grid => framed.Shown(Lattice.Of(framed, grid).Arranged(available)),
            View.List list => Lattice.Arranged(available, list),
            View.Scroll scroll => Scroller.Arranged(available, scroll),
            View.Layers layers => framed.Shown((framed.Members.Take(1).Map(first => Filled(available, first))
                + FlexLines.Across(available, framed.Members.Tail, None, along.Of(layers.Align), available.Band)).Strict()),
            View.Fitted fitted => Chosen(available, fitted),
            View.Overflowing overflowing => CollapsedItems.Arranged(available, overflowing),
            View.Plotted plotted => PlotMargins.Plot(available, plotted),
            View.Component or View.Opening or View.Mark or View.Text or View.Glyph or View.Image or View.Native
                => framed.Shown(framed.Members.Map(member => Filled(available, member)).Strict()),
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

    private static LayoutNode Chosen(AvailableSpace available, View.Fitted fitted)
        => (available.Along == fitted.Along.IfNone(PhysicalAxis.Horizontal), available.Along == PhysicalAxis.Horizontal) switch {
            (true, var horizontal) => (available.Layout.Members.Find(candidate =>
                (horizontal && candidate.Sized(available.Along).Stretches ? candidate.MinimumWidth : candidate.Basis(available.Along, float.PositiveInfinity))
                    <= available.FittingSpace) || available.Layout.Members.Last)
                .Map(chosen => available.Layout with { Children = [Filled(available, chosen)] })
                .IfNone(available.Layout),
            (false, true) => available.Layout.Shown(available.Layout.Members.Map(member => Filled(available, member)).Strict()),
            (false, false) => available.Layout with { Children = available.Layout.Children.Map(child => Filled(available, child)).Strict() },
        };

    internal static LayoutNode Filled(AvailableSpace available, LayoutNode child) => Placed(available.Pass, child, available.Along, available.Start, available.Space);

    internal static LayoutNode Aligned(AvailableSpace available, LayoutNode child, float start, float space, float align) {
        float extent = child.Occupied(available.Along, space);
        return Placed(available.Pass, child, available.Along, available.Flowed(start + (space - extent) * align, extent), extent);
    }

    // --- [PINS]

    internal static Seq<LayoutNode> Pins(AvailableSpace available, SKRect box, Seq<(LayoutNode Member, Pinned Pin)> pinned, Func<Vector2, SKPoint> at)
        => pinned.Map(held => available.Along == PhysicalAxis.Horizontal ? held.Member : Anchored(available, box, held.Member, held.Pin, at)).Strict();

    private static LayoutNode Anchored(AvailableSpace available, SKRect box, LayoutNode member, Pinned pin, Func<Vector2, SKPoint> at) {
        SKPoint point = at(pin.At);
        Option<SKRect> covered = member switch {
            _ when pin.Covers => Some(box),
            LayoutNode.Box { View: View.Mark } => Some(box),
            LayoutNode.Box or LayoutNode.Text => pin.Span.Map(span => at(pin.At + span)).Map(end => new SKRect(point.X, point.Y, end.X, end.Y).Standardized),
        };
        return toSeq(PhysicalAxis.Items).Fold(member, (held, axis) => covered
            .Map(area => Placed(available.Pass, held, axis, axis.Of(area.Location), axis.Of(area.Size)))
            .IfNone(() => {
                float extent = held.Occupied(axis, axis.Of(box.Size));
                return Placed(available.Pass, held, axis, held.Sized(axis).Stretches ? axis.Of(box.Location) : axis.Of(point) - axis.Of(pin.Align) * extent, extent);
            }));
    }
}
