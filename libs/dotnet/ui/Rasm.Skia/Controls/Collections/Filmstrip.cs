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

internal sealed record Filmstrip<T>(CollectionView<T> Collection, CollectionRows<T> Rows, Arrangement.Frames Frames) where T : notnull {
    private sealed record Frame(CollectionRows<T> Rows, Seq<float> Weights, Interaction.Choose Choose, Option<int> Lead, Option<int> Over, BuildContext Context);

    private static readonly Key s_cancel = new Key.Named(nameof(InputAction.Cancel));

    internal View Build(BuildContext context) {
        SolvedTheme theme = context.Theme;
        Seq<float> measured = Collection.Weight.Map(weight => Rows.Rows.Map(row => weight(row.Item.Item)).Strict()).IfNone([]);
        Seq<float> weights = measured.Filter(Positive).Strict();
        CollectionRows<T> rows = weights.Count == measured.Count ? Rows : new(Rows.Sections.Map(section => section with {
            Rows = section.Rows.Filter(row => Positive(measured[Rows.ByKey[row.Key].Index])).Strict(),
        }).Strict()) { Ranked = Rows.Ranked };
        Frame frame = new(rows, weights, Collection.Chooser(rows),
            Selection.Of(Collection.Chosen).Lead.Bind(rows.ByKey.Find).Map(static entry => entry.Index),
            Collection.Disabled ? None : (Collection.Hover || context.Hovered.Bind(path => path.Find(rows.ByKey.ContainsKey)))
                .Bind(rows.ByKey.Find).Map(static entry => entry.Index), context);
        float width = float.Max(1f, Collection.BoxSizing.Width.Based(context.Width, context.Width, theme));
        return Frames.Compact.Match(
            Some: compact => context.Width < theme.Points(compact.BelowWidth)
                ? Composed(compact.Compact)
                : new View.Fitted(Composed(Frames) with { BoxSizing = new BoxSizing(Sizing.Fill, Sizing.Content with { Min = compact.BelowHeight }) },
                    Composed(compact.Compact)) { Along = PhysicalAxis.Vertical },
            None: () => Composed(Frames));

        static bool Positive(float weight) => weight is > 0f and < float.PositiveInfinity;

        View Composed(Arrangement.Frames film) {
            Option<ImageComparison> comparison = Collection.Compared.Filter(compared => !rows.Keys.IsEmpty && (compared.Shown is ComparisonMode.Slices || compared.Pictures.Count + rows.Keys.Count > 1));
            float fit = comparison.Map(compared => {
                int count = compared.Pictures.Count + rows.Keys.Count;
                int panes = compared.Shown switch {
                    ComparisonMode.SideBySide => count,
                    ComparisonMode.Difference => count - 1,
                    ComparisonMode.Slices or ComparisonMode.Wipe => 1,
                };
                float height = width / (float)Collection.Aspect;
                return float.MinNumber(context.Height, compared.Shown.Along.Map(horizontal: height / panes, vertical: height * panes));
            }).IfNone(theme.Control);
            SKSize size = new(width, float.Max(1f, film.Height.Based(float.IsFinite(fit) ? fit : theme.Control, width, theme)));
            return comparison.Match(Some: compared => Compared(film, frame, compared, size), None: () => Strip(film, frame, size));
        }
    }

    private static Seq<(Option<T> Item, float Length)> Physical(Seq<(Option<T> Item, float Length)> tiles, BuildContext context, PhysicalAxis along)
        => context.RightToLeft && along == PhysicalAxis.Horizontal ? tiles.Rev() : tiles;

    // --- [STRIP]

    private View Strip(Arrangement.Frames film, Frame frame, SKSize size) {
        bool square = film.Height.Definite(frame.Context.Theme).Exists(static height => height is 0f);
        Option<View> addition = Collection.Addition(frame.Context.Format.Culture)
            .Map(add => add with { BoxSizing = BoxSizing.Fixed(new SKSize(size.Height, size.Height)) });
        (float spacing, Seq<float> settled, SKSize footprint) = Fitted(film, frame, size, addition.IsSome);
        (TrackPartition target, double natural) = TrackPartition.Measured(settled);
        (TrackPartition sampled, Option<double> points) = Sampled(target, frame.Rows.Keys, None, frame.Context.Theme);
        float extent = float.CreateSaturating(points.IfNone(natural));
        Seq<float> widths = sampled == target && extent.CompareTo((float)natural) is 0 ? settled : sampled.Widths.Map(share => share * extent).Strict();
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
        }) with { Accessibility = Collection.CollectionSpeech(frame.Choose, AccessibilityRole.List, PhysicalAxis.Horizontal) },
            Tracked(Physical(frame.Rows.Rows.Zip(widths, static (row, width) => (Item: Some(row.Item.Item), Length: width)), frame.Context, PhysicalAxis.Horizontal), spacing, PhysicalAxis.Horizontal),
            square ? Sizing.Content : film.Height, Collection.Transfers(frame.Rows), frame.Context, PhysicalAxis.Horizontal);

        float Extent(Key key) => frame.Rows.ByKey.Find(key).Map(tile => widths[tile.Index]).IfNone(size.Height);
    }

    private (float Spacing, Seq<float> Widths, SKSize Footprint) Fitted(Arrangement.Frames film, Frame frame, SKSize size, bool adding) {
        SolvedTheme theme = frame.Context.Theme;
        bool weighed = Collection.Weight.IsSome;
        float rest = float.Max(1f, film.Rest.Based(size.Height, size.Width, theme));
        float least = float.Max(1f, film.Rest.Bounds(theme).Least);
        float selected = film.Chosen.Map(theme.Points).IfNone(float.Max(rest, size.Height * (float)Collection.Aspect));
        float hoveredWidth = rest + float.Max(0f, film.Hovered.Map(theme.Points).IfNone((selected - rest) * (float)Fraction.Half));
        float magnifiedWidth = film.Magnified.Map(theme.Points).IfNone(() => film.Hovered.Map(delta => rest + float.Max(0f, theme.Points(delta))).IfNone(rest));
        Seq<float> neighbors = film.Neighbours.Map(theme.Points).Strict();
        float gap = film.Spacing.Map(theme.Points).IfNone(() => theme.Points(Gap.Cell));
        bool dense = !weighed && film.Widths != FramePolicy.Preserved && least < rest
            && frame.Rows.Keys.Count * rest + (frame.Lead.IsSome ? float.Max(0f, selected - rest) : 0f) > Extents.WithoutGaps(size.Width, gap, frame.Rows.Keys.Count);
        float spacing = dense ? film.DenseGap.Map(theme.Points).IfNone(gap) : gap;
        float room = float.Max(0f, Extents.WithoutGaps(size.Width, spacing, frame.Rows.Keys.Count) - (adding ? size.Height + spacing : 0f));
        float share = float.Clamp((room - (frame.Lead.IsSome ? selected : 0f)) / int.Max(1, frame.Rows.Keys.Count - (frame.Lead.IsSome ? 1 : 0)), least, float.Max(rest, least));
        Seq<float> widths = TrackSize.Distributed(frame.Rows.Keys.Map((_, index) =>
            (weighed, frame.Lead == Some(index), frame.Over.Map(at => int.Abs(index - at)).ToNullable()) switch {
                (true, _, _) => new TrackSize(0f, Weight: frame.Weights[index]),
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

    private View Compared(Arrangement.Frames film, Frame frame, ImageComparison compared, SKSize size) {
        PhysicalAxis along = compared.Shown.Along;
        bool pieces = compared.Shown is ComparisonMode.SideBySide or ComparisonMode.Slices;
        int leading = compared.Pictures.Count;
        float extent = along.Of(size);
        float gap = pieces ? float.Min(frame.Context.Theme.Points(film.Spacing.IfNone(compared.Gutter)), extent / (leading + frame.Rows.Keys.Count)) : 0f;
        float room = Extents.WithoutGaps(extent, gap, leading + frame.Rows.Keys.Count);
        ImageRules rules = compared.Rules with { Fit = ImageFit.Cover, Footprint = compared.Rules.Footprint.IfNone(size), FootprintPolicy = compared.Rules.FootprintPolicy.Inherit(film.Footprint) };
        ImageComparison joined = compared with {
            Pictures = compared.Pictures + frame.Rows.Rows.Map(row => Pictured(row, rules)),
            Shown = compared.Shown is ComparisonMode.Slices slices
                ? slices with { LeastShare = Fraction.Clamped(float.Max(slices.LeastShare, film.Rest.Bounds(frame.Context.Theme).Least / room)) } : compared.Shown,
            Rules = rules,
            Spacing = new StyleLength(gap),
            Hover = frame.Over.Map(index => frame.Rows.Keys[index]),
            Choice = Some(frame.Choose).Filter(_ => pieces),
        };
        TrackPartition partition = Sampled(joined.Partitioned(frame.Context), frame.Rows.Keys,
            compared.Shown is ComparisonMode.Wipe wipe ? wipe.Edges.Head.Map(static edge => edge.Key) : None, frame.Context.Theme).Partition;
        Seq<float> lengths = partition.Widths.Map(share => share * room).Strict();
        View stage = (joined with {
            Partition = partition,
            Face = Some<Func<Key, View, View>>((key, piece) => frame.Rows.ByKey.Find(key).Map(tile => Tile(film, frame, tile.Row, tile.Index,
                along.Map(horizontal: new SKSize(lengths[leading + tile.Index], size.Height), vertical: new SKSize(size.Width, lengths[leading + tile.Index])),
                size, Some(piece))).IfNone(piece)).Filter(_ => pieces),
        }).Build(frame.Context);
        Seq<(Option<T> Item, float Length)> tiles = compared.Pictures.Zip(lengths, static (_, length) => (Item: Option<T>.None, Length: length))
            + frame.Rows.Rows.Zip(lengths.Skip(leading), static (row, length) => (Item: Some(row.Item.Item), Length: length));
        return Surfaced(stage with {
            BoxSizing = BoxSizing.Fixed(size),
            Style = pieces ? stage.Style : StyleRole.Card,
            Accessibility = pieces ? Collection.CollectionSpeech(frame.Choose, AccessibilityRole.List, along) : stage.Accessibility,
        }, Tracked(pieces ? Physical(tiles, frame.Context, along) : tiles, gap, along), film.Height,
            pieces ? Collection.Transfers(frame.Rows) : Behavior.None, frame.Context, along);
    }

    private ComparedPicture Pictured(OutlineRow<CollectionItem<T>> row, ImageRules rules)
        => new(row.Item.Face.Picture.IfNone(static () => new ItemPicture.Drawn(new View.Layers { Style = StyleRole.Well }))) {
            Key = row.Key,
            Name = row.Item.Face.Name,
            Registration = Collection.Registration.Map(register => register(row.Item.Item)),
            Rules = rules,
        };

    // --- [TILES]

    private View Tile(Arrangement.Frames film, Frame frame, OutlineRow<CollectionItem<T>> row, int index, SKSize size, SKSize footprint, Option<View> piece = default) {
        bool hovered = frame.Over == Some(index);
        bool captioned = film.CaptionMin.ForAll(minimum => size.Width >= frame.Context.Theme.Points(minimum)
            && (piece.IsSome || hovered || frame.Lead == Some(index) || Collection.Weight.IsSome));
        Option<ElementStyle> overlay = film.CaptionMin.Map(_ => new ElementStyle(StyleRole.OverlayCaption) {
            Opacity = captioned ? Fraction.MaxValue : Fraction.MinValue,
            Rules = new([(StyleRole.OverlayCaption, new ViewStyle { Transition = frame.Context.Theme.Timing.Fade })]),
        });
        return new Card<T>(Collection, frame.Rows, row) {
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
            where theme.Motion != MotionLevel.None && motion.Value.Count == target.Count && (!motion.Keys.IsEmpty ? Keyed.Same(motion.Keys, keys)
                : scope == Some(motion.Target) || Collection.Key == Some(motion.Target) || Collection.Items.Key == motion.Target || keys.Exists(key => key == motion.Target)
                    || (motion.Target is Key.Path path && Keyed.Same(path.Segments, keys)))
            select Collection.Clock.Map(motion.Sample).Map(static sample => (sample.Value, sample.PointExtent)).IfNone((motion.Value, motion.PointExtent)))
            .IfNone((target, None));

    // --- [TRACK]

    private Option<View> Tracked(Seq<(Option<T> Item, float Length)> tiles, float spacing, PhysicalAxis along)
        => Collection.Track.Filter(_ => tiles.Exists(static tile => tile.Item.IsSome)).Map(draw => {
            Ruler ruler = Ruler.Of(tiles.Map(static tile => tile.Length), spacing);
            Seq<(T Item, float Start, float End)> spans = tiles.Map((tile, index) => tile.Item.Map(item => {
                (float start, float extent) = ruler.At(index);
                return (item, start, start + extent);
            })).Somes().Strict();
            Sizing length = new Sizing.Fixed(new StyleLength(ruler.Total));
            return new View.Layers(draw(spans).Stretched(along)).Resized(along, length);
        });

    private View Surfaced(View primary, Option<View> track, Sizing height, Behavior transfers, BuildContext context, PhysicalAxis along) {
        View content = track.Map<View>(beside => new View.Flex(along.Cross, primary, beside) { Gap = new StyleLength(0f) }).IfNone(primary);
        View scrolled = new View.Scroll(PhysicalAxis.Horizontal, content) {
            BoxSizing = new BoxSizing(Sizing.Fill, track.IsSome ? Sizing.Content : height),
            Behavior = transfers,
        };
        return Collection.Cancelled.Map<View>(cancel => {
            View dismiss = Buttons.Dismiss(s_cancel, Readout.Words.Write(context.Format.Culture, nameof(InputAction.Cancel)), cancel);
            return new View.Flex(PhysicalAxis.Horizontal, scrolled, dismiss with {
                Accessibility = dismiss.Accessibility with { Shortcut = new Shortcut.Pressed(ConsoleKey.Escape) { Modifiers = KeyModifiers.None } },
            }) {
                Align = UnitPoint.Center,
                BoxSizing = scrolled.BoxSizing,
            };
        }).IfNone(scrolled);
    }
}
