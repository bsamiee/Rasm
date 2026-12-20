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
using SkiaSharp;

namespace Rasm.Skia.Controls.Collections;

// --- [MODELS] --------------------------------------------------------------------------

public closed record FrameComposition {
    public sealed record Filmstrip : FrameComposition;

    public sealed record Slices : FrameComposition {
        public Fraction HoveredShare { get; init; } = new(0.55f);
        public Option<SKSize> SourceSize { get; init; }
    }

    public sealed record Wipe(Bound<Fraction> Position) : FrameComposition {
        public PhysicalAxis Along { get; init; } = PhysicalAxis.Horizontal;
    }

    public sealed record Difference : FrameComposition {
        private static readonly StyleRole s_layer = new();

        internal static Look Overlay { get; } = new(s_layer) {
            Rules = new([(s_layer, ViewStyle.Unpainted with { Blend = SKBlender.CreateBlendMode(SKBlendMode.Difference) })]),
        };

        public Option<ColorRamp> Scale { get; init; }
    }
}

public sealed partial record CollectionView<T> where T : notnull {
    private static readonly Key s_cancel = new Key.Named(nameof(Act.Cancel));

    // --- [FRAMES]

    private View Frames(Seq<OutlineRow<(T Item, Item<T> Face)>> rows, Context context, Arrangement.Frames frames) {
        SolvedTheme theme = context.Theme;
        Seq<(OutlineRow<(T Item, Item<T> Face)> Row, float Weight)> weighted = rows
            .Map(row => (Row: row, Weight: Weight.Map(weight => weight(row.Item.Item)).IfNone(1f)))
            .Filter(static item => item.Weight is > 0f and < float.PositiveInfinity).Strict();
        Projection shown = new(weighted.Map(static item => item.Row).Strict());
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
            bool preserve = film.PreserveWidths && Weight.IsNone;
            bool square = film.Height.Definite(theme).Exists(static height => height is 0f);
            Option<View> addition = Addition.Filter(_ => slices.IsNone).Map(add => preserve ? add with {
                BoxSizing = FixedSize(new SKSize(size.Height, size.Height)),
            } : add);
            (float spacing, float extent, TrackPartition partition, SKSize footprint) = slices.Match(
                Some: slice => {
                    float gap = film.Spacing.Map(theme.Points).IfNone(1f);
                    float limit = 1f - (count - 1) * float.Min(0.08f, (float)Fraction.Half / count);
                    TrackPartition target = over.Map(index => TrackPartition.Focused(count, index, Fraction.Clamped(float.Clamp(slice.HoveredShare, 1f / count, limit))))
                        .IfNone(() => TrackPartition.Equal(count));
                    float available = float.Max(1f, Layouts.WithoutGaps(size.Width, gap, count));
                    return (gap, available, target, slice.SourceSize.IfNone(new SKSize(available, size.Height)));
                },
                None: () => Filmstrip(film, size, theme, weighted.Map(static item => item.Weight), lead, over, addition.IsSome));
            TrackPartition sampled = SamplePartition(partition, theme);
            Seq<(float Start, float End)> spans = extent <= 0f ? []
                : (slices.IsSome ? sampled.PixelSpans(0f, extent) : sampled.Spans).Strict();
            Seq<float> widths = spans.Map(span => float.Max(1f, (span.End - span.Start) * extent)).Strict();
            Look band = new(StyleRole.Flex) {
                Rules = new([(StyleRole.Flex, ViewStyle.Unpainted with {
                    Lengths = preserve || slices.IsSome
                        ? [(StyleLength.Gap, new Metric.Points(spacing)), (StyleLength.Inset, new Metric.Points(0f))]
                        : [(StyleLength.Gap, new Metric.Points(spacing))],
                })]),
            };
            BoxSizing sizing = slices.IsSome ? FixedSize(size)
                : new BoxSizing(new Sizing.Fixed(new Metric.Points(Layouts.Summed(widths + addition.Map(_ => size.Height).ToSeq(), spacing))), Sizing.Content);
            return choose.Drawn(member => FrameSurface(new Flex(PhysicalAxis.Horizontal, shown.Rows.Map((row, index) =>
                member(Tile(row, index, widths[index]), row.Key)) + addition.ToSeq()) {
                BoxSizing = sizing,
                Style = band,
            }, TrackFor(shown.Rows, widths, spacing), square ? Sizing.Content : film.Height, Transfers(choose), context));

            View Tile(OutlineRow<(T Item, Item<T> Face)> row, int index, float length) {
                bool active = lead == Some(index);
                bool hovered = over == Some(index);
                bool caption = film.CaptionMin.ForAll(minimum => (slices.IsSome || preserve ? length >= theme.Points(minimum) : length > theme.Points(minimum))
                    && (slices.IsSome || active || hovered || Weight.IsSome));
                Option<Look> overlay = film.CaptionMin.Map(_ => new Look(StyleRole.OverlayCaption) {
                    Opacity = caption ? Fraction.MaxValue : Fraction.MinValue,
                    Rules = theme.Motion == MotionLevel.None
                        ? StyleSheet.Empty
                        : new([(StyleRole.OverlayCaption, new ViewStyle { Transition = theme.Timing.Fade })]),
                });
                Look style = new(StyleRole.Card) {
                    Rules = new([(StyleRole.Card, new ViewStyle {
                        Within = caption ? [] : [(StyleRole.OverlayCaption, new ViewStyle { Opacity = Fraction.MinValue })],
                        Lengths = [(StyleLength.Inset, new Metric.Points(0f))],
                    })]),
                    States = Marks(row.Item.Face)
                        .Union(slices.IsSome && active ? [StyleState.Chosen] : [])
                        .Union(slices.IsSome && hovered ? [StyleState.Hovered] : [])
                        .Union(Disabled ? [StyleState.Disabled] : []),
                };
                BoxSizing tile = FixedSize(new SKSize(length, square ? length : size.Height)) with { Aspect = square ? Some(Factor.Unit) : None };
                return Carded(row, index, tile, style, film, overlay, square ? new SKSize(length, length) : footprint, film.Footprint,
                    slices.Map(_ => Registered(row, spans[index], footprint, film.Footprint, PhysicalAxis.Horizontal)));
            }
        }
    }

    private TrackPartition SamplePartition(TrackPartition target, SolvedTheme theme)
        => theme.Motion == MotionLevel.None
            ? target
            : (from motion in Motion
               where motion.Value.Count == target.Count
               let sample = motion.Sample(Clock.IfNone(NodaTime.Duration.Zero))
               select sample.Value).IfNone(target);

    private (float Spacing, float Extent, TrackPartition Partition, SKSize Footprint) Filmstrip(Arrangement.Frames film, SKSize size, SolvedTheme theme,
        Seq<float> weights, Option<int> lead, Option<int> over, bool adding) {
        int count = weights.Count;
        float rest = float.Max(1f, film.Rest.Based(size.Height, size.Width, theme));
        float least = float.Max(1f, film.Rest.Limits.Solved(theme).Least);
        float selected = film.Chosen.Map(theme.Points).IfNone(float.Max(rest, size.Height * (float)Aspect));
        float hoveredWidth = rest + float.Max(0f, film.Hovered.Map(theme.Points).IfNone((selected - rest) * (float)Fraction.Half));
        float magnifiedWidth = film.Magnified.Map(theme.Points).IfNone(rest);
        Seq<float> neighbors = film.Neighbours.Map(theme.Points).Strict();
        float gap = film.Spacing.Map(theme.Points).IfNone(() => theme.Points(Gap.Cell));
        bool dense = Weight.IsNone && !film.PreserveWidths && least < rest &&
            count * rest + (lead.IsSome ? float.Max(0f, selected - rest) : 0f) > Layouts.WithoutGaps(size.Width, gap, count);
        float spacing = dense ? film.DenseGap.Map(theme.Points).IfNone(gap) : gap;
        float room = float.Max(0f, Layouts.WithoutGaps(size.Width, spacing, count) - (adding ? size.Height + spacing : 0f));
        double totalWeight = weights.Sum(static weight => (double)weight);
        float Clamped(float width) => float.Clamp(width, least, float.Max(rest, least));
        int siblings = count - (lead.IsSome ? 1 : 0);
        float selectedWidth = dense && lead.IsSome ? float.Clamp(room - siblings * least, least, float.Max(least, selected)) : selected;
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
        Seq<float> widths = fixedWidths.Map((width, index) => float.Max(least,
            dense && lead != Some(index) ? width.Map(Reduced).IfNone(normal) : width.IfNone(normal))).Strict();
        float declared = float.Max(float.Max(selected, hoveredWidth), float.Max(magnifiedWidth, neighbors.Max(rest)));
        float envelope = float.Max(widths.Max(0f), float.Min(size.Width, declared));
        return (spacing, Layouts.Summed(widths, 0f), TrackPartition.FromWidths(widths), new SKSize(envelope, size.Height));
    }

    private View Wiped(Arrangement.Frames film, FrameComposition.Wipe wipe, OutlineRow<(T Item, Item<T> Face)> before,
        OutlineRow<(T Item, Item<T> Face)> after, SKSize size, Context context) {
        PhysicalAxis along = wipe.Along;
        TrackPartition partition = SamplePartition(TrackPartition.FromEdges([0f, wipe.Position.Value.IfNone(Fraction.Half), 1f]), context.Theme);
        float split = partition.Edges[1];
        View Layer(OutlineRow<(T Item, Item<T> Face)> row, float start, float end) {
            Sizing length = new Sizing.Fixed(new Metric.Points(along.Of(size) * (end - start)));
            return Registered(row, (start, end), size, film.Footprint, along) with {
                Key = row.Key,
                BoxSizing = along.Map(horizontal: new BoxSizing(length, Sizing.Fill), vertical: new BoxSizing(Sizing.Fill, length)),
            };
        }

        View curtain = new Flex(along, Layer(before, 0f, split), Layer(after, split, 1f)) {
            Style = new(StyleRole.Flex) {
                Rules = new([(StyleRole.Flex, ViewStyle.Unpainted with { Lengths = [(StyleLength.Gap, new Metric.Points(0f))] })]),
            },
        }.Grown();
        View needle = new Mark(new Figure.Path([along.With(Vector2.Zero, split), along.With(Vector2.One, split)])) { Style = new(StyleRole.Needle) };
        Grips<Fraction> grip = Grips.Fixed(Lens<Fraction, Vector2>.New(
            at => along.With(UnitPoint.Center.Vector, at), to => _ => Fraction.Clamped(along.Of(to))));
        View divider = new Part.Drag<Fraction>(Disabled ? wipe.Position with { Settable = false } : wipe.Position, grip) {
            Ground = CursorShape.Resizing(along),
        }.Drawn(ImageView.Normalized, needle).Grown();
        View captions = new Flex(PhysicalAxis.Horizontal, Overlay(before.Item.Face.Name), new Layers().Stretched(PhysicalAxis.Horizontal), Overlay(after.Item.Face.Name)) {
            Align = UnitPoint.Bottom,
        }.Grown();
        return Compared(new Layers(curtain, divider, captions), AccessRole.Group, $"{before.Item.Face.Name} / {after.Item.Face.Name}",
            [before, after], size, split, film.Height, context);
    }

    private View Difference(Arrangement.Frames film, FrameComposition.Difference difference, OutlineRow<(T Item, Item<T> Face)> before,
        OutlineRow<(T Item, Item<T> Face)> after, SKSize size, Context context) {
        View first = Registered(before, (0f, 1f), size, film.Footprint, PhysicalAxis.Horizontal);
        View second = Registered(after, (0f, 1f), size, film.Footprint, PhysicalAxis.Horizontal, difference.Scale);
        View blended = new Layers(second) { Style = FrameComposition.Difference.Overlay }.Grown();
        View caption = new Flex(PhysicalAxis.Horizontal, Overlay($"{before.Item.Face.Name} \u2212 {after.Item.Face.Name}")) { Align = UnitPoint.BottomLeading }.Grown();
        return Compared(new Layers(first, blended, caption), AccessRole.Image, $"{before.Item.Face.Name} - {after.Item.Face.Name}",
            [before, after], size, Fraction.Half, film.Height, context);
    }

    private static Text Overlay(string label) => new(label) { Role = TypeRole.Label, MaxLines = 1, Style = new(StyleRole.OverlayCaption) };

    private static BoxSizing FixedSize(SKSize size) => new(new Sizing.Fixed(new Metric.Points(size.Width)), new Sizing.Fixed(new Metric.Points(size.Height)));

    private View Compared(Layers stage, AccessRole role, string label, Seq<OutlineRow<(T Item, Item<T> Face)>> rows, SKSize size, float split, Sizing height, Context context)
        => FrameSurface(stage with {
            BoxSizing = FixedSize(size),
            Style = new(StyleRole.Card) { States = Disabled ? [StyleState.Disabled] : [] },
            Spoken = Accessible.Derived with { Role = role, Label = label },
        }, TrackFor(rows, [size.Width * split, size.Width * (1f - split)], 0f), height, Behavior.None, context);

    private View Registered(OutlineRow<(T Item, Item<T> Face)> row, (float Start, float End) span, SKSize size, FootprintPolicy policy,
        PhysicalAxis along, Option<ColorRamp> scale = default) {
        (T item, Item<T> face) = row.Item;
        SKRect Crop(SKRect bounds) {
            float start = along.Of(bounds.Location);
            float end = along.End(bounds);
            float low = float.Lerp(start, end, span.Start);
            return along.Spanned(bounds, low, float.Lerp(start, end, span.End) - low);
        }

        View Projected(ItemPicture picture) {
            View shown = LivePicture.Pictured(picture, Pictures, size, policy, scale);
            SKRect region = along.Spanned(SKRect.Create(1f, 1f), span.Start, span.End - span.Start);
            return ImageView.Projected(shown.Grown(), region).Map(static placed => placed.Grown()).IfNone(shown.Grown);
        }

        return face.Picture.Filter(_ => span.End > span.Start).Map(picture => picture switch {
            ItemPicture.Still still => new Image(still.Source) {
                Rules = new ImageRules {
                    Fit = ImageFit.Cover,
                    Scale = scale,
                    Footprint = size,
                    FootprintPolicy = policy,
                    Source = Crop(RegisteredBounds.Map(read => read(item)).IfNone(still.Source.Info.Rect)),
                },
            }.Grown(),
            ItemPicture.Drawn or ItemPicture.Live => Projected(picture),
        }).IfNone(static () => new Layers { Style = new(StyleRole.Well) }.Grown());
    }

    private Option<View> TrackFor(Seq<OutlineRow<(T Item, Item<T> Face)>> shown, Seq<float> widths, float spacing)
        => Track.Filter(_ => !shown.IsEmpty).Map<View>(draw => {
            Ruler ruler = Ruler.Of(widths, spacing);
            Seq<(T Item, float Start, float End)> spans = shown.Map((row, index) => {
                (float start, float extent) = ruler.At(index);
                return (row.Item.Item, start, start + extent);
            }).Strict();
            View below = draw(spans);
            return new Layers(below.Stretched(PhysicalAxis.Horizontal)) {
                BoxSizing = new BoxSizing(new Sizing.Fixed(new Metric.Points(ruler.Total)), Sizing.Content),
            };
        });

    private View FrameSurface(View primary, Option<View> track, Sizing height, Behavior transfers, Context context) {
        View content = track.Map<View>(below => new Flex(PhysicalAxis.Vertical, primary, below) {
            Style = new(StyleRole.Flex) { Rules = new([(StyleRole.Flex, new ViewStyle { Lengths = [(StyleLength.Gap, new Metric.Points(0f))] })]) },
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
