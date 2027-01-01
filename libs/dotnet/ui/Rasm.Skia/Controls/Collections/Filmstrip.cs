using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Controls.Collections;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class Filmstrip<T>(CollectionView<T> collection, CollectionRows<T> rows, BuildContext context) where T : notnull {
    private static readonly Key s_cancel = new Key.Named(nameof(InputAction.Cancel));

    private readonly Interaction.Choose _choose = collection.Chooser(rows);
    private readonly Option<int> _lead = Selection.Of(collection.Chosen).Lead.Bind(rows.ByKey.Find).Map(static entry => entry.Index);
    private readonly Option<int> _over = collection.Disabled ? None : (collection.Hover || context.Hovered.Bind(path => path.Find(rows.ByKey.ContainsKey)))
        .Bind(rows.ByKey.Find).Map(static entry => entry.Index);

    internal View Build(Arrangement.Frames frames) {
        SolvedTheme theme = context.Theme;
        float width = float.Max(1f, collection.BoxSizing.Width.Based(context.Width, context.Width, theme));
        Option<ImageComparison> comparison = collection.Compared.Filter(compared => !rows.Keys.IsEmpty && (compared.Shown is ComparisonMode.Slices || compared.Pictures.Count + rows.Keys.Count > 1));
        float fit = comparison.Map(compared => {
            int panes = compared.Shown.Panes(compared.Pictures.Count + rows.Keys.Count);
            float height = width / (float)collection.Aspect;
            return float.MinNumber(context.Height, compared.Shown.Along.Map(horizontal: height / panes, vertical: height * panes));
        }).IfNone(theme.Control);
        return frames.Compact.Match(
            Some: compact => context.Width < theme.Points(compact.BelowWidth)
                ? Composed(compact.Compact)
                : new View.Fitted(Composed(frames) with { BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Content with { Min = compact.BelowHeight }) },
                    Composed(compact.Compact)) { Along = PhysicalAxis.Vertical },
            None: () => Composed(frames));

        View Composed(Arrangement.Frames film) {
            SKSize size = new(width, float.Max(1f, film.Height.Based(float.IsFinite(fit) ? fit : theme.Control, width, theme)));
            return comparison.Match(Some: compared => Compared(film, compared, size), None: () => Strip(film, size));
        }
    }

    // --- [STRIP]

    private View Strip(Arrangement.Frames film, SKSize size) {
        bool square = film.Height.Definite(context.Theme).Exists(static height => height is 0f);
        Option<View> addition = collection.Addition
            .Map(add => add with { BoxSizing = BoxSizing.Fixed(new SKSize(size.Height, size.Height)) });
        (float spacing, Seq<float> settled, SKSize footprint) = Fitted(film, size, addition.IsSome);
        (TrackPartition target, double natural) = TrackPartition.Measured(settled);
        (TrackPartition sampled, Option<double> points) = Sampled(target, None);
        float extent = float.CreateSaturating(points.IfNone(natural));
        Seq<float> widths = sampled == target && extent.CompareTo((float)natural) is 0 ? settled : sampled.Widths.Map(share => share * extent).Strict();
        Seq<Key> tiles = rows.Keys + addition.Bind(static add => add.Key).ToSeq();
        float height = square ? widths.Max(addition.Map(_ => size.Height).IfNone(0f)) : size.Height;
        return Surfaced(_choose.Drawn(member => new View.List(PhysicalAxis.Horizontal, tiles, key => rows.ByKey.Find(key).Map(tile => {
            float width = widths[tile.Index];
            SKSize shown = square ? new SKSize(width, width) : new SKSize(width, size.Height);
            return member(Tile(film, tile.Row, tile.Index, shown, square ? shown : footprint), key);
        }).IfNone(() => addition.IfNone(View.Empty))) {
            BoxSizing = BoxSizing.Fixed(new SKSize(Extents.Summed(tiles.Map(Extent), spacing), height)),
            ExactExtent = Some(Extent),
            Style = ElementStyle.Styled(StyleRole.Flex, ViewStyle.Unpainted with {
                Lengths = [(LengthProperty.Gap, new StyleLength(spacing)), (LengthProperty.Inset, new StyleLength(0f))],
            }),
        }) with { Accessibility = collection.CollectionSpeech(_choose, AccessibilityRole.List, PhysicalAxis.Horizontal) },
            square ? Sizing.Content : film.Height, PhysicalAxis.Horizontal, widths, spacing);

        float Extent(Key key) => rows.ByKey.Find(key).Map(tile => widths[tile.Index]).IfNone(size.Height);
    }

    private (float Spacing, Seq<float> Widths, SKSize Footprint) Fitted(Arrangement.Frames film, SKSize size, bool adding) {
        SolvedTheme theme = context.Theme;
        bool weighed = collection.Weight.IsSome;
        float rest = float.Max(1f, film.Rest.Based(size.Height, size.Width, theme));
        float least = float.Max(1f, film.Rest.Bounds(theme).Least);
        float selected = film.Chosen.Map(theme.Points).IfNone(float.Max(rest, size.Height * (float)collection.Aspect));
        float hoveredWidth = rest + float.Max(0f, film.Hovered.Map(theme.Points).IfNone((selected - rest) * (float)Fraction.Half));
        float magnifiedWidth = film.Magnified.Map(theme.Points).IfNone(film.Hovered.IsSome ? hoveredWidth : rest);
        Seq<float> neighbors = film.Neighbours.Map(theme.Points).Strict();
        float gap = theme.Points(film.Spacing.IfNone(Gap.Cell));
        float Available(float spacing) => float.Max(0f, Extents.WithoutGaps(size.Width, spacing, rows.Keys.Count) - (adding ? size.Height + spacing : 0f));
        bool dense = !weighed && film.Widths != FramePolicy.Preserved && least < rest
            && rows.Keys.Count * rest + (_lead.IsSome ? float.Max(0f, selected - rest) : 0f) > Available(gap);
        float spacing = dense ? film.DenseGap.Map(theme.Points).IfNone(gap) : gap;
        float room = Available(spacing);
        float share = float.Clamp((room - (_lead.IsSome ? selected : 0f)) / int.Max(1, rows.Keys.Count - (_lead.IsSome ? 1 : 0)), least, float.Max(rest, least));
        Seq<float> widths = TrackSize.Distributed(rows.Rows.Map((row, index) =>
            (weighed, _lead == Some(index), _over.Map(at => int.Abs(index - at)).ToNullable()) switch {
                (true, _, _) => new TrackSize(0f, Weight: row.Item.Weight),
                (false, true, _) => Yielding(selected, tier: 2, firm: film.Widths == FramePolicy.PinnedChosen),
                (false, false, 0) => Yielding(dense ? float.Max(share, magnifiedWidth) : hoveredWidth, tier: 1),
                (false, false, int away) when dense && neighbors.At(away - 1).ToNullable() is float near => Yielding(float.Max(share, near), tier: 1),
                (false, false, _) => Yielding(rest, tier: 0),
            }), weighed || dense ? room : float.PositiveInfinity);
        float declared = float.Max(float.Max(selected, hoveredWidth), float.Max(magnifiedWidth, neighbors.Max(rest)));
        return (spacing, widths, new SKSize(float.Max(widths.Max(0f), float.Min(size.Width, declared)), size.Height));

        TrackSize Yielding(float width, int tier, bool firm = false) => new(float.Max(least, width), Floor: firm ? float.Max(least, width) : least, Tier: tier);
    }

    // --- [COMPARISON]

    private View Compared(Arrangement.Frames film, ImageComparison compared, SKSize size) {
        PhysicalAxis along = compared.Shown.Along;
        bool pieces = compared.Shown.Pieces;
        int count = compared.Pictures.Count + rows.Keys.Count;
        float extent = along.Of(size);
        float gap = pieces ? float.Min(context.Theme.Points((film.Spacing || compared.Spacing).IfNone(compared.Shown.Gutter)), extent / count) : 0f;
        float room = Extents.WithoutGaps(extent, gap, count);
        ImageRules rules = compared.Rules with { Fit = film.ComparisonFit, Footprint = compared.Rules.Footprint.IfNone(size), FootprintPolicy = compared.Rules.FootprintPolicy.Inherit(film.Footprint) };
        ImageComparison joined = compared with {
            Pictures = compared.Pictures + rows.Rows.Map(row => Pictured(row, rules)),
            Shown = compared.Shown is ComparisonMode.Slices slices
                ? slices with { LeastShare = Fraction.Clamped(float.Max(slices.LeastShare, film.Rest.Bounds(context.Theme).Least / room)) } : compared.Shown,
            Rules = rules,
            Spacing = new StyleLength(gap),
            Hover = _over.Map(index => rows.Keys[index]),
        };
        Option<Key> scope = compared.Shown is ComparisonMode.Wipe wipe ? wipe.Edges.Head.Map(static edge => edge.Key) : None;
        (View stage, TrackPartition partition) = joined.Build(context, target => Sampled(target, scope).Partition,
            Some<(Interaction.Choose Choice, Func<Key, float, View, View> Face)>((_choose, Face)));
        return Surfaced(stage with {
            BoxSizing = BoxSizing.Fixed(size),
            Style = pieces ? stage.Style : StyleRole.Card,
            Accessibility = pieces ? collection.CollectionSpeech(_choose, AccessibilityRole.List, along) : stage.Accessibility,
        }, film.Height, along, partition.Widths.Map(share => share * room), gap, pieces);

        View Face(Key key, float share, View piece) => rows.ByKey.Find(key).Map(tile => Tile(film, tile.Row, tile.Index,
            along.Map(horizontal: new SKSize(share * room, size.Height), vertical: new SKSize(size.Width, share * room)), size, Some(piece))).IfNone(piece);
    }

    private ComparedPicture Pictured(OutlineRow<CollectionItem<T>> row, ImageRules rules)
        => new(row.Item.Face.Picture.IfNone(static () => new ItemPicture.Drawn(new View.Layers { Style = StyleRole.Well }))) {
            Key = row.Key,
            Name = row.Item.Face.Name,
            Registration = collection.Registration.Map(register => register(row.Item.Value)),
            Rules = rules,
        };

    // --- [TILES]

    private View Tile(Arrangement.Frames film, OutlineRow<CollectionItem<T>> row, int index, SKSize size, SKSize footprint, Option<View> piece = default) {
        bool hovered = _over == Some(index);
        bool captioned = film.CaptionMin.ForAll(minimum => size.Width >= context.Theme.Points(minimum)
            && (piece.IsSome || hovered || _lead == Some(index) || collection.Weight.IsSome));
        Option<ElementStyle> overlay = film.CaptionMin.Map(_ => new ElementStyle(StyleRole.OverlayCaption) {
            Opacity = captioned ? Fraction.MaxValue : Fraction.MinValue,
            Rules = new([(StyleRole.OverlayCaption, new ViewStyle { Transition = context.Theme.Timing.Fade })]),
        });
        ItemViews<T> item = new(collection, rows, row);
        return item.Tile(piece || item.Pictured(footprint, film.Footprint), film.CaptionAlignment, overlay: overlay) with {
            BoxSizing = BoxSizing.Fixed(size),
            Style = ElementStyle.Styled(StyleRole.Card, new ViewStyle {
                Within = captioned ? [] : [(StyleRole.OverlayCaption, new ViewStyle { Opacity = Fraction.MinValue })],
                Lengths = [(LengthProperty.Inset, new StyleLength(0f))],
            }) with {
                States = item.Face.Marks.Union(piece.IsSome && hovered ? [StyleState.Hovered] : []),
            },
        };
    }

    private (TrackPartition Partition, Option<double> PointExtent) Sampled(TrackPartition target, Option<Key> scope)
        => (from motion in collection.Motion
            where context.Theme.Motion != MotionLevel.None && motion.Value.Count == target.Count && (!motion.Keys.IsEmpty ? Keyed.Same(motion.Keys, rows.Keys)
                : scope == Some(motion.Target) || collection.Key == Some(motion.Target) || collection.Items.Key == motion.Target || rows.ByKey.ContainsKey(motion.Target)
                    || (motion.Target is Key.Path path && Keyed.Same(path.Segments, rows.Keys)))
            select collection.Clock.Map(motion.Sample).Map(static sample => (sample.Value, sample.PointExtent)).IfNone((motion.Value, motion.PointExtent)))
            .IfNone((target, None));

    // --- [TRACK]

    private View Surfaced(View primary, Sizing height, PhysicalAxis along, Seq<float> widths, float spacing, bool pieces = true) {
        Option<View> track = collection.Track.Filter(_ => !rows.Rows.IsEmpty).Map(draw => {
            bool reverse = pieces && context.RightToLeft && along == PhysicalAxis.Horizontal;
            Ruler ruler = Ruler.Of(reverse ? widths.Rev() : widths, spacing);
            int offset = reverse ? 0 : ruler.Count - rows.Rows.Count;
            Seq<(T Item, float Start, float End)> spans = (reverse ? rows.Rows.Rev() : rows.Rows).Map((row, index) => {
                (float start, float extent) = ruler.At(offset + index);
                return (row.Item.Value, start, start + extent);
            }).Strict();
            return new View.Layers(draw(spans).Stretched(along)).Resized(along, new Sizing.Fixed(new StyleLength(ruler.Total)));
        });
        View content = track.Map<View>(beside => new View.Flex(along.Cross, primary, beside) { Gap = new StyleLength(0f) }).IfNone(primary);
        View scrolled = new View.Scroll(PhysicalAxis.Horizontal, content) {
            BoxSizing = new BoxSizing(Sizing.Fill, track.IsSome ? Sizing.Content : height),
            Behavior = pieces ? collection.Transfers(rows) : Behavior.None,
        };
        return collection.Cancelled.Map<View>(cancel => {
            View dismiss = Buttons.Dismiss(s_cancel, Readout.Words.Write(collection.Format.Culture, nameof(InputAction.Cancel)), cancel);
            return new View.Flex(PhysicalAxis.Horizontal, scrolled, dismiss with {
                Accessibility = dismiss.Accessibility with { Shortcut = new Shortcut.Pressed(ConsoleKey.Escape) { Modifiers = KeyModifiers.None } },
            }) {
                Align = UnitPoint.Center,
                BoxSizing = scrolled.BoxSizing,
            };
        }).IfNone(scrolled);
    }
}
