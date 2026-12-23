using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Hosting;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using Rasm.Skia.Typography;
using Rhino.DocObjects;
using SkiaSharp;

namespace Rasm.RhinoCommon.Widgets.Drawing;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record ReadoutRun {
    public sealed record Text(string Content) : ReadoutRun;

    public sealed record Value(Scalar Of, ReadoutFormat Format) : ReadoutRun;

    public sealed record Field(Bound Of, ReadoutFormat Format) : ReadoutRun {
        public Option<char> Accelerator { get; init; }
    }

    public sealed record Displacement : ReadoutRun;

    public Scalar When { get; init; } = 1d;

    public Option<Scalar> Size { get; init; }

    public Scalar Accent { get; init; } = 0d;

    public Scalar Refused { get; init; } = 0d;

    public Option<Font.FontWeight> Weight { get; init; }
}

public sealed record Readout(params Seq<ReadoutRun> Runs) {
    private static readonly ReadoutFormat s_length = Scale.Length.Notation;
    private static readonly ReadoutFormat s_angle = new Notation.Angle();

    public static Readout Of(ReadoutText text) => new(text.Runs);

    public static Readout Of(Scalar value, ReadoutFormat format) => new(new ReadoutRun.Value(value, format));

    public static Readout Length(Scalar value, Option<int> places = default)
        => Of(value, places.Map<ReadoutFormat>(static digits => new ReadoutFormat.Measured(new Notation.Spatial { Places = digits })).IfNone(s_length));

    public static Readout Angle(Scalar value, Option<int> places = default)
        => Of(value, places.Map<ReadoutFormat>(static digits => new ReadoutFormat.Measured(new Notation.Angle { Places = digits })).IfNone(s_angle));

    public static implicit operator Readout(string text) => new(new ReadoutRun.Text(text));

    public static implicit operator Readout(Bound value) => Of($"{value}");

    public static Readout operator +(Readout left, Readout right) => new(left.Runs + right.Runs);

    public Readout Shown(Scalar when) => new(Runs.Map(run => run with { When = run.When * when }).Strict());

    public Readout Sized(Scalar points) => new(Runs.Map(run => run with { Size = points }).Strict());

    public Readout Weighted(Font.FontWeight weight) => new(Runs.Map(run => run with { Weight = weight }).Strict());

    public Readout Accented(Scalar accent) => new(Runs.Map(run => run with { Accent = accent }).Strict());

    public TextMetrics Measure(SolvedTheme theme, WidgetStyle style, ScalarScope? scope = null, Option<float> lineWidth = default, QuantityFormat? format = null) {
        QuantityFormat quantities = format ?? theme.Host.Format;
        (Seq<(ReadoutRun Run, string Text, TextFace Face)> runs, TextFace face, float size) = Lettered(Some(theme), style, scope ?? ScalarScope.Still, quantities);
        return theme.Host.Shaping.Measure(runs.Map(static row => (row.Text, row.Face)), face, size, quantities.Culture, lineWidth);
    }

    internal Option<PlacedReadout> Place(Shaping shaping, Option<SolvedTheme> theme, WidgetAppearance appearance, QuantityFormat format, Point2d anchor,
        LabelPlace place, Option<float> lineWidth = default, float radians = 0f, bool focused = false)
        => Placer(shaping, theme, appearance, format, anchor, lineWidth, radians, focused)(place);

    internal Func<LabelPlace, Option<PlacedReadout>> Placer(Shaping shaping, Option<SolvedTheme> theme, WidgetAppearance appearance, QuantityFormat format,
        Point2d anchor, Option<float> lineWidth = default, float radians = 0f, bool focused = false) {
        WidgetStyle style = appearance.Style;
        ScalarScope scope = appearance.Scope;
        float scale = appearance.Pixels(1d);
        (Seq<(ReadoutRun Run, string Text, TextFace Face)> runs, TextFace face, float size) = Lettered(theme, style, scope, format);
        return anchor.IsValid && scale > 0f && float.IsFinite(radians) && runs.Exists(static row => row.Text.Length > 0) ? Positioned() : static _ => None;

        Func<LabelPlace, Option<PlacedReadout>> Positioned() {
            Seq<(string Text, TextFace Face)> words = runs.Map(static row => (row.Text, row.Face)).Strict();
            (TextMetrics metrics, Action<SKCanvas, Func<int, SKPaint>> draw) = shaping.Layout(words, face, size, format.Culture, lineWidth);
            SKRect box = ContentBounds(metrics);
            SKMatrix oriented = SKMatrix.CreateRotation(radians).PostConcat(SKMatrix.CreateTranslation((float)anchor.X, (float)anchor.Y));
            object key = (shaping, words, face, size, format.Culture, lineWidth);
            Seq<SKColor> colors = runs.Map(row => appearance.LetterColor(row.Run.Accent.Value(scope) > 0d)).Strict();
            Seq<SKRect> underlines = metrics.Runs.Filter(run => runs[run.Ordinal].Run is ReadoutRun.Field { Of.Refused.IsSome: true }
                || runs[run.Ordinal].Run.Refused.Value(scope) > 0d).Map(static run => run.Box).Strict();
            bool shadows = !theme.Exists(static look => look.Host.Choices.Contains(DisplayChoice.LessTransparency));
            return place => {
                SKPoint aligned = Alignment(metrics, box, place);
                SKMatrix transform = oriented.PreConcat(SKMatrix.CreateScaleTranslation(scale, scale,
                    scale * ((float)place.Offset.X - aligned.X), scale * (-(float)place.Offset.Y - aligned.Y)));
                return PlacedReadout.Of(appearance, metrics, box, transform, key, colors, underlines, draw, focused, shadows);
            };
        }
    }

    public static SKRect ContentBounds(TextMetrics text) => SKRect.Union(SKRect.Create(text.Advance), text.InkBounds);

    private static SKPoint Alignment(TextMetrics text, SKRect box, LabelPlace place)
        => new(place.Horizontal switch {
            TextHorizontalAlignment.Center => box.MidX,
            TextHorizontalAlignment.Right => box.Right,
            _ => box.Left,
        }, place.Vertical switch {
            TextVerticalAlignment.Top => 0f,
            TextVerticalAlignment.MiddleOfTop => text.Baselines.Head.IfNone(0f) / 2f,
            TextVerticalAlignment.BottomOfTop => text.Baselines.Head.IfNone(box.Top),
            TextVerticalAlignment.Middle => box.MidY,
            TextVerticalAlignment.MiddleOfBottom => text.Baselines.Last.Map(baseline =>
                (baseline + text.Runs.Last.Filter(run => run.Box.Top <= baseline && baseline <= run.Box.Bottom).Map(static run => run.Box.Top)
                    .IfNone(() => baseline - text.Baselines.Head.IfNone(0f))) / 2f).IfNone(box.Bottom),
            TextVerticalAlignment.Bottom => text.Baselines.Last.IfNone(box.Bottom),
            TextVerticalAlignment.BottomOfBoundingBox => box.Bottom,
        });

    private (Seq<(ReadoutRun Run, string Text, TextFace Face)> Runs, TextFace Face, float Size) Lettered(
        Option<SolvedTheme> theme, WidgetStyle style, ScalarScope scope, QuantityFormat format) {
        TextFace face = theme.Map(static look => look.Host.Face).IfNone(TextFace.Empty)
            .Combine(style.Typeface(WidgetStyle.DefaultFace(theme))) with { Size = None };
        float size = Points(style.FontSize).IfNone(() => theme.Map(static look => look.Typed(TypeRole.Note).Size).IfNone(12f));
        return (WrittenRuns(format, scope).Map(row => {
            TextFace inherited = row.Run is ReadoutRun.Text ? TextFace.Empty : TextFace.Tabular;
            return (row.Run, style.Uppercase.IfNone(noneValue: false) ? row.Text.ToUpper(format.Culture) : row.Text,
                inherited with { Weight = row.Run.Weight.Map(WidgetStyle.FaceWeight), Size = Points(row.Run.Size) });
        }), face, size);

        Option<float> Points(Option<Scalar> value) => value.Map(points => (float)points.Value(scope)).Filter(static points => points is > 0f and < float.PositiveInfinity);
    }

    public string Written(QuantityFormat format, ScalarScope scope)
        => string.Concat(WrittenRuns(format, scope).Map(static row => row.Text));

    private Seq<(ReadoutRun Run, string Text)> WrittenRuns(QuantityFormat format, ScalarScope scope)
        => Runs.Filter(run => run.When.Value(scope) > 0d).Choose(run => (run switch {
            ReadoutRun.Text { Content: var content } => Some(content),
            ReadoutRun.Value { Of: var value, Format: var shown } => shown.Written(format, value.Value(scope)),
            ReadoutRun.Field { Of: var value, Format: var shown } => shown.Written(format, scope.Component(value, 0)),
            ReadoutRun.Displacement => scope.Displacement.Bind(reading => reading.Format.Written(format, reading.Value)),
        }).Map(text => (Run: run, Text: text)));
}

internal sealed record PlacedReadout(System.Drawing.RectangleF Bounds, System.Drawing.Rectangle Raster, object Key, Action<SKCanvas> Draw,
    Func<Point2d, float, bool> Contains) {
    internal static Option<PlacedReadout> Of(WidgetAppearance appearance, TextMetrics metrics, SKRect box, SKMatrix transform, object text,
        Seq<SKColor> colors, Seq<SKRect> underlines, Action<SKCanvas, Func<int, SKPaint>> glyphs, bool focused, bool shadows) {
        WidgetStyle style = appearance.Style;
        Vector2d inset = style.Inset.IfNone(Vector2d.Zero);
        SKColor fill = appearance.Fill.Map(Pigment).IfNone(SKColors.Transparent);
        SKColor stroke = appearance.Stroke.Map(Pigment).IfNone(SKColors.Transparent);
        SKColor halo = appearance.Halo.Map(Pigment).IfNone(SKColors.Transparent);
        float spread = halo.Alpha > 0 ? appearance.Pixels(style.HaloWidth.IfNone(0d)) : 0f;
        float width = stroke.Alpha > 0 ? appearance.Width : 0f;
        float scale = appearance.Pixels(1d);
        Corners corners = style.Corners.IfNone(default(Corners));
        SKRect panel = transform.MapRect(SKRect.Inflate(box, (float)inset.X, (float)inset.Y));
        float focus = focused && (width > 0f || spread > 0f) ? appearance.Pixels(style.Inner.Map(distance => distance.Value(appearance.Scope)).IfNone(0d)) : 0f;
        Seq<(SKColor Color, float Outset, float? Width)> brushes = panel.IsEmpty ? [] : Seq<(SKColor Color, float Outset, float? Width)>(
            (halo, spread, spread > 0f ? width + 2f * spread : 0f), (fill, 0f, null), (stroke, 0f, width),
            (halo, focus + spread, focus > 0f && spread > 0f ? width + 2f * spread : 0f), (stroke, focus, focus > 0f ? width : 0f))
            .Filter(static brush => brush.Color.Alpha > 0 && brush.Width is null or > 0f).Strict();
        SKColor accent = appearance.LetterColor(accented: true);
        Seq<SKRect> rules = accent.Alpha > 0 ? underlines : [];
        Seq<SKRect> struck = rules.Map(static row => new SKRect(row.Left, row.Bottom, row.Right, row.Bottom + 2f)).Strict();
        bool lettered = colors.Exists(static color => color.Alpha > 0);
        SKRect ink = struck.Fold(lettered ? metrics.InkBounds : SKRect.Empty, SKRect.Union);
        Seq<SKRect> glyphsHit = metrics.Runs.Choose(run => Conversions.Present(colors[run.Ordinal].Alpha > 0, SKRect.Intersect(run.Box, metrics.InkBounds)))
            + struck;
        SKRect bounds = brushes.Fold(transform.MapRect(ink), (box, brush) => SKRect.Union(box, Outlined(panel, brush.Outset + brush.Width.GetValueOrDefault() / 2f)));
        Option<(SKColor Color, SKPoint Offset, float Sigma)> shadow = style.Shadow.Filter(cast => shadows && !brushes.IsEmpty && fill.Alpha > 0 && cast.Alpha > 0d)
            .Map(cast => (appearance.ShadowColor(cast), new SKPoint((float)cast.Offset.X * scale, (float)cast.Offset.Y * scale),
                SKMaskFilter.ConvertRadiusToSigma(appearance.Pixels(cast.Blur)))).Filter(static cast => cast.Item1.Alpha > 0);
        SKRectI pixels = SKRectI.Ceiling(shadow.Map(cast => {
            SKRect spread = SKRect.Inflate(panel, 3f * cast.Sigma, 3f * cast.Sigma);
            spread.Offset(cast.Offset);
            return SKRect.Union(bounds, spread);
        }).IfNone(bounds), outwards: true);
        SKRect local = SKRect.Create(panel.Left - pixels.Left, panel.Top - pixels.Top, panel.Width, panel.Height);
        SKMatrix at = transform.PostConcat(SKMatrix.CreateTranslation(-pixels.Left, -pixels.Top));
        object key = (text, at, colors, rules, accent, brushes, scale, corners, local, shadow, pixels.Size);
        return Conversions.Present(transform.TryInvert(out SKMatrix inverse) && pixels is { Width: > 0, Height: > 0 }, new PlacedReadout(
            new System.Drawing.RectangleF(bounds.Left, bounds.Top, bounds.Width, bounds.Height), new System.Drawing.Rectangle(pixels.Left, pixels.Top, pixels.Width, pixels.Height),
            key, DrawAt, (point, radius) => Hit(point, radius, inverse)));

        void DrawAt(SKCanvas canvas) {
            using SKAutoCanvasRestore restored = new(canvas);
            using SKPaint paint = new() { IsAntialias = true };
            using SKRoundRect border = new();
            shadow.Iter(cast => {
                using SKAutoCanvasRestore restoredShadow = new(canvas);
                using SKMaskFilter? blur = cast.Sigma > 0f ? SKMaskFilter.CreateBlur(SKBlurStyle.Normal, cast.Sigma) : null;
                canvas.Translate(cast.Offset);
                paint.Color = cast.Color;
                paint.MaskFilter = blur;
                canvas.DrawRoundRect(Outline(border, local, 0f), paint);
                paint.MaskFilter = null;
            });
            brushes.Iter(brush => {
                Brush(paint, brush);
                canvas.DrawRoundRect(Outline(border, local, brush.Outset), paint);
            });
            paint.Style = SKPaintStyle.Fill;
            canvas.Concat(in at);
            glyphs(canvas, ordinal => {
                paint.Color = colors[ordinal];
                return paint;
            });
            paint.Color = accent;
            paint.StrokeWidth = 2f;
            rules.Iter(row => canvas.DrawLine(row.Left, row.Bottom + 1f, row.Right, row.Bottom + 1f, paint));
        }

        bool Hit(Point2d point, float radius, SKMatrix inverse) {
            SKPoint pixel = new((float)point.X, (float)point.Y);
            SKPoint localInk = inverse.MapPoint(pixel);
            return Outlined(bounds, radius).Contains(pixel)
                && (glyphsHit.Exists(box => !box.IsEmpty && Outlined(box, radius / scale).Contains(localInk))
                    || brushes.Exists(brush => Held(brush, pixel, radius)));
        }

        bool Held((SKColor Color, float Outset, float? Width) brush, SKPoint point, float radius) {
            using SKRoundRect outline = new();
            using SKPathBuilder path = new();
            path.AddRoundRect(Outline(outline, panel, brush.Outset + (brush.Width is null ? radius : 0f)), SKPathDirection.Clockwise);
            using SKPath boundary = path.Detach();
            using SKPaint inkStyle = new();
            Brush(inkStyle, (brush.Color, brush.Outset, brush.Width + 2f * radius));
            using SKPathBuilder filled = new();
            return brush.Width is null ? boundary.Contains(point.X, point.Y) : inkStyle.GetFillPath(boundary, filled) && Contains(filled.Detach(), point);
        }

        SKRoundRect Outline(SKRoundRect contour, SKRect box, float outset) {
            SKPoint Radius(float corner) => new(scale * corner + outset, scale * corner + outset);
            contour.SetRectRadii(Outlined(box, outset),
                [Radius(corners.TopLeft), Radius(corners.TopRight), Radius(corners.BottomRight), Radius(corners.BottomLeft)]);
            return contour;
        }

        static bool Contains(SKPath path, SKPoint point) {
            using SKPath owned = path;
            return owned.Contains(point.X, point.Y);
        }

        static void Brush(SKPaint paint, (SKColor Color, float Outset, float? Width) brush)
            => (paint.Color, paint.Style, paint.StrokeWidth) = (brush.Color, brush.Width is not null ? SKPaintStyle.Stroke : SKPaintStyle.Fill, brush.Width.GetValueOrDefault());

        static SKRect Outlined(SKRect box, float extent) => SKRect.Inflate(box, extent, extent);
    }

    internal static SKColor Pigment(System.Drawing.Color color) => new(color.R, color.G, color.B, color.A);
}

[InterpolatedStringHandler]
public ref struct ReadoutText {
    private static readonly ReadoutFormat s_plain = Scale.Free.Notation;
    private static readonly ReadoutRun s_comma = new ReadoutRun.Text(", ");

    public ReadoutText(int _, int __) : this() { }

    internal Seq<ReadoutRun> Runs { readonly get; private set; }

    public void AppendLiteral(string text) => Runs = Runs.Add(new ReadoutRun.Text(text));

    [OverloadResolutionPriority(1)]
    public void AppendFormatted(Bound value)
        => Runs += BoundComponents.For(value)
            .Map(codec => codec.Rows.Map((row, index) => (ReadoutRun)new ReadoutRun.Value(value.Number(index), row.Format)).Intersperse(s_comma))
            .IfFail(_ => value.Text.Map<ReadoutRun>(static text => new ReadoutRun.Text(text)).ToSeq());

    public void AppendFormatted(string text) => AppendLiteral(text);

    public void AppendFormatted(Readout value) => Runs += value.Runs;

    public void AppendFormatted(Scalar value) => Runs = Runs.Add(new ReadoutRun.Value(value, FormatOf(value).IfNone(s_plain)));

    private static Option<ReadoutFormat> FormatOf(Scalar scalar)
        => scalar switch {
            Scalar.Read { Of: var bound, Component: var component } => BoundComponents.For(bound).ToOption().Bind(codec => codec.Rows.At(component).Map(static row => row.Format)),
            Scalar.Applied { Left: var left, Right: var right } => FormatOf(left) || FormatOf(right),
            Scalar.Constant or Scalar.Pane or Scalar.Placed or Scalar.PointAt or Scalar.Projected or Scalar.Proximity or Scalar.State or Scalar.Seen or Scalar.Taken or Scalar.Uniform
                or Scalar.ViewportPoint or Scalar.StateWeight => None,
        };
}

public closed record ReadoutFormat {
    public sealed record Measured(Notation Notation) : ReadoutFormat;

    public sealed record Split(params Seq<SplitPiece> Pieces) : ReadoutFormat;

    public sealed record Named(Seq<string> Labels) : ReadoutFormat;

    public static implicit operator ReadoutFormat(Notation notation) => new Measured(notation);

    public static Seq<SplitPiece> Clock { get; } = [
        new SplitPiece(NodaTime.Duration.FromHours(1).TotalMinutes, ":"),
        new SplitPiece(NodaTime.Duration.FromMinutes(1).TotalSeconds, ":"),
    ];

    internal Option<string> Written(QuantityFormat format, double value)
        => Conversions.Present(value).Bind(at => this switch {
            Measured { Notation: var notation } => Some(format.Write(notation, at)),
            Named { Labels: var labels } => labels.Nearest(at),
            Split { Pieces: var pieces } => Some(Pieced(format, at, pieces)),
        });

    private static string Pieced(QuantityFormat format, double value, Seq<SplitPiece> pieces) {
        double rounded = double.Round(value, MidpointRounding.AwayFromZero);
        (string text, double rest) = pieces.FoldBack((Text: "", Carry: double.Abs(rounded)), (held, piece) => (
            Text: string.Concat(piece.Separator, double.Floor(held.Carry % piece.Radix).ToString("F0", format.Culture).PadLeft(piece.Padding, '0'), held.Text),
            Carry: double.Floor(held.Carry / piece.Radix)));
        return string.Concat(rounded < 0d ? format.Culture.NumberFormat.NegativeSign : "", rest.ToString("F0", format.Culture), text);
    }
}

public sealed record SplitPiece {
    public SplitPiece(double radix, string separator) => (Radix, Separator) = (radix, separator);

    public double Radix { get; init => field = Fault.Unless(double.IsFinite(value) && value > 0d, RhinoReason.OutOfRange, value).Map(_ => value).ThrowIfFail(); }

    public string Separator { get; init; }

    public Option<int> Digits {
        get;
        init => field = value.Traverse(static digits => Fault.Unless(digits >= 0, RhinoReason.OutOfRange, digits).Map(_ => digits)).As().ThrowIfFail();
    }

    internal int Padding => Digits.IfNone(() => int.Max(0, (int)double.Ceiling(double.Log10(Radix))));
}
