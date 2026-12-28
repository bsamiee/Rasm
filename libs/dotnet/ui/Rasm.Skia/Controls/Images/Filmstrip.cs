using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Controls.Images;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record Filmstrip<T>(CollectionView<T> Collection, CollectionRows<T> Rows, Arrangement.Frames Frames) where T : notnull {
    private sealed record Frame(CollectionRows<T> Rows, Seq<float> Weights, Interaction.Choose Choose, Option<int> Lead, Option<int> Over, Context Context) {
        internal SolvedTheme Theme => Context.Theme;
        internal int Count => Rows.Keys.Count;
    }

    private static readonly Key s_cancel = new Key.Named(nameof(InputAction.Cancel));

    internal View Drawn(Context context) {
        SolvedTheme theme = context.Theme;
        Seq<(OutlineRow<CollectionItem<T>> Row, float Weight)> weighted = Rows.Rows
            .Map(row => (Row: row, Weight: Collection.Weight.Map(weight => weight(row.Item.Item)).IfNone(1f)))
            .Filter(static item => item.Weight is > 0f and < float.PositiveInfinity).Strict();
        CollectionRows<T> rows = Collection.Weight.IsNone ? Rows : new(weighted.Map(static item => item.Row).Strict()) { Ranked = Rows.Ranked };
        Frame frame = new(rows, weighted.Map(static item => item.Weight).Strict(), Collection.Chooser(rows),
            Selection.Of(Collection.Chosen).Lead.Bind(rows.ByKey.Find).Map(static entry => entry.Index),
            Collection.Disabled ? None : (Collection.Hover || context.Hovered.Bind(path => path.Find(rows.ByKey.ContainsKey)))
                .Bind(rows.ByKey.Find).Map(static entry => entry.Index), context);
        float width = float.Max(1f, Collection.BoxSizing.Width.Based(context.Width, context.Width, theme));
        return Frames.Compact.Match(
            Some: compact => context.Width < theme.Points(compact.BelowWidth)
                ? Composed(compact.Compact)
                : new View.Fitted(Composed(Frames) with { BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Content with { Limits = new Limits(compact.BelowHeight, None) }) },
                    Composed(compact.Compact)) { Along = PhysicalAxis.Vertical },
            None: () => Composed(Frames));

        View Composed(Arrangement.Frames film)
            => Collection.Compared.Filter(compared => frame.Count > 0 && (compared.Shown is ComparisonMode.Slices || compared.Pictures.Count + frame.Count > 1)).Match(
                Some: compared => Compared(film, frame, compared, new SKSize(width, float.Max(1f, film.Height.Based(theme.Control * (compared.Shown is ComparisonMode.Slices ? 4f : 6f), width, theme)))),
                None: () => Strip(film, frame, new SKSize(width, float.Max(1f, film.Height.Based(theme.Control, width, theme)))));
    }

    // --- [STRIP]

    private View Strip(Arrangement.Frames film, Frame frame, SKSize size) {
        bool square = film.Height.Definite(frame.Theme).Exists(static height => height is 0f);
        Option<View> addition = Collection.Addition(frame.Context.Format.Culture)
            .Map(add => add with { BoxSizing = BoxSizing.Fixed(new SKSize(size.Height, size.Height)) });
        (float spacing, Seq<float> settled, SKSize footprint) = Fitted(film, frame, size, addition.IsSome);
        TrackPartition target = TrackPartition.FromWidths(settled);
        (TrackPartition sampled, Option<double> points) = Sampled(target, frame.Rows.Keys, None, frame.Theme);
        float natural = Extents.Summed(settled, 0f);
        float extent = points.Map(float.CreateSaturating).IfNone(natural);
        Seq<float> widths = sampled == target && extent.CompareTo(natural) is 0 ? settled : sampled.Widths.Map(share => share * extent).Strict();
        Seq<Key> tiles = frame.Rows.Keys + addition.Bind(static add => add.Key).ToSeq();
        float height = square ? widths.Max(addition.Map(_ => size.Height).IfNone(0f)) : size.Height;
        return Surfaced(frame.Choose.Drawn(member => new View.List(PhysicalAxis.Horizontal, tiles, key => frame.Rows.ByKey.Find(key).Map(tile => {
            float width = widths[tile.Index];
            SKSize shown = square ? new SKSize(width, width) : new SKSize(width, size.Height);
            return member(Tile(film, frame, tile.Row, tile.Index, shown, square ? shown : footprint), key);
        }).IfNone(() => addition.IfNone(View.Empty))) {
            BoxSizing = BoxSizing.Fixed(new SKSize(Extents.Summed(tiles.Map(Extent), spacing), height)),
            ExactExtent = Some(Extent),
            Style = ElementStyle.Styled(StyleRole.Flex, ViewStyle.Unpainted with {
                Lengths = [(LengthProperty.Gap, new StyleLength(spacing)), (LengthProperty.Inset, new StyleLength(0f))],
            }),
        }) with { Spoken = Collection.CollectionSpeech(frame.Choose, AccessRole.List, PhysicalAxis.Horizontal) },
            Tracked(Physical(frame.Rows.Rows.Zip(widths, static (row, width) => (Item: Some(row.Item.Item), Length: width)), frame.Context, PhysicalAxis.Horizontal), spacing, PhysicalAxis.Horizontal),
            square ? Sizing.Content : film.Height, Collection.Transfers(frame.Choose), frame.Context, PhysicalAxis.Horizontal);

        float Extent(Key key) => frame.Rows.ByKey.Find(key).Map(tile => widths[tile.Index]).IfNone(size.Height);
    }

    private (float Spacing, Seq<float> Widths, SKSize Footprint) Fitted(Arrangement.Frames film, Frame frame, SKSize size, bool adding) {
        SolvedTheme theme = frame.Theme;
        bool weighed = Collection.Weight.IsSome;
        float rest = float.Max(1f, film.Rest.Based(size.Height, size.Width, theme));
        float least = float.Max(1f, film.Rest.Limits.Solved(theme).Least);
        float selected = film.Chosen.Map(theme.Points).IfNone(float.Max(rest, size.Height * (float)Collection.Aspect));
        float hoveredWidth = rest + float.Max(0f, film.Hovered.Map(theme.Points).IfNone((selected - rest) * (float)Fraction.Half));
        float magnifiedWidth = film.Magnified.Map(theme.Points).IfNone(() => film.Hovered.Map(delta => rest + float.Max(0f, theme.Points(delta))).IfNone(rest));
        Seq<float> neighbors = film.Neighbours.Map(theme.Points).Strict();
        float gap = film.Spacing.Map(theme.Points).IfNone(() => theme.Points(Gap.Cell));
        bool dense = !weighed && film.Widths != FramePolicy.Preserved && least < rest
            && frame.Count * rest + (frame.Lead.IsSome ? float.Max(0f, selected - rest) : 0f) > Extents.WithoutGaps(size.Width, gap, frame.Count);
        float spacing = dense ? film.DenseGap.Map(theme.Points).IfNone(gap) : gap;
        float room = float.Max(0f, Extents.WithoutGaps(size.Width, spacing, frame.Count) - (adding ? size.Height + spacing : 0f));
        double totalWeight = frame.Weights.Sum(static weight => (double)weight);
        float Clamped(float width) => float.Clamp(width, least, float.Max(rest, least));
        int siblings = frame.Count - (frame.Lead.IsSome ? 1 : 0);
        float selectedWidth = dense && film.Widths != FramePolicy.PinnedChosen && frame.Lead.IsSome
            ? float.Clamp(room - siblings * least, least, float.Max(least, selected)) : selected;
        float reserve = frame.Lead.IsSome ? selectedWidth : 0f;
        float basis = Clamped((room - reserve) / int.Max(1, siblings));
        int? hovered = frame.Over.ToNullable();
        Seq<Option<float>> fixedWidths = frame.Weights.Map((weight, index) => (weighed, frame.Lead == Some(index), dense, hovered) switch {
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
        Seq<float> widths = fixedWidths.Map((width, index) => weighed ? width.IfNone(0f) : float.Max(least,
            (dense && frame.Lead != Some(index) ? width.Map(Reduced) : width).IfNone(normal))).Strict();
        float declared = float.Max(float.Max(selected, hoveredWidth), float.Max(magnifiedWidth, neighbors.Max(rest)));
        return (spacing, widths, new SKSize(float.Max(widths.Max(0f), float.Min(size.Width, declared)), size.Height));
    }

    // --- [COMPARISON]

    private View Compared(Arrangement.Frames film, Frame frame, ImageComparison compared, SKSize size) {
        PhysicalAxis along = compared.Shown.Along;
        bool pieces = compared.Shown is ComparisonMode.SideBySide or ComparisonMode.Slices;
        int leading = compared.Pictures.Count;
        float extent = along.Of(size);
        float gap = pieces ? float.Min(frame.Theme.Points(film.Spacing.IfNone(compared.Gutter)), extent / (leading + frame.Count)) : 0f;
        float room = Extents.WithoutGaps(extent, gap, leading + frame.Count);
        ImageRules rules = compared.Rules with { Fit = ImageFit.Cover, Footprint = compared.Rules.Footprint.IfNone(size), FootprintPolicy = compared.Rules.FootprintPolicy.Inherit(film.Footprint) };
        ImageComparison joined = compared with {
            Pictures = compared.Pictures + frame.Rows.Rows.Map(row => Pictured(row, rules)),
            Shown = compared.Shown is ComparisonMode.Slices slices
                ? slices with { LeastShare = Fraction.Clamped(float.Max(slices.LeastShare, film.Rest.Limits.Solved(frame.Theme).Least / room)) } : compared.Shown,
            Rules = rules,
            Spacing = new StyleLength(gap),
            Hover = frame.Over.Map(index => frame.Rows.Keys[index]),
            Choice = Some(frame.Choose).Filter(_ => pieces),
        };
        TrackPartition partition = Sampled(joined.Partitioned(frame.Context), frame.Rows.Keys,
            compared.Shown is ComparisonMode.Wipe wipe ? wipe.Edges.Head.Map(static edge => edge.Key) : None, frame.Theme).Partition;
        Seq<float> lengths = partition.Widths.Map(share => share * room).Strict();
        View stage = (joined with {
            Partition = partition,
            Face = Some<Func<Key, View, View>>((key, piece) => frame.Rows.ByKey.Find(key).Map(tile => Tile(film, frame, tile.Row, tile.Index,
                along.Map(horizontal: new SKSize(lengths[leading + tile.Index], size.Height), vertical: new SKSize(size.Width, lengths[leading + tile.Index])),
                size, Some(piece))).IfNone(piece)).Filter(_ => pieces),
        }).Drawn(frame.Context);
        Seq<(Option<T> Item, float Length)> tiles = compared.Pictures.Zip(lengths, static (_, length) => (Item: Option<T>.None, Length: length))
            + frame.Rows.Rows.Zip(lengths.Skip(leading), static (row, length) => (Item: Some(row.Item.Item), Length: length));
        return Surfaced(stage with {
            BoxSizing = BoxSizing.Fixed(size),
            Style = pieces ? stage.Style : StyleRole.Card,
            Spoken = pieces ? Collection.CollectionSpeech(frame.Choose, AccessRole.List, along) : stage.Spoken,
        }, Tracked(pieces ? Physical(tiles, frame.Context, along) : tiles, gap, along), film.Height,
            pieces ? Collection.Transfers(frame.Choose) : Behavior.None, frame.Context, along);
    }

    private ComparedPicture Pictured(OutlineRow<CollectionItem<T>> row, ImageRules rules) {
        T item = row.Item.Item;
        ItemPicture picture = row.Item.Face.Picture.IfNone(static () => new ItemPicture.Drawn(new View.Layers { Style = StyleRole.Well }));
        bool drawn = picture is ItemPicture.Drawn;
        Option<SKRect> bounds = Collection.RegisteredBounds.Map(read => read(item));
        return new(picture) {
            Key = row.Key,
            Name = row.Item.Face.Name,
            Registration = Collection.Registration.Map(register => register(item))
                || bounds.Filter(rect => drawn && ImageRegistration.Unit.Contains(rect) && ImageRules.FinitePositive(rect.Size))
                    .Map(static window => ImageRegistration.Whole with { Window = window }),
            Rules = rules with { Source = drawn ? None : bounds },
        };
    }

    // --- [TILES]

    private View Tile(Arrangement.Frames film, Frame frame, OutlineRow<CollectionItem<T>> row, int index, SKSize size, SKSize footprint, Option<View> piece = default) {
        bool hovered = frame.Over == Some(index);
        bool captioned = film.CaptionMin.ForAll(minimum => size.Width >= frame.Theme.Points(minimum)
            && (piece.IsSome || hovered || frame.Lead == Some(index) || Collection.Weight.IsSome));
        Option<ElementStyle> overlay = film.CaptionMin.Map(_ => new ElementStyle(StyleRole.OverlayCaption) {
            Opacity = captioned ? Fraction.MaxValue : Fraction.MinValue,
            Rules = frame.Theme.Motion == MotionLevel.None
                ? StyleSheet.Empty
                : new([(StyleRole.OverlayCaption, new ViewStyle { Transition = frame.Theme.Timing.Fade })]),
        });
        return new Card<T>(Collection, frame.Rows, row, index) {
            BoxSizing = BoxSizing.Fixed(size),
            Style = ElementStyle.Styled(StyleRole.Card, new ViewStyle {
                Within = captioned ? [] : [(StyleRole.OverlayCaption, new ViewStyle { Opacity = Fraction.MinValue })],
                Lengths = [(LengthProperty.Inset, new StyleLength(0f))],
            }) with {
                States = new ItemViews<T>(Collection, frame.Rows, row, frame.Context.Format.Culture).Marks.Union(piece.IsSome && hovered ? [StyleState.Hovered] : []),
            },
            Picture = piece,
            Footprint = footprint,
            Policy = film.Footprint,
            Caption = overlay,
            Align = film.CaptionAlignment,
            Offers = film.CaptionMin.IsNone,
        }.Drawn(frame.Context.Format.Culture);
    }

    private (TrackPartition Partition, Option<double> PointExtent) Sampled(TrackPartition target, Seq<Key> keys, Option<Key> scope, SolvedTheme theme)
        => (from motion in Collection.Motion
            where theme.Motion != MotionLevel.None && motion.Value.Count == target.Count && (!motion.Keys.IsEmpty ? motion.Keys == keys
                : scope == Some(motion.Target) || Collection.Key == Some(motion.Target) || Collection.Items.Key == motion.Target || keys.Exists(key => key == motion.Target)
                    || (motion.Target is Key.Path path && path.Segments == keys))
            select Collection.Clock.Map(motion.Sample).Map(static sample => (sample.Value, sample.PointExtent)).IfNone((motion.Value, motion.PointExtent)))
            .IfNone((target, None));

    // --- [TRACK]

    private static Seq<(Option<T> Item, float Length)> Physical(Seq<(Option<T> Item, float Length)> tiles, Context context, PhysicalAxis along)
        => context.RightToLeft && along == PhysicalAxis.Horizontal ? tiles.Rev() : tiles;

    private Option<View> Tracked(Seq<(Option<T> Item, float Length)> tiles, float spacing, PhysicalAxis along)
        => Collection.Track.Filter(_ => tiles.Exists(static tile => tile.Item.IsSome)).Map<View>(draw => {
            Ruler ruler = Ruler.Of(tiles.Map(static tile => tile.Length), spacing);
            Seq<(T Item, float Start, float End)> spans = tiles.Map((tile, index) => tile.Item.Map(item => {
                (float start, float extent) = ruler.At(index);
                return (item, start, start + extent);
            })).Somes().Strict();
            Sizing length = new Sizing.Fixed(new StyleLength(ruler.Total));
            return new View.Layers(draw(spans).Stretched(along)) {
                BoxSizing = along.Map(horizontal: new BoxSizing(length, Sizing.Content), vertical: new BoxSizing(Sizing.Content, length)),
            };
        });

    private View Surfaced(View primary, Option<View> track, Sizing height, Behavior transfers, Context context, PhysicalAxis along) {
        View content = track.Map<View>(beside => new View.Flex(along.Cross, primary, beside) { Gap = new StyleLength(0f) }).IfNone(primary);
        View scrolled = new View.Scroll(PhysicalAxis.Horizontal, content) {
            BoxSizing = new BoxSizing(Sizing.Fill, track.IsSome ? Sizing.Content : height),
            Behavior = transfers,
        };
        return Collection.Cancelled.Map<View>(cancel => {
            View dismiss = Buttons.Dismiss(s_cancel, Readout.Words.Write(context.Format.Culture, nameof(InputAction.Cancel)), cancel);
            return new View.Flex(PhysicalAxis.Horizontal, scrolled, dismiss with {
                Spoken = dismiss.Spoken with { Shortcut = new Shortcut.Pressed(ConsoleKey.Escape) { Modifiers = KeyModifiers.None } },
            }) {
                Align = UnitPoint.Center,
                BoxSizing = scrolled.BoxSizing,
            };
        }).IfNone(scrolled);
    }
}
