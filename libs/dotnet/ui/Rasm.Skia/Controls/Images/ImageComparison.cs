using System.Numerics;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Figures;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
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

    internal View Placed(ImageRegistration registration, ImageRules rules, Option<ImageRendering> rendering, Option<ElementStyle> backing = default) {
        ImageRules held = Rules.IfNone(rules);
        return Registration.IfNone(registration).Place(Picture, held with { Rendering = rendering.IfNone(held.Rendering) }, backing);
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
                Filters = FilterEffect.Css.Chain((FilterFunction.Brightness, (float)Gain)) + Scale.Map(s_scaled).ToSeq(),
            });
    }

    public sealed record Slices : ComparisonMode {
        public Fraction HoveredShare { get; init; } = Fraction.Create(0.55f);
        public Option<Fraction> ChosenShare { get; init; }
        public Fraction LeastShare { get; init; }

        internal TrackPartition Shared(Seq<Key> keys, Option<Key> chosen, Option<int> focus) {
            int count = keys.Count;
            float least = float.Min(1f / count, LeastShare);
            float most = float.Max(least, 1f - (count - 1) * least);
            return (from share in ChosenShare
                    from anchor in chosen.Bind(key => keys.Position(key))
                    let held = float.Clamp(share, least, most)
                    let hover = float.Max(HoveredShare, (1f - held) / (count - 1))
                    select TrackPartition.FromWidths(TrackSize.Distributed(keys.Map((_, index) => anchor == index ? new TrackSize(held)
                        : focus == Some(index) ? new TrackSize(hover, Floor: least, Tier: 0) : new TrackSize(least, Weight: 1f)), 1f)))
                .IfNone(() => focus.Map(index => TrackPartition.Focused(count, index, Fraction.Clamped(float.Min(HoveredShare, most))))
                    .IfNone(() => TrackPartition.Equal(count)));
        }
    }

    private static readonly StyleRole s_measured = new();
    private static readonly SKBlender s_difference = SKBlender.CreateBlendMode(SKBlendMode.Difference);

    private static readonly Func<ColorRamp, FilterEffect> s_scaled = memo<ColorRamp, FilterEffect>(static ramp => FilterEffect.Runtime.Validated(
        """
        uniform shader ramp;
        uniform float2 size;
        half4 main(half4 color) {
            float level = color.a > 0.0 ? max(color.r, max(color.g, color.b)) / color.a : 0.0;
            return ramp.eval(float2(clamp(level, 0.0, 1.0) * size.x, 0.0)) * color.a;
        }
        """, children: [("ramp", new Paint.Gradient(ramp, new GradientShape.Linear(0f)))]).ThrowIfFail());

    public PhysicalAxis Along { get; init; } = PhysicalAxis.Horizontal;

    internal bool Pieces => this is SideBySide or Slices;
    internal StyleLength Gutter => this is Slices ? new StyleLength(1f) : Gap.Cell;

    internal int Panes(int count) => this switch {
        SideBySide => count,
        Difference => int.Max(1, count - 1),
        Slices or Wipe => 1,
    };
}

public sealed record ImageComparison(params Seq<ComparedPicture> Pictures) : View.Component {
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

    public override View Build(BuildContext context) => Build(context, identity, None).Stage;

    internal (View Stage, TrackPartition Partition) Build(BuildContext context, Func<TrackPartition, TrackPartition> sample,
        Option<(Interaction.Choose Choice, Func<Key, float, View, View> Face)> tiles) {
        Option<Factor> aspect = Pictures.Choose(picture => picture.Picture.Size.Bind(size =>
            picture.Registration.IfNone(ImageRegistration.Whole).DisplayExtent(size, picture.Rules.IfNone(Rules)))).Head
            .Bind(static extent => Factor.Validated(extent.X / extent.Y).ToOption());
        (View view, TrackPartition partition) = Compose(context, aspect, context.RightToLeft,
            (picture, rendering) => picture.Placed(ImageRegistration.Whole, Rules, rendering, Backing),
            (pictured, dividers, captions) => new Layers(pictured(None).Grown().Cons(dividers + captions)) { BoxSizing = Framed(aspect) },
            sample, tiles.Filter(_ => Shown.Pieces));
        return (view with {
            Accessibility = new() {
                Role = Shown is ComparisonMode.Difference ? AccessibilityRole.Image : AccessibilityRole.Group,
                Label = context.Format.Listed(Pictures.Choose(static picture => picture.Name)),
                Orientation = Shown.Along,
            },
        }, partition);
    }

    internal static BoxSizing Framed(Option<Factor> aspect)
        => aspect.Map(static held => BoxSizing.Content with { Width = Sizing.Fill, Aspect = held }).IfNone(new BoxSizing(Sizing.Fill, Sizing.Fill));

    // --- [MODES]

    internal (View Stage, TrackPartition Partition) Compose(BuildContext context, Option<Factor> aspect, bool mirrors, Func<ComparedPicture, Option<ImageRendering>, View> place,
        Func<Func<Option<ImageRendering>, View>, Seq<View>, Seq<View>, View> stage, Func<TrackPartition, TrackPartition> sample,
        Option<(Interaction.Choose Choice, Func<Key, float, View, View> Face)> tiles = default) {
        Seq<(Key Key, ComparedPicture Picture)> pictures = Pictures.Map(static (picture, index) => (picture.Key.IfNone(() => new Key.Ordinal((uint)index)), picture)).Strict();
        Seq<Key> keys = pictures.Map(static picture => picture.Key).Strict();
        TrackPartition partition = sample((Shown, keys.Count) switch {
            (ComparisonMode.Slices slices, > 1) => slices.Shared(keys, Selection.Of(tiles.Bind(static tile => tile.Choice.Chosen) || Chosen).Lead,
                Hover.Match(Some: key => keys.Position(key), None: () => context.Hovered.Bind(path => path.Choose(key => keys.Position(key)).Head))),
            (ComparisonMode.Wipe wipe, > 1) => TrackPartition.FromEdges(Fraction.Partition(keys.Count + 1)
                .Map((at, index) => (float)(index is 0 ? at : wipe.Edges.At(index - 1).Bind(static edge => edge.Value).IfNone(at)))),
            (ComparisonMode.SideBySide or ComparisonMode.Difference, _) or (_, <= 1) => TrackPartition.Equal(keys.Count),
        });
        View content = (Shown, pictures) switch {
            (_, []) => Empty,
            (_, [var only]) when tiles.IsNone => Single(only.Picture),
            (ComparisonMode.SideBySide, _) => Beside(pictures, Single, partition),
            (ComparisonMode.Difference difference, _) => Beside(pictures.Tail, other => Subtracted(difference, other), TrackPartition.Equal(Shown.Panes(keys.Count))),
            (ComparisonMode.Slices or ComparisonMode.Wipe, _) => Divisions(),
        };
        return (content, partition);

        Seq<View> Names(params Seq<Option<string>> names) => Captions && tiles.IsNone ? Captioned(Shown.Along, names) : [];
        View Single(ComparedPicture picture) => stage(rendering => place(picture, rendering), [], Names(picture.Name));

        View Beside(Seq<(Key Key, ComparedPicture Picture)> panes, Func<ComparedPicture, View> show, TrackPartition widths)
            => panes is [var pane] && tiles.IsNone ? show(pane.Picture) : Tiled(panes.Map(held => (held.Key, show(held.Picture))), widths, tiles) with {
                BoxSizing = Framed(aspect.Map(held => Factor.Clamped(Shown.Along.Map(horizontal: (float)held * panes.Count, vertical: (float)held / panes.Count)))),
            };

        View Subtracted(ComparisonMode.Difference difference, ComparedPicture other)
            => stage(rendering => new Layers(place(pictures[0].Picture, rendering).Grown(), new Layers(place(other, rendering).Grown()) {
                Style = ElementStyle.Styled(s_blended, ImageRegistration.Viewport with { Blend = difference.Blend }),
            }.Grown()) { Style = difference.Reading }, [], Names(
                from first in pictures[0].Picture.Name from second in other.Name select $"\u2068{first}\u2069 \u2212 \u2068{second}\u2069"));

        View Divisions() {
            bool reversed = Shown is ComparisonMode.Slices && mirrors && Shown.Along == PhysicalAxis.Horizontal;
            Seq<(Key Key, ComparedPicture Picture, SKRect Bounds)> pieces = pictures.Zip(partition.Spans, (held, span) =>
                (held.Key, held.Picture, Shown.Along.Spanned(ImageFit.Unit, reversed ? 1f - span.End : span.Start, span.End - span.Start))).Strict();
            if (Shown is not ComparisonMode.Wipe wipe)
                return stage(rendering => Tiled(pieces.Map(piece => {
                    View slice = ImageView.Projected(place(piece.Picture, rendering), piece.Bounds).IfNone(Empty);
                    return (piece.Key, (View)new Layers(slice.Grown().Cons(Names(piece.Picture.Name))));
                }), partition, tiles).Grown(), [], []);

            Seq<(Key Key, ComparedPicture Picture, SKRect Bounds)> shown = wipe.Blend.IsSome ? pieces.Init : pieces;
            return stage(rendering => wipe.Blend.IsSome
                    ? new Layers(place(pictures[^1].Picture, rendering).Grown().Cons(Revealed(rendering))) { Style = ImageRegistration.Isolated }
                    : new Layers(Revealed(rendering)),
                Divided(wipe, partition), Names(pictures.Map(static held => held.Picture.Name)));

            Seq<View> Revealed(Option<ImageRendering> rendering)
                => shown.Filter(static span => Figure.HasArea(span.Bounds)).Map(span => new Layers(place(span.Picture, rendering).Grown()) {
                    Key = span.Key,
                    Style = ElementStyle.Styled(s_revealed, ImageRegistration.Viewport with { Blend = wipe.Blend, Shape = new Shape.Placed(s_rectangle, span.Bounds) }),
                }.Grown());
        }
    }

    // --- [PIECES]

    private View Tiled(Seq<(Key Key, View View)> pieces, TrackPartition partition, Option<(Interaction.Choose Choice, Func<Key, float, View, View> Face)> tiles) {
        Option<Interaction.Choose> choice = tiles.Map(static tile => tile.Choice) || Chosen.Map(chosen => new Interaction.Choose(pieces.Map(static piece => piece.Key).Strict(), chosen));
        return choice.Match(Some: choose => choose.Drawn(Row), None: () => Row(static (view, key) => view with { Key = key }));

        View Row(Func<View, Key, View> member)
            => new Flex(Shown.Along, pieces.Zip(partition.Widths).Map(held => {
                (Key key, View view) = held.First;
                View faced = tiles.Map(tile => tile.Face(key, held.Second, view)).IfNone(() => choice.IsSome ? new Layers(view.Grown()) { Style = s_piece } : view);
                return (choice.ForAll(choose => choose.Members.Value.Contains(key)) ? member(faced, key) : faced with { Key = key })
                    .Resized(Shown.Along, new Sizing.Share(Fraction.Clamped(held.Second))).Stretched(Shown.Along.Cross);
            })) { Gap = Spacing.IfNone(Shown.Gutter) };
    }

    // --- [OVERLAYS]

    internal static Seq<View> Captioned(PhysicalAxis along, params Seq<Option<string>> names) {
        Vector2 ground = along.Map(horizontal: Vector2.UnitY, vertical: Vector2.Zero);
        Seq<Positioned> captions = names.Choose((index, name) => name.Map(text => {
            Vector2 at = names.Count is 1 ? UnitPoint.Bottom.Vector : along.With(ground, (float)index / (names.Count - 1));
            return new Positioned(at, new Text(text) { Role = TypeRole.Label, MaxLines = 1, Style = StyleRole.OverlayCaption }) { Align = UnitPoint.Clamped(at) };
        })).Strict();
        return captions.IsEmpty ? [] : [new Plotted(ImageView.Plane, captions).Grown()];
    }

    private static Seq<View> Divided(ComparisonMode.Wipe wipe, TrackPartition partition) {
        PhysicalAxis along = wipe.Along;
        PlotPlane.Track plane = new(along, along.Map(horizontal: ImageView.Plane.X, vertical: ImageView.Plane.Y));
        bool follows = wipe.FollowsPress && wipe.Edges.Count is 1;
        return partition.Edges.Tail.Init.Map((at, index) => {
            View line = new Mark(Figure.Grid.At(along, at)) { Style = StyleRole.Needle };
            return wipe.Edges.At(index).Map(edge => new Interaction.Drag<Fraction>(edge with { Value = Fraction.Clamped(at) }, Divider(partition.Edges[index], partition.Edges[index + 2])) {
                Ground = Some(CursorShape.Resizing(along)).Filter(_ => follows),
                Span = _ => Some(along.Cross.With(Vector2.Zero, 1f)),
                Face = static (_, _) => new Layers(Empty, new Layers { Style = StyleRole.Handle }) { Align = UnitPoint.Center, Style = s_divider },
            }.Drawn(plane, line)).IfNone(() => new Plotted(plane, line)).Grown();
        }).Strict();

        Grips<Fraction> Divider(float least, float most) {
            Grips<Fraction> grips = Grips.Fixed(Lens<Fraction, Vector2>.New(held => along.With(Vector2.Zero, held), to => _ => Fraction.Clamped(float.Clamp(along.Of(to), least, most))));
            return grips with { Placed = grips.Placed.Filter(_ => follows) };
        }
    }
}
