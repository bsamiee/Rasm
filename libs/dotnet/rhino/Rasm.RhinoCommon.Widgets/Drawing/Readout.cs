using System.ComponentModel;
using System.Globalization;
using System.Runtime.CompilerServices;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.RhinoCommon.Documents;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using Rasm.Typography;
using Rhino.DocObjects;
using SkiaSharp;

namespace Rasm.RhinoCommon.Widgets.Drawing;

// --- [TYPES] ---------------------------------------------------------------------------

internal closed record ReadoutRun {
    internal sealed record Text(string Content) : ReadoutRun;
    internal sealed record Value(Scalar Of, ReadoutFormat Format) : ReadoutRun;
    internal sealed record Field(Bound Of, ReadoutFormat Format) : ReadoutRun {
        internal Option<char> Accelerator { get; init; }
    }
    internal sealed record Displacement : ReadoutRun;

    internal Scalar When { get; init; } = 1d;
    internal Option<Scalar> Size { get; init; }
    internal Scalar Accent { get; init; } = 0d;
    internal Scalar Refused { get; init; } = 0d;
    internal Option<Font.FontWeight> Weight { get; init; }
    internal Option<CultureInfo> Language { get; init; }
}

[Description("Words and live numbers in one text. Numbers take the units and the language of the document, and words the plug-in's own table, where a sentence stands with {0}, {1} for its values")]
public sealed record Readout {
    private static readonly ReadoutFormat s_length = Scale.Length.Notation;
    private static readonly ReadoutFormat s_angle = new Notation.Angle();

    public Readout() { }

    internal Readout(params Seq<ReadoutRun> runs) => Runs = runs;

    internal Seq<ReadoutRun> Runs { get; }

    [Description("Values a person types into, first to last")]
    public Seq<Bound> Fields => toSeq(Runs.OfType<ReadoutRun.Field>().Select(static run => run.Of));

    // --- [CONTENT]

    public static Readout Of(ReadoutText text) => new(text.Runs);

    public static Readout Of(Scalar value, ReadoutFormat format) => new(new ReadoutRun.Value(value, format));

    [Description("A value a person types into after a click on it, or after the key while the pointer is on its part")]
    public static Readout Field(Bound of, ReadoutFormat? format = null, char? accelerator = null)
        => new(new ReadoutRun.Field(of, format ?? of.Rows.ToOption().Bind(static rows => rows.Head).Map(static row => row.Format).IfNone(ReadoutFormat.Plain)) { Accelerator = Optional(accelerator) });

    [Description("How far the drag that is under way has moved the values it holds")]
    public static Readout Displacement { get; } = new(new ReadoutRun.Displacement());

    public static Readout Length(Scalar value, Option<int> places = default)
        => Of(value, places.Map<ReadoutFormat>(static digits => new ReadoutFormat.Measured(new Notation.Spatial { Places = digits })).IfNone(s_length));

    public static Readout Angle(Scalar value, Option<int> places = default)
        => Of(value, places.Map<ReadoutFormat>(static digits => new ReadoutFormat.Measured(new Notation.Angle { Places = digits })).IfNone(s_angle));

    public static implicit operator Readout(string text) => new(new ReadoutRun.Text(LocalText.Of(text).Local));

    public static implicit operator Readout(Bound value) => Of($"{value}");

    public static Readout operator +(Readout left, Readout right) => new(left.Runs + right.Runs);

    // --- [APPEARANCE]

    private Readout Each(Func<ReadoutRun, ReadoutRun> change) => new(Runs.Map(change).Strict());

    public Readout Shown(Scalar when) => Each(run => run with { When = run.When * when });

    public Readout Sized(Scalar points) => Each(run => run with { Size = points });

    public Readout Weighted(Font.FontWeight weight) => Each(run => run with { Weight = weight });

    [Description("Written in the stroke color of the style in place of its ink")]
    public Readout Accented(Scalar accent) => Each(run => run with { Accent = accent });

    [Description("Underlined as a value that was refused")]
    public Readout Refused(Scalar refused) => Each(run => run with { Refused = refused });

    [Description("Writes the numbers in the digits and units of a language in place of that of the document, as to give one width in two")]
    public Readout In(CultureInfo language) => Each(run => run with { Language = Some(language) });

    [Description("Changes the numbers alone, as to write them larger than the words around them")]
    public Readout Numbers(Func<Readout, Readout> change) => new(Runs.Bind(run => run is ReadoutRun.Text ? Seq(run) : change(new Readout(run)).Runs).Strict());

    // --- [LAYOUT]

    public TextLayout Measure(SolvedTheme theme, WidgetStyle style, Option<float> lineWidth = default, QuantityFormat? format = null) {
        QuantityFormat quantities = format ?? theme.Host.Format;
        (Seq<(ReadoutRun Run, TextRun Written)> runs, TextStyle textStyle) = Lettered(Some(theme), style, ScalarScope.Still, quantities);
        return theme.Host.Fonts.Layout(runs.Map(static row => row.Written), textStyle, quantities.Culture, width: lineWidth.IfNone(float.PositiveInfinity));
    }

    internal Func<LabelPlace, Option<PlacedReadout>> Placer(FontCatalog fonts, Option<SolvedTheme> theme, WidgetAppearance appearance, QuantityFormat format,
        Point2d anchor, Option<float> lineWidth = default, float radians = 0f, bool focused = false) {
        WidgetStyle style = appearance.Style;
        ScalarScope scope = appearance.Scope;
        float scale = appearance.Pixels(1d);
        (Seq<(ReadoutRun Run, TextRun Written)> runs, TextStyle textStyle) = Lettered(theme, style, scope, format);
        return anchor.IsValid && scale > 0f && float.IsFinite(radians) && runs.Exists(static row => row.Written.Text.Length > 0) ? Positioned() : static _ => None;

        Func<LabelPlace, Option<PlacedReadout>> Positioned() {
            Seq<TextRun> words = runs.Map(static row => row.Written).Strict();
            TextLayout letters = fonts.Layout(words, textStyle, format.Culture, width: lineWidth.IfNone(float.PositiveInfinity));
            SKRect box = letters.Bounds;
            SKMatrix oriented = SKMatrix.CreateRotation(radians).PostConcat(SKMatrix.CreateTranslation((float)anchor.X, (float)anchor.Y));
            object key = (fonts, words, textStyle, format.Culture, lineWidth);
            Seq<SKColor> colors = runs.Map(row => appearance.LetterColor(row.Run.Accent.Value(scope) > 0d)).Strict();
            Seq<SKRect> underlines = letters.Boxes.Filter(held => runs[held.Run].Run is ReadoutRun.Field { Of.Refused.IsSome: true }
                || runs[held.Run].Run.Refused.Value(scope) > 0d).Map(static held => held.Box).Strict();
            bool shadows = !theme.Exists(static look => look.Host.Choices.Contains(DisplayChoice.LessTransparency));
            return place => {
                SKPoint aligned = new(place.Horizontal switch {
                    TextHorizontalAlignment.Center => box.MidX,
                    TextHorizontalAlignment.Right => box.Right,
                    _ => box.Left,
                }, place.Vertical switch {
                    TextVerticalAlignment.Top => 0f,
                    TextVerticalAlignment.MiddleOfTop => letters.Lines.Head.Map(static line => line.Baseline).IfNone(0f) / 2f,
                    TextVerticalAlignment.BottomOfTop => letters.Lines.Head.Map(static line => line.Baseline).IfNone(box.Top),
                    TextVerticalAlignment.Middle => box.MidY,
                    TextVerticalAlignment.MiddleOfBottom => letters.Lines.Last.Map(static line => (line.Top + line.Baseline) / 2f).IfNone(box.Bottom),
                    TextVerticalAlignment.Bottom => letters.Lines.Last.Map(static line => line.Baseline).IfNone(box.Bottom),
                    TextVerticalAlignment.BottomOfBoundingBox => box.Bottom,
                });
                SKMatrix transform = oriented.PreConcat(SKMatrix.CreateScaleTranslation(scale, scale,
                    scale * ((float)place.Offset.X - aligned.X), scale * (-(float)place.Offset.Y - aligned.Y)));
                return PlacedReadout.Of(appearance, letters, box, transform, key, colors, underlines, focused, shadows);
            };
        }
    }

    private (Seq<(ReadoutRun Run, TextRun Written)> Runs, TextStyle Style) Lettered(
        Option<SolvedTheme> theme, WidgetStyle style, ScalarScope scope, QuantityFormat format) {
        TextStyle textStyle = theme.Map(static look => look.Host.TextStyle).IfNone(TextStyle.Empty)
            .Combine(style.Typeface(WidgetStyle.DefaultFace(theme))) with {
            Size = Points(style.FontSize) || theme.Map(static look => look.Typed(TypeRole.Note).Size) || Some(12f),
        };
        return (WrittenRuns(format, scope).Map(row => {
            TextStyle inherited = row.Run is ReadoutRun.Text ? TextStyle.Empty : TextStyle.Tabular;
            return (row.Run, new TextRun(row.Text, textStyle.Combine(inherited with { Weight = row.Run.Weight.Map(WidgetStyle.FaceWeight), Size = Points(row.Run.Size) })));
        }), textStyle);

        Option<float> Points(Option<Scalar> value) => value.Map(points => (float)points.Value(scope)).Filter(static points => points is > 0f and < float.PositiveInfinity);
    }

    public string Written(QuantityFormat format) => string.Concat(WrittenRuns(format, ScalarScope.Still).Map(static row => row.Text));

    private Seq<(ReadoutRun Run, string Text)> WrittenRuns(QuantityFormat format, ScalarScope scope)
        => Runs.Filter(run => run.When.Value(scope) > 0d).Choose(run => ((run, run.Language.Map(language => format with { Culture = language }).IfNone(format)) switch {
            (ReadoutRun.Text { Content: var content }, _) => Some(content),
            (ReadoutRun.Value { Of: var value, Format: var shown }, var spoken) => shown.Written(spoken, value.Value(scope)),
            (ReadoutRun.Field { Of: var value, Format: var shown }, var spoken) => shown.Written(spoken, scope.Component(value, 0)),
            (ReadoutRun.Displacement, _) => scope.Displacement.Bind(reading => reading.Format.Written(format, reading.Value)),
        }).Map(text => (Run: run, Text: text)));
}

internal sealed record PlacedReadout(System.Drawing.RectangleF Bounds, System.Drawing.Rectangle Raster, object Key, Action<SKCanvas> Draw,
    Func<Point2d, float, bool> Contains) {
    internal static Option<PlacedReadout> Of(WidgetAppearance appearance, TextLayout letters, SKRect box, SKMatrix transform, object text,
        Seq<SKColor> colors, Seq<SKRect> underlines, bool focused, bool shadows) {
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
        SKRect ink = struck.Fold(lettered ? letters.InkBounds : SKRect.Empty, SKRect.Union);
        Seq<SKRect> glyphsHit = letters.Boxes.Choose(held => Conversions.Present(colors[held.Run].Alpha > 0, SKRect.Intersect(held.Box, letters.InkBounds)))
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
            _ = letters.Draw(canvas, SKPoint.Empty, ordinal => {
                paint.Color = ordinal.Map(index => colors[index]).IfNone(() => appearance.LetterColor(accented: false));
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
    private static readonly ReadoutRun s_comma = new ReadoutRun.Text(", ");

    private string _sentence = "";
    private Seq<Seq<ReadoutRun>> _values;

    public ReadoutText(int literalLength, int formattedCount) => (_, _) = (literalLength, formattedCount);

    internal readonly Seq<ReadoutRun> Runs {
        get {
            Seq<Seq<ReadoutRun>> values = _values;
            return toSeq(LocalText.Of(_sentence).Local.Split('{', '}')).Map((part, at) => (int.IsOddInteger(at), part) switch {
                (true, _) => int.TryParse(part, CultureInfo.InvariantCulture, out int value) ? values.At(value).IfNone([]) : [],
                (false, "") => Seq<ReadoutRun>(),
                (false, _) => [new ReadoutRun.Text(part)],
            }).Flatten().Strict();
        }
    }

    public void AppendLiteral(string text) => _sentence += text;

    private void Append(Seq<ReadoutRun> value) => (_sentence, _values) = (string.Create(CultureInfo.InvariantCulture, $"{_sentence}{{{_values.Count}}}"), _values.Add(value));

    [OverloadResolutionPriority(1)]
    public void AppendFormatted(Bound value)
        => Append(BoundComponents.For(value)
            .Map(codec => codec.Rows.Map((row, index) => (ReadoutRun)new ReadoutRun.Value(value.Number(index), row.Format)).Intersperse(s_comma))
            .IfFail(_ => value.Text.Map<ReadoutRun>(static text => new ReadoutRun.Text(text)).ToSeq()));

    public void AppendFormatted(string text) => AppendFormatted((Readout)text);

    public void AppendFormatted(Readout value) => Append(value.Runs);

    public void AppendFormatted(Scalar value) => Append([new ReadoutRun.Value(value, FormatOf(value).IfNone(ReadoutFormat.Plain))]);

    private static Option<ReadoutFormat> FormatOf(Scalar scalar)
        => scalar switch {
            Scalar.Read { Of: var bound, Component: var component } => BoundComponents.For(bound).ToOption().Bind(codec => codec.Rows.At(component).Map(static row => row.Format)),
            Scalar.Applied { Left: var left, Right: var right } => FormatOf(left) || FormatOf(right),
            Scalar.Constant or Scalar.Pane or Scalar.Placed or Scalar.PointAt or Scalar.Projected or Scalar.Proximity or Scalar.State or Scalar.Seen or Scalar.Taken or Scalar.Uniform
                or Scalar.ViewportPoint or Scalar.ViewportPlace or Scalar.StateWeight => None,
        };
}

[Description("How a number is written: as a quantity, as one of several names, or in steps of its own")]
public closed record ReadoutFormat {
    internal sealed record Measured(Notation Notation) : ReadoutFormat;
    internal sealed record Split(Seq<(double Radix, string Separator, int Padding)> Pieces) : ReadoutFormat;
    internal sealed record Named(Seq<string> Labels) : ReadoutFormat;

    internal static ReadoutFormat Plain { get; } = Scale.Free.Notation;

    public static implicit operator ReadoutFormat(Notation notation) => new Measured(notation);

    [Description("Hours, minutes and seconds of a number of seconds")]
    public static ReadoutFormat Clock { get; } = Of((NodaTime.NodaConstants.MinutesPerHour, ":", None), (NodaTime.NodaConstants.SecondsPerMinute, ":", None));

    [Description("Names in place of the whole numbers from 0 on")]
    public static ReadoutFormat Of(Seq<string> names) => new Named(names);

    [Description("Parts of a whole number from the largest to the smallest. Each part after the first states how many of it make one of the part before, what stands between them, and its least number of digits")]
    public static ReadoutFormat Of(params Seq<(double Radix, string Separator, Option<int> Digits)> pieces)
        => new Split(pieces.Map(static piece => Fault.Unless(piece.Radix is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, piece.Radix)
            .Map(_ => (piece.Radix, piece.Separator, int.Max(0, piece.Digits.IfNone(() => (int)double.Ceiling(double.Log10(piece.Radix)))))).ThrowIfFail()).Strict());

    internal Option<string> Written(QuantityFormat format, double value)
        => Conversions.Present(value).Bind(at => this switch {
            Measured { Notation: var notation } => Some(format.Write(notation, at)),
            Named { Labels: var labels } => labels.Nearest(at),
            Split { Pieces: var pieces } => Some(Pieced(format, at, pieces)),
        });

    private static string Pieced(QuantityFormat format, double value, Seq<(double Radix, string Separator, int Padding)> pieces) {
        double rounded = double.Round(value, MidpointRounding.AwayFromZero);
        (string text, double rest) = pieces.FoldBack((Text: "", Carry: double.Abs(rounded)), (held, piece) => (
            Text: string.Concat(piece.Separator, double.Floor(held.Carry % piece.Radix).ToString("F0", format.Culture).PadLeft(piece.Padding, '0'), held.Text),
            Carry: double.Floor(held.Carry / piece.Radix)));
        return format.Culture.WithDigits(string.Concat(rounded < 0d ? format.Culture.NumberFormat.NegativeSign : "", rest.ToString("F0", format.Culture), text));
    }
}
