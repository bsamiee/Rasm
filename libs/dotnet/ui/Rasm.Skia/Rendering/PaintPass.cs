using Rasm.Skia.Editing;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Plotting;
using Rasm.Skia.Styling;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.Skia.Rendering;

internal sealed record PaintContext(SKMatrix Device) {

    // --- [PLACEMENT]

    internal HashMap<StyleState, float> Tones { get; init; }
    internal Option<PlotFrame> Plot { get; init; }
    internal Seq<Unicolour> Series { get; init; }

    internal float Scale => Device.MapRadius(1f);

    internal SKPoint Snapped(SKPoint shift)
        => Device switch {
            { SkewX: 0f, SkewY: 0f, Persp0: 0f, Persp1: 0f, ScaleX: not 0f, ScaleY: not 0f }
                => new SKPoint(MathF.Round(shift.X * Device.ScaleX, MidpointRounding.ToEven) / Device.ScaleX, MathF.Round(shift.Y * Device.ScaleY,
                    MidpointRounding.ToEven) / Device.ScaleY),
            _ => shift,
        };

    internal PaintContext Translated(SKPoint at)
        => this with { Device = Device.PreConcat(SKMatrix.CreateTranslation(at.X, at.Y)), Plot = Plot.Map(plot => plot.Translated(new SKPoint(-at.X, -at.Y))) };

    internal Pen Pen(RoleStyle style) => new(style[StyleLength.Stroke], style[StyleLength.Spacing]) { Device = Device, Icon = style[StyleLength.Icon] };

    // --- [COLORS]

    internal Option<SKColorF> Color(ColorValue value, LayoutNode layout)
        => Tones switch {
            { IsEmpty: true } => Painted(layout, layout.Style, value),
            var tones => tones.AsIterable().ToSeq().Map(tone => (Style: Toned(layout, tone.Key), Weight: tone.Value))
                .Add((layout.Style, Weight: float.Max(0f, 1f - tones.Values.Sum(static tone => tone))))
                .Filter(static held => held.Weight > 0f)
                .Traverse(held => Painted(layout, held.Style, value).Map(color => (Color: color.ToUnicolour(), held.Weight))).As()
                .Bind(static colors => colors.Head.Map(first => colors.Tail.Fold(first, static (sum, next) =>
                    (sum.Color.Mix(next.Color, ColourSpace.Oklab, next.Weight / (sum.Weight + next.Weight)), sum.Weight + next.Weight)).Color.ToSKColorF())),
        };

    internal Option<SKColorF> Lead(LayoutNode layout) => (layout.Style.Strokes.Head.Map(static stroke => stroke.Color) || layout.Style.Solid).Bind(value => Color(value, layout));

    private static RoleStyle Toned(LayoutNode layout, StyleState tone) => layout.Cascade.Resolve(layout.Style.Role, layout.Style.Phase.Marks.TryAdd(tone));

    private Option<SKColorF> Painted(LayoutNode layout, RoleStyle style, ColorValue value)
        => style.Color(value, layout.View.Style.Series.Bind(series => series.Color
                || series.Value.Bind(at => style.Cascaded.Scale.Bind(ramp => ramp.Valued(at)))
                || style.Cascaded.Palette.Bind(palette => palette.Count switch {
                    0 => None,
                    var count => palette.At((int)(series.Ordinal % (uint)count)),
                })
                || Series.At((int)series.Ordinal).Map(static color => (ColorValue)new ColorValue.Fixed(color))));
}

internal sealed record PaintPass(PaintCache Cache, ResourceLease Resources, Painting Painting, PaintAssets Assets) {
    internal Option<(Option<SKImage> Image, SKRect Frame, SKMatrix Device)> Backdrop { get; init; }
    internal Option<SKMatrix> RecordingDevice { get; init; }

    internal HashSet<Seq<Key>> Moving { get; } = toHashSet(Painting.Shifts.Keys.ToSeq().Bind(static path => path.Inits));

    internal SKMatrix DeviceOf(SKCanvas canvas)
        => RecordingDevice.Fold(canvas.TotalMatrix, static (local, device) => device.PreConcat(local));

    internal NodaTime.Duration Time(LayoutNode layout) => layout.Style.Motion == MotionLevel.Full ? Painting.Now : NodaTime.Duration.Zero;

    internal PaintContext Context(SKMatrix device) => new(device) { Series = Assets.Series };

    internal Option<LoadedArtwork> Art(LayoutNode layout, Icon.Art icon) => Assets.Art.Find((layout, icon));

    internal Option<SKPicture> ArtFrame(LayoutNode layout, Icon.Art icon)
        => Art(layout, icon).Bind(media => Cache.ArtFrame(Resources, media, Time(layout)));

    internal Option<SKPoint> PointerAt(LayoutNode layout) => Painting.Pointer.Filter(held => held.Path == layout.Path).Map(static held => held.At);

    internal Option<Outline> Outlined(LayoutNode layout, SKRect frame, float offset) => Outline.Keyed(Cache.Outlines, Resources, OutlineKey.Of(layout.Style.Shape, layout, frame, offset)).ToOption();
}
