using System.Numerics;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Editing;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Input;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Parts;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;
using Rasm.Skia.Typography;
using SkiaSharp;

namespace Rasm.Skia.Controls.Collections;

// --- [MODELS] --------------------------------------------------------------------------

public closed record FrameComposition {
    public sealed record Filmstrip : FrameComposition;

    public sealed record Slices : FrameComposition {
        public Fraction HoveredShare { get; init; } = new(0.55f);
        public Option<Fraction> ChosenShare { get; init; }
        public Option<SKSize> SourceSize { get; init; }
    }

    public sealed record Wipe(Bound<Fraction> Position) : FrameComposition {
        public PhysicalAxis Along { get; init; } = PhysicalAxis.Horizontal;
    }

    public sealed record Difference : FrameComposition {
        internal static Look Overlay { get; } = Look.Styled(new(), ViewStyle.Unpainted with { Blend = SKBlender.CreateBlendMode(SKBlendMode.Difference) });

        public Option<ColorRamp> Scale { get; init; }
    }
}

public sealed partial record CollectionView<T> where T : notnull {
    private static readonly Key s_cancel = new Key.Named(nameof(Act.Cancel));

    // --- [FRAMES]

    private View Frames(Projection projection, Context context, Arrangement.Frames frames) {
        SolvedTheme theme = context.Theme;
        Seq<(OutlineRow<CollectionItem> Row, float Weight)> weighted = projection.Rows
            .Map(row => (Row: row, Weight: Weight.Map(weight => weight(row.Item.Item)).IfNone(1f)))
            .Filter(static item => item.Weight is > 0f and < float.PositiveInfinity).Strict();
        Projection shown = Weight.IsNone ? projection : new(weighted.Map(static item => item.Row).Strict(), projection.Selected);
        Part.Choose choose = Chooser(shown);
        int count = shown.Keys.Count;
        Option<int> lead = Selection.Of(Chosen).Lead.Bind(shown.ByKey.Find).Map(static entry => entry.Index);
        Option<int> over = Disabled ? None
            : (Hover || context.Hovered.Bind(path => path.Find(shown.ByKey.ContainsKey))).Bind(shown.ByKey.Find).Map(static entry => entry.Index);
        float width = BoxSizing.Width.Based(context.Width, context.Width, theme);
        return frames.Compact.Match(
            Some: compact => context.Width < theme.Points(compact.BelowWidth)
                ? Compose(compact.Compact)
                : new Fitted(Compose(frames) with { BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Content with { Limits = new Limits(compact.BelowHeight, None) }) },
                    Compose(compact.Compact)) { Along = PhysicalAxis.Vertical },
            None: () => Compose(frames));

        View Compose(Arrangement.Frames film) {
            SKSize Size(float units, float minimum = 1f) {
                float available = float.Max(minimum, width);
                return new(available, float.Max(1f, film.Height.Based(theme.Control * units, available, theme)));
            }

            return Composition switch {
                FrameComposition.Wipe wipe when count >= 2 => Wiped(film, wipe, shown.Rows[0], shown.Rows[1], Size(6f), context),
                FrameComposition.Difference difference when count >= 2 => Difference(film, difference, shown.Rows[0], shown.Rows[1], Size(6f), context),
                FrameComposition.Slices slices when count > 0 => Strip(film, Size(4f), slices),
                FrameComposition.Filmstrip or FrameComposition.Slices or FrameComposition.Wipe or FrameComposition.Difference => Strip(film, Size(1f, 0f), None),
            };
        }

        View Strip(Arrangement.Frames film, SKSize size, Option<FrameComposition.Slices> slices) {
            bool mirrored = context.Format.Culture.TextInfo.IsRightToLeft;
            bool square = film.Height.Definite(theme).Exists(static height => height is 0f);
            Option<View> addition = Addition(context.Format.Culture).Filter(_ => slices.IsNone).Map(add => add with {
                BoxSizing = FixedSize(new SKSize(size.Height, size.Height)),
            });
            (float spacing, Seq<float> settled, SKSize footprint) = slices.Match(
                Some: slice => {
                    float gap = float.Min(film.Spacing.Map(theme.Points).IfNone(1f), size.Width / count);
                    float available = Layouts.WithoutGaps(size.Width, gap, count);
                    float floor = float.Min(1f / count, film.Rest.Limits.Solved(theme).Least / available);
                    float limit = 1f - (count - 1) * floor;
                    Option<int> anchor = lead.Filter(_ => count > 1 && slice.ChosenShare.IsSome);
                    float held = anchor.Map(_ => float.Clamp(slice.ChosenShare.IfNone(Fraction.Half), floor, float.Max(floor, limit))).IfNone(0f);
                    Option<int> hover = over.Filter(index => anchor != Some(index));
                    int remaining = count - (anchor.IsSome ? 1 : 0);
                    float baseline = (1f - held) / remaining;
                    float focus = hover.Map(_ => float.Clamp(slice.HoveredShare, baseline, float.Max(baseline, 1f - held - (remaining - 1) * floor))).IfNone(0f);
                    int others = remaining - (hover.IsSome ? 1 : 0);
                    float rest = others is 0 ? 0f : (1f - held - focus) / others;
                    return (gap, shown.Keys.Map((_, index) => available * (anchor == Some(index) ? held : hover == Some(index) ? focus : rest)).Strict(),
                        slice.SourceSize.IfNone(new SKSize(available, size.Height)));
                },
                None: () => Filmstrip(film, size, theme, weighted.Map(static item => item.Weight), lead, over, addition.IsSome));
            TrackPartition target = TrackPartition.FromWidths(settled);
            (TrackPartition sampled, Option<double> points) = SamplePartition(target, shown.Keys, None, theme);
            Seq<(float Start, float End)> spans = sampled.Spans.Strict();
            float naturalExtent = Layouts.Summed(settled, 0f);
            float extent = points.Map(float.CreateSaturating).IfNone(naturalExtent);
            Seq<float> widths = sampled == target && extent.CompareTo(naturalExtent) is 0
                ? settled : spans.Map(span => (span.End - span.Start) * extent).Strict();
            (Seq<OutlineRow<CollectionItem>> tracked, Seq<float> lengths) = mirrored ? (shown.Rows.Rev(), widths.Rev()) : (shown.Rows, widths);
            Seq<Key> tiles = shown.Keys + addition.Map(static _ => s_added).ToSeq();
            float height = square ? widths.Max(addition.Map(_ => size.Height).IfNone(0f)) : size.Height;
            float total = Layouts.Summed(tiles.Map(Extent), spacing);
            return FrameSurface(choose.Drawn(member => new List(PhysicalAxis.Horizontal, tiles, key => shown.ByKey.Find(key)
                .Map(tile => member(Tile(tile.Row, tile.Index, widths[tile.Index]), key)).IfNone(() => addition.IfNone(Empty))) {
                BoxSizing = FixedSize(slices.IsSome ? size : new SKSize(total, height)),
                ExactExtent = Some(Extent),
                Style = Look.Styled(StyleRole.Flex, ViewStyle.Unpainted with {
                    Lengths = [(StyleLength.Gap, new Metric.Points(spacing)), (StyleLength.Inset, new Metric.Points(0f))],
                }),
            }) with { Spoken = CollectionSpeech(choose, AccessRole.List, PhysicalAxis.Horizontal) },
                TrackFor(tracked, lengths, spacing, PhysicalAxis.Horizontal), square ? Sizing.Content : film.Height, Transfers(choose), context, PhysicalAxis.Horizontal);

            float Extent(Key key) => shown.ByKey.Find(key).Map(tile => widths[tile.Index]).IfNone(size.Height);

            View Tile(OutlineRow<CollectionItem> row, int index, float length) {
                bool active = lead == Some(index);
                bool hovered = over == Some(index);
                (float start, float end) = spans[index];
                bool caption = film.CaptionMin.ForAll(minimum => length >= theme.Points(minimum)
                    && (slices.IsSome || active || hovered || Weight.IsSome));
                Option<Look> overlay = film.CaptionMin.Map(_ => new Look(StyleRole.OverlayCaption) {
                    Opacity = caption ? Fraction.MaxValue : Fraction.MinValue,
                    Rules = theme.Motion == MotionLevel.None
                        ? StyleSheet.Empty
                        : new([(StyleRole.OverlayCaption, new ViewStyle { Transition = theme.Timing.Fade })]),
                });
                Look style = Look.Styled(StyleRole.Card, new ViewStyle {
                    Within = caption ? [] : [(StyleRole.OverlayCaption, new ViewStyle { Opacity = Fraction.MinValue })],
                    Lengths = [(StyleLength.Inset, new Metric.Points(0f))],
                }) with {
                    States = Marks(row.Item.Face)
                        .Union(slices.IsSome && hovered ? [StyleState.Hovered] : [])
                        .Union(Disabled ? [StyleState.Disabled] : []),
                };
                BoxSizing tile = FixedSize(new SKSize(length, square ? length : size.Height)) with { Aspect = square ? Some(Factor.Unit) : None };
                return Carded(shown, row, index, tile, style, film, overlay, square ? new SKSize(length, length) : footprint, film.Footprint,
                    slices.Map(_ => Registered(row, mirrored ? (1f - end, 1f - start) : (start, end), footprint, film.Footprint, PhysicalAxis.Horizontal)));
            }
        }
    }

    private (TrackPartition Partition, Option<double> PointExtent) SamplePartition(TrackPartition target, Seq<Key> keys, Option<Key> scope, SolvedTheme theme)
        => theme.Motion == MotionLevel.None
            ? (target, None)
            : (from motion in Motion
               where motion.Value.Count == target.Count && (!motion.Keys.IsEmpty ? motion.Keys == keys
                   : scope == Some(motion.Target) || Key == Some(motion.Target) || Items.Key == motion.Target || keys.Exists(key => key == motion.Target)
                       || (motion.Target is Key.Path path && path.Segments == keys))
               select Clock.Map(motion.Sample).Map(static sample => (sample.Value, sample.PointExtent)).IfNone((motion.Value, motion.PointExtent)))
                .IfNone((target, None));

    private (float Spacing, Seq<float> Widths, SKSize Footprint) Filmstrip(Arrangement.Frames film, SKSize size, SolvedTheme theme,
        Seq<float> weights, Option<int> lead, Option<int> over, bool adding) {
        int count = weights.Count;
        float rest = float.Max(1f, film.Rest.Based(size.Height, size.Width, theme));
        float least = float.Max(1f, film.Rest.Limits.Solved(theme).Least);
        float selected = film.Chosen.Map(theme.Points).IfNone(float.Max(rest, size.Height * (float)Aspect));
        float hoveredWidth = rest + float.Max(0f, film.Hovered.Map(theme.Points).IfNone((selected - rest) * (float)Fraction.Half));
        float magnifiedWidth = film.Magnified.Map(theme.Points).IfNone(() => film.Hovered.Map(delta => rest + float.Max(0f, theme.Points(delta))).IfNone(rest));
        Seq<float> neighbors = film.Neighbours.Map(theme.Points).Strict();
        float gap = film.Spacing.Map(theme.Points).IfNone(() => theme.Points(Gap.Cell));
        bool dense = Weight.IsNone && film.Widths != FramePolicy.Preserved && least < rest &&
            count * rest + (lead.IsSome ? float.Max(0f, selected - rest) : 0f) > Layouts.WithoutGaps(size.Width, gap, count);
        float spacing = dense ? film.DenseGap.Map(theme.Points).IfNone(gap) : gap;
        float room = float.Max(0f, Layouts.WithoutGaps(size.Width, spacing, count) - (adding ? size.Height + spacing : 0f));
        double totalWeight = weights.Sum(static weight => (double)weight);
        float Clamped(float width) => float.Clamp(width, least, float.Max(rest, least));
        int siblings = count - (lead.IsSome ? 1 : 0);
        float selectedWidth = dense && film.Widths != FramePolicy.PinnedChosen && lead.IsSome
            ? float.Clamp(room - siblings * least, least, float.Max(least, selected)) : selected;
        float reserve = lead.IsSome ? selectedWidth : 0f;
        float basis = Clamped((room - reserve) / int.Max(1, siblings));
        int? hovered = over.ToNullable();
        Seq<Option<float>> fixedWidths = weights.Map((weight, index) => (Weight.IsSome, lead == Some(index), dense, hovered) switch {
            (true, _, _, _) => Some((float)(room * (weight / totalWeight))),
            (false, true, _, _) => Some(selectedWidth),
            (false, false, false, int at) when at == index => Some(hoveredWidth),
            (false, false, false, _) => Some(rest),
            (false, false, true, int at) when at == index => Some(float.Max(basis, magnifiedWidth)),
            (false, false, true, int at) => neighbors.At(int.Abs(index - at) - 1).Map(neighbor => float.Max(basis, neighbor)),
            (false, false, true, null) => None,
        }).Strict();

        (int elastic, float fixedTotal) = fixedWidths.Fold((Elastic: 0, Fixed: 0f), static (totals, width) =>
            (totals.Elastic + (width.IsNone ? 1 : 0), totals.Fixed + width.IfNone(0f)));
        float normal = elastic is 0 ? rest : Clamped((room - fixedTotal) / elastic);
        float excess = fixedTotal - reserve - (siblings - elastic) * least;
        float reduction = dense && excess > 0f ? float.Clamp((room - reserve - siblings * least) / excess, 0f, 1f) : 1f;
        float Reduced(float width) => float.Lerp(least, float.Max(least, width), reduction);
        Seq<float> widths = fixedWidths.Map((width, index) => Weight.IsSome ? width.IfNone(0f) : float.Max(least,
            (dense && lead != Some(index) ? width.Map(Reduced) : width).IfNone(normal))).Strict();
        float declared = float.Max(float.Max(selected, hoveredWidth), float.Max(magnifiedWidth, neighbors.Max(rest)));
        float envelope = float.Max(widths.Max(0f), float.Min(size.Width, declared));
        return (spacing, widths, new SKSize(envelope, size.Height));
    }

    private View Wiped(Arrangement.Frames film, FrameComposition.Wipe wipe, OutlineRow<CollectionItem> before,
        OutlineRow<CollectionItem> after, SKSize size, Context context) {
        PhysicalAxis along = wipe.Along;
        TrackPartition partition = SamplePartition(TrackPartition.FromEdges([0f, wipe.Position.Value.IfNone(Fraction.Half), 1f]),
            [before.Key, after.Key], Some(wipe.Position.Key), context.Theme).Partition;
        Fraction split = Fraction.Clamped(partition.Edges[1]);
        PlotPlane.Track plane = new(along, along.Map(horizontal: ImageView.Normalized.X, vertical: ImageView.Normalized.Y));
        View Layer(OutlineRow<CollectionItem> row, float start, float end) {
            Sizing length = new Sizing.Fixed(new Metric.Points(along.Of(size) * (end - start)));
            return Registered(row, (start, end), size, film.Footprint, along) with {
                Key = row.Key,
                BoxSizing = along.Map(horizontal: new BoxSizing(length, Sizing.Fill), vertical: new BoxSizing(Sizing.Fill, length)),
            };
        }

        View curtain = new Flex(along, Layer(before, 0f, split), Layer(after, split, 1f)) {
            Style = Look.Styled(StyleRole.Flex, ViewStyle.Unpainted with { Lengths = [(StyleLength.Gap, new Metric.Points(0f))] }),
        }.Grown();
        View needle = new Mark(new Figure.Path([along.With(Vector2.Zero, split), along.With(Vector2.One, split)])) { Style = new(StyleRole.Needle) };
        Grips<Fraction> grip = Grips.Fixed(Lens<Fraction, Vector2>.New(
            at => along.With(UnitPoint.Center.Vector, at), to => _ => Fraction.Clamped(along.Of(to)))) with {
            Assigned = Some<Func<Fraction, Key, double, Option<Fraction>>>(static (_, _, value) => Fraction.Clamped((float)value)),
        };
        View divider = new Part.Drag<Fraction>(wipe.Position with { Value = split, Settable = !Disabled && wipe.Position.Settable }, grip) {
            Ground = CursorShape.Resizing(along),
        }.Drawn(plane, needle).Grown();
        View captions = new Flex(along, Overlay(before.Item.Face.Name), new Layers().Stretched(along), Overlay(after.Item.Face.Name)) {
            Align = along.Map(horizontal: UnitPoint.Bottom, vertical: UnitPoint.Leading),
        }.Grown();
        View stage = new Plotted(plane, Seq(curtain, divider, captions).Map(layer => new Pinned(plane.Center, layer))).Grown();
        return Compared(new Layers(stage), AccessRole.Group, context.Format.Culture.TextInfo.Listed([before.Item.Face.Name, after.Item.Face.Name]),
            [before, after], size, partition, film.Height, context, along);
    }

    private View Difference(Arrangement.Frames film, FrameComposition.Difference difference, OutlineRow<CollectionItem> before,
        OutlineRow<CollectionItem> after, SKSize size, Context context) {
        View first = Registered(before, (0f, 1f), size, film.Footprint, PhysicalAxis.Horizontal);
        View second = Registered(after, (0f, 1f), size, film.Footprint, PhysicalAxis.Horizontal, difference.Scale);
        View blended = new Layers(second) { Style = FrameComposition.Difference.Overlay }.Grown();
        View caption = new Flex(PhysicalAxis.Horizontal, Overlay($"{before.Item.Face.Name} \u2212 {after.Item.Face.Name}")) { Align = UnitPoint.BottomLeading }.Grown();
        return Compared(new Layers(first, blended, caption), AccessRole.Image, $"{before.Item.Face.Name} - {after.Item.Face.Name}",
            [before, after], size, TrackPartition.Equal(2), film.Height, context, PhysicalAxis.Horizontal);
    }

    private static Text Overlay(string label) => new(label) { Role = TypeRole.Label, MaxLines = 1, Style = new(StyleRole.OverlayCaption) };

    private static BoxSizing FixedSize(SKSize size) => new(new Sizing.Fixed(new Metric.Points(size.Width)), new Sizing.Fixed(new Metric.Points(size.Height)));

    private View Compared(Layers stage, AccessRole role, string label, Seq<OutlineRow<CollectionItem>> rows, SKSize size,
        TrackPartition spans, Sizing height, Context context, PhysicalAxis along)
        => FrameSurface(stage with {
            BoxSizing = FixedSize(size),
            Style = new(StyleRole.Card) { States = Disabled ? [StyleState.Disabled] : [] },
            Spoken = Accessible.Derived with { Role = role, Label = label, Orientation = along },
        }, TrackFor(rows, spans.Widths.Map(width => along.Of(size) * width), 0f, along), height, Behavior.None, context, along);

    private View Registered(OutlineRow<CollectionItem> row, (float Start, float End) span, SKSize size, FootprintPolicy policy,
        PhysicalAxis along, Option<ColorRamp> scale = default) {
        T item = row.Item.Item;
        Item<T> face = row.Item.Face;
        Option<SKRect> bounds = RegisteredBounds.Map(read => read(item));
        return face.Picture.Filter(_ => span.End > span.Start).Map(picture => {
            bool drawn = picture is ItemPicture.Drawn;
            ImageRegistration registration = Registration.Map(register => register(item)).IfNone(() => drawn
                ? bounds.Filter(static rect => ImageRegistration.Unit.Contains(rect) && ImageRules.FinitePositive(rect.Size))
                    .Map(window => ImageRegistration.Whole with { Window = window }).IfNone(ImageRegistration.Whole)
                : ImageRegistration.Whole);
            ImageRules rules = new() { Fit = ImageFit.Cover, Scale = scale, Footprint = size, FootprintPolicy = policy, Source = drawn ? None : bounds };
            return span is (0f, 1f) ? registration.Place(picture, Pictures, rules).Grown()
                : registration.Slice(along, span.Start, span.End).Map(window => window.Place(picture, Pictures, rules).Grown())
                    .IfNone(() => ImageRegistration.Whole.Slice(along, span.Start, span.End)
                        .Map(window => window.Place(registration.Place(picture, Pictures, rules).Grown(), size).Grown()).IfNone(Empty));
        }).IfNone(static () => new Layers { Style = new(StyleRole.Well) }.Grown());
    }

    private Option<View> TrackFor(Seq<OutlineRow<CollectionItem>> shown, Seq<float> widths, float spacing, PhysicalAxis along)
        => Track.Filter(_ => !shown.IsEmpty).Map<View>(draw => {
            Ruler ruler = Ruler.Of(widths, spacing);
            Seq<(T Item, float Start, float End)> spans = shown.Map((row, index) => {
                (float start, float extent) = ruler.At(index);
                return (row.Item.Item, start, start + extent);
            }).Strict();
            Sizing length = new Sizing.Fixed(new Metric.Points(ruler.Total));
            return new Layers(draw(spans).Stretched(along)) {
                BoxSizing = along.Map(horizontal: new BoxSizing(length, Sizing.Content), vertical: new BoxSizing(Sizing.Content, length)),
            };
        });

    private View FrameSurface(View primary, Option<View> track, Sizing height, Behavior transfers, Context context, PhysicalAxis along) {
        View content = track.Map<View>(beside => new Flex(along.Cross, primary, beside) {
            Style = Look.Styled(StyleRole.Flex, new ViewStyle { Lengths = [(StyleLength.Gap, new Metric.Points(0f))] }),
        }).IfNone(primary);
        View scrolled = new Scroll(PhysicalAxis.Horizontal, content) {
            BoxSizing = new BoxSizing(Sizing.Fill, track.IsSome ? Sizing.Content : height),
            Behavior = transfers,
        };
        return Cancelled.Filter(_ => !Disabled).Map<View>(cancel => new Flex(PhysicalAxis.Horizontal, scrolled, Form.Dismiss(cancel) with {
            Key = s_cancel,
            Spoken = Accessible.Derived with {
                Role = AccessRole.Button,
                Label = Messages.Of(typeof(View).Assembly).Write(context.Format.Culture, nameof(Act.Cancel)),
                Shortcut = new Shortcut.Pressed(ConsoleKey.Escape) { Modifiers = KeyModifiers.None },
            },
        }) {
            Align = UnitPoint.Center,
            BoxSizing = scrolled.BoxSizing,
        }).IfNone(scrolled);
    }
}
