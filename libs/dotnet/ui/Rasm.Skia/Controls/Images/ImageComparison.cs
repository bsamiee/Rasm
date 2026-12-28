using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Input;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Parts;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;
using SkiaSharp;

namespace Rasm.Skia.Controls.Images;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ComparedPicture(ItemPicture Picture) {
    public Option<Key> Key { get; init; }
    public Option<string> Name { get; init; }
    public Option<ImageRegistration> Registration { get; init; }
    public Option<ImageRules> Rules { get; init; }

    public static implicit operator ComparedPicture(ItemPicture picture) => new(picture);

    public static implicit operator ComparedPicture(ImageSource source) => new((ItemPicture)source);

    public static implicit operator ComparedPicture(Content<ImageSource> content) => new((ItemPicture)content);

    internal View Placed(ImageRegistration registration, ImageRules rules, Option<ImageRendering> rendering,
        Func<ItemPicture.Live, Option<Fin<ImageSource>>> arrivals, Option<ElementStyle> backing = default) {
        ImageRules held = Rules.IfNone(rules);
        return Registration.IfNone(registration).Place(Picture, arrivals, held with { Rendering = rendering.IfNone(held.Rendering) }, backing);
    }
}

public closed record ComparisonMode {
    public sealed record SideBySide : ComparisonMode;

    public sealed record Wipe(params Seq<Bound<Fraction>> Edges) : ComparisonMode {
        public Option<SKBlender> Blend { get; init; }
        public bool FollowsPress { get; init; } = true;
    }

    public sealed record Difference : ComparisonMode {
        public SKBlender Blend { get; init; } = s_difference;
        public Factor Gain { get; init; } = Factor.Unit;
        public Option<ColorRamp> Scale { get; init; }

        internal ElementStyle Reading
            => ElementStyle.Styled(s_measured, ImageRegistration.IsolatedGroup with {
                Filters = (Gain == Factor.Unit ? [] : Seq<Filter>(Filter.Css.Validated(FilterFunction.Brightness, (float)Gain).ThrowIfFail()))
                    + Scale.Map(s_scaled).ToSeq(),
            });
    }

    public sealed record Slices : ComparisonMode {
        public Fraction HoveredShare { get; init; } = Fraction.Create(0.55f);
        public Option<Fraction> ChosenShare { get; init; }
        public Fraction LeastShare { get; init; }

        internal TrackPartition Shared(int count, Option<int> chosen, Option<int> hovered) {
            float least = float.Min(1f / count, LeastShare);
            Option<int> anchor = chosen.Filter(_ => count > 1 && ChosenShare.IsSome);
            float held = ChosenShare.Filter(_ => anchor.IsSome).Map(share => float.Clamp(share, least, float.Max(least, 1f - (count - 1) * least))).IfNone(0f);
            int resting = count - (anchor.IsSome ? 1 : 0);
            float even = (1f - held) / resting;
            Option<int> focus = hovered.Filter(index => anchor != Some(index));
            float wide = focus.Map(_ => float.Clamp(HoveredShare, even, float.Max(even, 1f - held - (resting - 1) * least))).IfNone(0f);
            float rest = (1f - held - wide) / int.Max(1, resting - (focus.IsSome ? 1 : 0));
            return TrackPartition.FromWidths(toSeq(Range(0, count)).Map(index => anchor == Some(index) ? held : focus == Some(index) ? wide : rest));
        }
    }

    private static readonly StyleRole s_measured = new();
    private static readonly SKBlender s_difference = SKBlender.CreateBlendMode(SKBlendMode.Difference);
    private static readonly Func<ColorRamp, Filter> s_scaled = memo<ColorRamp, Filter>(static ramp => Filter.Effect.Validated(
        """
        uniform shader ramp;
        uniform float2 size;
        half4 main(half4 color) {
            float level = color.a > 0.0 ? max(color.r, max(color.g, color.b)) / color.a : 0.0;
            return ramp.eval(float2(clamp(level, 0.0, 1.0) * size.x, 0.0)) * color.a;
        }
        """, children: [("ramp", new Paint.Gradient(ramp, new GradientShape.Linear(90f)))]).ThrowIfFail());

    public PhysicalAxis Along { get; init; } = PhysicalAxis.Horizontal;
}

public sealed record ImageComparison(params Seq<ComparedPicture> Pictures) : View.Component {
    internal delegate View Stage(Func<Option<ImageRendering>, View> pictured, Seq<View> dividers, Seq<View> captions);

    private static readonly StyleRole s_revealed = new();
    private static readonly StyleRole s_blended = new();
    private static readonly Shape s_rectangle = new Shape.Rounded();
    private static readonly ElementStyle s_piece = ElementStyle.Styled(StyleRole.Card, new ViewStyle { Lengths = [(LengthProperty.Inset, new StyleLength(0f))] });
    private static readonly ElementStyle s_divider = ElementStyle.Styled(new StyleRole(),
        ViewStyle.Unpainted with { Lengths = [(LengthProperty.Extent, Gap.Cell), (LengthProperty.Reach, Gap.Cell)] });

    public ComparisonMode Shown { get; init; } = new ComparisonMode.SideBySide();
    public ImageRules Rules { get; init; } = ImageRules.Default with { Fit = ImageFit.Contain };
    public ElementStyle Backing { get; init; } = ElementStyle.None;
    public Option<StyleLength> Spacing { get; init; }
    public bool Captions { get; init; } = true;
    public Option<Bound<Selection>> Chosen { get; init; }
    public Option<Key> Hover { get; init; }
    public Func<ItemPicture.Live, Option<Fin<ImageSource>>> Arrivals { get; init; } = static _ => None;
    internal Option<TrackPartition> Partition { get; init; }
    internal Option<Part.Choose> Choice { get; init; }
    internal Option<Func<Key, View, View>> Face { get; init; }

    internal StyleLength Gutter => Spacing.IfNone(() => Shown is ComparisonMode.Slices ? new StyleLength(1f) : Gap.Cell);

    private Seq<(Key Key, ComparedPicture Picture)> Keyed
        => Pictures.Map(static (picture, index) => (picture.Key.IfNone(() => new Key.Ordinal((uint)index)), picture)).Strict();

    public override View Drawn(Context context) {
        Option<Factor> aspect = Pictures.Choose(picture => picture.Picture.Size.Bind(size =>
            picture.Registration.IfNone(ImageRegistration.Whole).DisplayExtent(size, picture.Rules.IfNone(Rules)))).Head
            .Bind(static extent => Factor.Validated(extent.X / extent.Y).ToOption());
        return Staged(context, aspect, context.RightToLeft,
            (picture, rendering) => picture.Placed(ImageRegistration.Whole, Rules, rendering, Arrivals, Backing),
            (pictured, dividers, captions) => new Layers(pictured(None).Grown().Cons(dividers + captions)) { BoxSizing = Framed(aspect) }) with {
            Spoken = Accessible.Derived with {
                Role = Shown is ComparisonMode.Difference ? AccessRole.Image : AccessRole.Group,
                Label = context.Format.Culture.TextInfo.Listed(Pictures.Choose(static picture => picture.Name)),
                Orientation = Shown.Along,
            },
        };
    }

    internal static BoxSizing Framed(Option<Factor> aspect)
        => aspect.Map(held => BoxSizing.Content with { Width = Sizing.Fill, Aspect = held }).IfNone(new BoxSizing(Sizing.Fill, Sizing.Fill));

    // --- [MODES]

    internal View Staged(Context context, Option<Factor> aspect, bool mirrors, Func<ComparedPicture, Option<ImageRendering>, View> place, Stage stage) {
        Seq<(Key Key, ComparedPicture Picture)> pictures = Keyed;
        return (Shown, pictures) switch {
            (_, []) => Empty,
            (_, [var only]) => stage(rendering => place(only.Picture, rendering), [], Captioned([only.Picture.Name])),
            (ComparisonMode.SideBySide, _) => Beside(pictures.Map(held =>
                (held.Key, stage(rendering => place(held.Picture, rendering), [], Captioned([held.Picture.Name])))), aspect),
            (ComparisonMode.Difference difference, _) => pictures.Tail is [var single] ? Subtracted(difference, single.Picture)
                : Beside(pictures.Tail.Map(held => (held.Key, Subtracted(difference, held.Picture))), aspect),
            (ComparisonMode.Slices, _) => stage(rendering => Sliced(pictures, Partitioned(context), mirrors, picture => place(picture, rendering)), [], []),
            (ComparisonMode.Wipe wipe, _) => Wiped(wipe, Partitioned(context)),
        };

        View Subtracted(ComparisonMode.Difference difference, ComparedPicture other)
            => stage(rendering => new Layers(place(pictures[0].Picture, rendering).Grown(), new Layers(place(other, rendering).Grown()) {
                Style = ElementStyle.Styled(s_blended, ImageRegistration.Viewport with { Blend = difference.Blend }),
            }.Grown()) { Style = difference.Reading }, [], Captioned([
                from first in pictures[0].Picture.Name from second in other.Name select $"\u2068{first}\u2069 \u2212 \u2068{second}\u2069",
            ]));

        View Wiped(ComparisonMode.Wipe wipe, TrackPartition partition) {
            Seq<(Key Key, ComparedPicture Picture, float Start, float End)> spans = pictures.Zip(partition.Spans)
                .Map(static held => (held.First.Key, held.First.Picture, held.Second.Start, held.Second.End)).Strict();
            return stage(rendering => wipe.Blend.IsSome
                    ? new Layers(place(pictures[^1].Picture, rendering).Grown().Cons(Revealed(spans.Init, rendering))) { Style = ImageRegistration.Isolated }
                    : new Layers(Revealed(spans, rendering)),
                Divided(wipe, partition), Captioned(pictures.Map(static held => held.Picture.Name)));

            Seq<View> Revealed(Seq<(Key Key, ComparedPicture Picture, float Start, float End)> shown, Option<ImageRendering> rendering)
                => shown.Filter(static span => span.End > span.Start).Map<View>(span => new Layers(place(span.Picture, rendering).Grown()) {
                    Key = span.Key,
                    Style = ElementStyle.Styled(s_revealed, ImageRegistration.Viewport with {
                        Blend = wipe.Blend,
                        Shape = new Shape.Placed(s_rectangle, wipe.Along.Spanned(ImageRegistration.Unit, span.Start, span.End - span.Start)),
                    }),
                }.Grown());
        }
    }

    internal TrackPartition Partitioned(Context context) {
        Seq<Key> keys = Keyed.Map(static held => held.Key).Strict();
        return Partition.IfNone(() => Shown switch {
            ComparisonMode.Slices slices => slices.Shared(keys.Count,
                Selection.Of(Choice.Bind(static choice => choice.Chosen) || Chosen).Lead.Bind(key => keys.Position(key)),
                (Hover || context.Hovered.Bind(path => path.Find(key => keys.Exists(held => held == key)))).Bind(key => keys.Position(key))),
            ComparisonMode.Wipe wipe => TrackPartition.FromEdges([0f, .. toSeq(Range(1, int.Max(0, keys.Count - 1))).Map(index =>
                wipe.Edges.At(index - 1).Bind(static edge => edge.Value).Map(static at => (float)at).IfNone((float)index / keys.Count)), 1f]),
            ComparisonMode.SideBySide or ComparisonMode.Difference => TrackPartition.Equal(keys.Count),
        });
    }

    // --- [PIECES]

    private View Beside(Seq<(Key Key, View View)> panes, Option<Factor> aspect)
        => Arranged(panes, TrackPartition.Equal(panes.Count)) with {
            BoxSizing = Framed(aspect.Map(held => Factor.Clamped(Shown.Along.Map(horizontal: (float)held * panes.Count, vertical: (float)held / panes.Count)))),
        };

    private View Sliced(Seq<(Key Key, ComparedPicture Picture)> pictures, TrackPartition partition, bool mirrors, Func<ComparedPicture, View> place)
        => Arranged(pictures.Zip(partition.Spans).Map(held => {
            (float start, float end) = held.Second;
            View slice = ImageView.Projected(place(held.First.Picture), Shown.Along.Spanned(ImageRegistration.Unit,
                mirrors && Shown.Along == PhysicalAxis.Horizontal ? 1f - end : start, end - start)).IfNone(Empty);
            return (held.First.Key, (View)new Layers(slice.Grown().Cons(Captioned([held.First.Picture.Name]))));
        }), partition).Grown();

    private View Arranged(Seq<(Key Key, View View)> pieces, TrackPartition partition) {
        Option<Part.Choose> choice = Choice || Chosen.Map(chosen => new Part.Choose(pieces.Map(static piece => piece.Key).Strict(), chosen));
        HashSet<Key> offered = choice.Map(static choose => toHashSet(choose.Keys)).IfNone([]);
        return choice.Match(Some: choose => choose.Drawn(Row), None: () => Row(static (view, _) => view));

        View Row(Func<View, Key, View> member)
            => new Flex(Shown.Along, pieces.Zip(partition.Widths).Map(held => {
                (Key key, View view) = held.First;
                View faced = Face.Map(face => face(key, view)).IfNone(() => choice.IsSome ? new Layers(view.Grown()) { Style = s_piece } : view);
                return (offered.Contains(key) ? member(faced, key) : faced with { Key = key })
                    .Resized(Shown.Along, new Sizing.Share(Fraction.Clamped(held.Second))).Stretched(Shown.Along.Cross);
            })) { Gap = Gutter };
    }

    // --- [OVERLAYS]

    private Seq<View> Captioned(Seq<Option<string>> names) {
        Vector2 ground = Shown.Along.Map(horizontal: Vector2.UnitY, vertical: Vector2.Zero);
        Seq<Pinned> captions = names.Map((name, index) => name.Map(text => {
            Vector2 at = names.Count is 1 ? UnitPoint.Bottom.Vector : Shown.Along.With(ground, (float)index / (names.Count - 1));
            return new Pinned(at, new Text(text) { Role = TypeRole.Label, MaxLines = 1, Style = StyleRole.OverlayCaption }) { Align = UnitPoint.Clamped(at) };
        })).Somes().Strict();
        return Captions && Face.IsNone && !captions.IsEmpty ? [new Plotted(ImageView.Normalized, captions).Grown()] : [];
    }

    private static Seq<View> Divided(ComparisonMode.Wipe wipe, TrackPartition partition) {
        PhysicalAxis along = wipe.Along;
        PlotPlane.Track plane = new(along, along.Map(horizontal: ImageView.Normalized.X, vertical: ImageView.Normalized.Y));
        bool follows = wipe.FollowsPress && wipe.Edges.Count is 1;
        return partition.Edges.Tail.Init.Map((at, index) => {
            View line = new Mark(new Figure.Path([along.With(Vector2.Zero, at), along.With(Vector2.One, at)])) { Style = StyleRole.Needle };
            return wipe.Edges.At(index).Map(edge => new Part.Drag<Fraction>(edge with { Value = Fraction.Clamped(at) }, Divider(partition.Edges[index], partition.Edges[index + 2])) {
                Ground = Some(CursorShape.Resizing(along)).Filter(_ => follows),
                Span = _ => Some(along.Cross.With(Vector2.Zero, 1f)),
                Face = static (_, _) => new Layers(Empty, new Layers { Style = StyleRole.Handle }) { Align = UnitPoint.Center, Style = s_divider },
            }.Drawn(plane, line)).IfNone(() => new Plotted(plane, new Pinned(plane.Center, line))).Grown();
        }).Strict();

        Grips<Fraction> Divider(float least, float most) {
            Fraction Held(double to) => Fraction.Clamped((float)double.Clamp(to, least, most));
            Grips<Fraction> grips = Grips.Fixed(Lens<Fraction, Vector2>.New(held => along.With(Vector2.Zero, held), to => _ => Held(along.Of(to))));
            return grips with {
                Placed = grips.Placed.Filter(_ => follows),
                Assigned = Some<Func<Fraction, Key, double, Option<Fraction>>>((_, _, to) => double.IsFinite(to) ? Some(Held(to)) : None),
            };
        }
    }
}
