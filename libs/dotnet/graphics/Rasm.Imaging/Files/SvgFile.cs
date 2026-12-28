using System.Collections.Generic;
using System.ComponentModel;
using System.Globalization;
using System.Numerics;
using System.Text.RegularExpressions;
using CommunityToolkit.HighPerformance;
using Rasm.Editing.Values;
using Rasm.Geometry.Curves;
using Rasm.Imaging.Color;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Pixels;
using Rasm.Traversals;
using ShimSkiaSharp;
using Svg;
using Svg.Model;
using Svg.Model.Services;
using Svg.Skia;
using UnitsNet;
using Wacton.Unicolour;
using Wacton.Unicolour.Datasets;

namespace Rasm.Imaging.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public static partial class SvgFile {
    private sealed class Assets : ISvgAssetLoader {
        public bool EnableSvgFonts => true;

        public SKImage LoadImage(Stream stream) {
            byte[] data = SKImage.FromStream(stream);
            SixLabors.ImageSharp.ImageInfo info = SixLabors.ImageSharp.Image.Identify(data);
            return new SKImage { Data = data, Width = info.Width, Height = info.Height };
        }

        public List<TypefaceSpan> FindTypefaces(string? text, SKPaint paintPreferredTypeface) => [];

        public SKFontMetrics GetFontMetrics(SKPaint paint) => default;

        public float MeasureText(string? text, SKPaint paint, ref SKRect bounds) => 0f;

        public SKPath? GetTextPath(string? text, SKPaint paint, float x, float y) => null;
    }

    private readonly record struct Layer(bool Saved, Seq<VectorDrawing> Drawn, Func<Seq<VectorDrawing>, Seq<VectorDrawing>, Seq<VectorDrawing>> Close) {
        internal static Layer Changed(bool saved, Func<VectorDrawing, bool> alone, Func<VectorDrawing, VectorDrawing> change)
            => new(saved, [], (below, drawn) => drawn.IsEmpty ? below : below.Add(change(drawn is [var only] && alone(only) ? only : new VectorDrawing.Group(drawn))));

        internal static Layer Masked(VectorMask mask)
            => Changed(saved: false, static only => only.Transform.IsIdentity && only.Mask.IsNone, only => only with { Mask = mask });
    }

    private static readonly FrozenDictionary<SKBlendMode, BlendingMode> s_blends = new Dictionary<SKBlendMode, BlendingMode> {
        [SKBlendMode.SrcOver] = BlendingMode.Normal,
        [SKBlendMode.Multiply] = BlendingMode.Multiply,
        [SKBlendMode.Screen] = BlendingMode.Screen,
        [SKBlendMode.Overlay] = BlendingMode.Overlay,
        [SKBlendMode.Darken] = BlendingMode.Darken,
        [SKBlendMode.Lighten] = BlendingMode.Lighten,
        [SKBlendMode.ColorDodge] = BlendingMode.ColorDodge,
        [SKBlendMode.ColorBurn] = BlendingMode.ColorBurn,
        [SKBlendMode.HardLight] = BlendingMode.HardLight,
        [SKBlendMode.SoftLight] = BlendingMode.SoftLight,
        [SKBlendMode.Difference] = BlendingMode.Difference,
        [SKBlendMode.Exclusion] = BlendingMode.Exclusion,
        [SKBlendMode.Hue] = BlendingMode.Hue,
        [SKBlendMode.Saturation] = BlendingMode.Saturation,
        [SKBlendMode.Color] = BlendingMode.Color,
        [SKBlendMode.Luminosity] = BlendingMode.Luminosity,
        [SKBlendMode.Plus] = BlendingMode.Add,
    }.ToFrozenDictionary();

    // --- [READING]

    public static IO<VectorDrawing> Read(string path, Option<SvgParameters> parameters = default)
        => Opened(path, () => SvgService.Open(path, parameters.ToNullable()));

    public static IO<VectorDrawing> Read(ReadOnlyMemory<byte> data, string name, Option<SvgParameters> parameters = default)
        => Opened(name, () => SvgService.Open(data.AsStream(), parameters.ToNullable()));

    private static IO<VectorDrawing> Opened(string name, Func<SvgDocument?> open)
        => (from document in IO.lift(() => Optional(open()).ToFin(Fault.Of(ImagingReason.Unreadable, name)))
            from scene in IO.lift(() => (SvgSceneRuntime.TryCompile(document, new Assets(), DrawAttributes.None, out SvgSceneDocument? compiled) ? Optional(compiled) : None)
                .ToFin(Fault.Of(ImagingReason.Unreadable, name)))
            let text = toSeq(scene.Traverse()).Find(static node => node is { Kind: SvgSceneNodeKind.Text, IsVisible: true, IsDisplayNone: false })
                .Map(static node => (node.ElementTypeName, node.ElementId))
            from outlined in text.Fold(IO.pure(unit), static (_, live) => IO.fail<Unit>(Fault.Of(ImagingReason.Unsupported, live)))
            from picture in IO.lift(() => Optional(scene.CreateModel()).ToFin(Fault.Of(ImagingReason.Unreadable, name)))
            let user = UnitsNet.Length.FromInches(QuantityValue.FromTerms(1, document.Ppi))
            let names = toSeq(scene.Traverse()).Choose(static node => Optional(node.ElementAddressKey).Bind(key => Named(node.Element).Map(name => (Key: key, Name: name))))
                .DistinctBy(static row => row.Key, StringComparer.Ordinal).ToFrozenDictionary(static row => row.Key, static row => row.Name, StringComparer.Ordinal)
            from drawn in Drawn(picture, user, names)
            select drawn with { Unit = Some(user) })
            | @catch(PictureFile.Thrown, error => IO.fail<VectorDrawing>(Fault.Of(ImagingReason.Unreadable, name, inner: error)));

    [Description("Label a drawing program gives a layer or an object, else its id, whose letters that no id takes stand as _x2C_ in it")]
    private static Option<string> Named(SvgElement? element)
        => Optional(element).Filter(static held => held is not SvgDocument).Bind(static held =>
            toSeq(held.CustomAttributes).Find(static row => row.Key.EndsWith(":label", StringComparison.Ordinal)).Map(static row => row.Value)
                || Optional(held.ID).Map(static id => Escaped.Replace(id, static match => char.ConvertFromUtf32(int.Parse(match.Groups["code"].ValueSpan, NumberStyles.HexNumber, CultureInfo.InvariantCulture))).Replace('_', ' ')))
            .Map(static name => name.Trim()).Filter(static name => name.Length > 0) || Optional(element?.Parent).Bind(Named);

    [GeneratedRegex("_x(?<code>[0-9A-Fa-f]{2,5})_", RegexOptions.CultureInvariant)]
    private static partial Regex Escaped { get; }

    // --- [LAYERS]

    private static IO<VectorDrawing> Drawn(SKPicture picture, UnitsNet.Length unit, FrozenDictionary<string, string> names)
        => toSeq(picture.Commands ?? []).FoldM(Seq(Saved()), (layers, command) => command switch {
            SaveCanvasCommand => IO.pure(Saved().Cons(layers)),
            RestoreCanvasCommand => IO.pure(Closed(layers, layers.TakeWhile(static layer => !layer.Saved).Count + 1)),
            SetMatrixCanvasCommand { DeltaMatrix: var matrix } => IO.pure(
                Layer.Changed(saved: false, static only => only.Transform.IsIdentity, only => only with { Transform = Affine(matrix) }).Cons(layers)),
            ClipPathCanvasCommand { ClipPath: { } clip, Operation: SKClipOperation.Intersect } => IO.pure(Layer.Masked(new VectorMask(Covered(clip))).Cons(layers)),
            ClipRectCanvasCommand { Rect: var frame, Operation: SKClipOperation.Intersect } => IO.pure(Layer.Masked(VectorMask.Clip(new VectorPath(Framed(frame)))).Cons(layers)),
            SaveLayerCanvasCommand { Paint: var paint } => IO.lift(Composited(paint ?? new SKPaint())).Map(layer => layer.Cons(layers)),
            DrawPathCanvasCommand { Path: { } path, Paint: { } paint, SourceElementAddress: var address } => Inked(path, paint, unit).Map(shape => Added(layers, shape with {
                Name = address is not null && names.TryGetValue(address, out string? name) ? Some(name) : None,
            })),
            DrawImageCanvasCommand { Image.Data: { } data } image => Pictured(data, image).Map(shape => Added(layers, shape)),
            DrawPictureCanvasCommand { Picture: { } inner } => Drawn(inner, unit, names).Map(group => Added(layers, group)),
            _ => IO.fail<Seq<Layer>>(Fault.Of(ImagingReason.Unsupported, (command.GetType(), command.SourceElementTypeName, command.SourceElementId))),
        })
            .Map<VectorDrawing>(static layers => new VectorDrawing.Group(Closed(layers, layers.Count - 1)[0].Drawn));

    private static Layer Saved() => new(Saved: true, [], static (below, drawn) => below + drawn);

    private static Seq<Layer> Added(Seq<Layer> layers, VectorDrawing drawing) => (layers[0] with { Drawn = layers[0].Drawn.Add(drawing) }).Cons(layers.Tail);

    private static Seq<Layer> Closed(Seq<Layer> layers, int count)
        => Enumerable.Range(0, count).Aggregate(layers, static (held, _) => (held[1] with { Drawn = held[0].Close(held[1].Drawn, held[0].Drawn) }).Cons(held.Skip(2)));

    private static Fin<Layer> Composited(SKPaint paint)
        => paint switch {
            { ImageFilter: { } filter } => Fault.Of(ImagingReason.Unsupported, filter.GetType()),
            { BlendMode: SKBlendMode.DstIn, ColorFilter: null or LumaColorColorFilter } => new Layer(Saved: true, [], (below, drawn) => [new VectorDrawing.Group(below) {
                Isolated = true,
                Mask = new VectorMask(new VectorDrawing.Group(drawn)) { Key = paint.ColorFilter is null ? MaskKey.Alpha : MaskKey.Lightness(Gamut.StandardRgb) },
            }]),
            { ColorFilter: { } filter } => Fault.Of(ImagingReason.Unsupported, filter.GetType()),
            _ => Blended(paint.BlendMode).Map(blend => Layer.Changed(saved: true,
                static only => only is VectorDrawing.Shape && only.Opacity == Fraction.MaxValue && only.Blend == BlendingMode.Normal,
                only => (only is VectorDrawing.Group group ? group with { Isolated = true } : only) with { Opacity = Opacity(paint), Blend = blend })),
        };

    private static Fin<BlendingMode> Blended(SKBlendMode mode) => s_blends.TryGetValue(mode, out BlendingMode? blend) ? blend : Fault.Of(ImagingReason.Unsupported, mode);

    private static Fraction Opacity(SKPaint paint) => Fraction.Clamped((paint.Color?.Alpha ?? byte.MaxValue) / (float)byte.MaxValue);

    // --- [INKS]

    private static IO<VectorDrawing> Inked(SKPath path, SKPaint paint, UnitsNet.Length unit)
        => from plain in IO.lift(Fault.Unless(paint is { ColorFilter: null, ImageFilter: null }, ImagingReason.Unsupported, (paint.ColorFilter, paint.ImageFilter)))
           from blend in IO.lift(Blended(paint.BlendMode))
           from color in Painted(paint, unit)
           let inks = paint.Style switch {
               SKPaintStyle.Fill => Seq<VectorInk>(color),
               SKPaintStyle.Stroke => Seq<VectorInk>(Stroked(paint, color, unit)),
               _ => Seq<VectorInk>(color, Stroked(paint, color, unit)),
           }
           select (VectorDrawing)new VectorDrawing.Shape(Outlined(path), inks) { Rule = Ruled(path), Blend = blend };

    private static VectorStroke Stroked(SKPaint paint, VectorPaint color, UnitsNet.Length unit) {
        (float[] lengths, float phase) = paint.PathEffect is DashPathEffect { Intervals: { } intervals, Phase: var start } ? (intervals, start) : ([], 0f);
        VectorCap cap = paint.StrokeCap switch { SKStrokeCap.Round => VectorCap.Round, SKStrokeCap.Square => VectorCap.Square, _ => VectorCap.Butt };
        return new VectorStroke(color, unit * paint.StrokeWidth) {
            Unit = paint.IsStrokeNonScaling ? VectorUnit.Pixels : VectorUnit.User,
            Start = new(cap),
            End = new(cap),
            Join = paint.StrokeJoin switch { SKStrokeJoin.Round => VectorJoin.Round, SKStrokeJoin.Bevel => VectorJoin.Bevel, _ => VectorJoin.Miter },
            MiterLimit = paint.StrokeMiter,
            Dashes = toSeq(lengths).Map(length => unit * length).Strict(),
            DashPhase = unit * phase,
        };
    }

    private static IO<VectorDrawing> Pictured(byte[] data, DrawImageCanvasCommand image)
        => from plain in IO.lift(Fault.Unless(image.Paint is null or { ColorFilter: null, ImageFilter: null }, ImagingReason.Unsupported, image.SourceElementId))
           from blend in IO.lift(Blended(image.Paint?.BlendMode ?? SKBlendMode.SrcOver))
           from frame in PictureFile.Read(new ImageLocation(image.SourceElementId ?? nameof(SvgImage), data))
           let place = Matrix3x2.CreateTranslation(-image.Source.Left, -image.Source.Top)
               * Matrix3x2.CreateScale(image.Dest.Width / image.Source.Width, image.Dest.Height / image.Source.Height)
               * Matrix3x2.CreateTranslation(image.Dest.Left, image.Dest.Top)
           select (VectorDrawing)new VectorDrawing.Shape(new VectorPath(Framed(image.Dest)), new VectorPaint.Image(Picture.Of(frame)) { Transform = place }) {
               Opacity = image.Paint is { } paint ? Opacity(paint) : Fraction.MaxValue,
               Blend = blend,
           };

    // --- [PAINT]

    private static IO<VectorPaint> Painted(SKPaint paint, UnitsNet.Length unit) {
        Unicolour tint = Css.White.WithAlpha(Opacity(paint));
        return paint.Shader switch {
            null => IO.pure<VectorPaint>(Colored(paint.Color ?? new SKColor(0, 0, 0, byte.MaxValue), SKColorSpace.Srgb)),
            ColorShader solid => IO.pure<VectorPaint>(Colored(solid.Color, solid.ColorSpace, Opacity(paint))),
            LinearGradientShader { Colors: { } colors } linear => IO.pure<VectorPaint>(
                new VectorPaint.Linear(Ramped(colors, linear.ColorPos, linear.ColorSpace), At(linear.Start), At(linear.End)) {
                    Wrap = Wrapped(linear.Mode), Transform = Affine(linear.LocalMatrix), Tint = tint,
                }),
            RadialGradientShader { Colors: { } colors } radial => IO.pure<VectorPaint>(
                new VectorPaint.Radial(Ramped(colors, radial.ColorPos, radial.ColorSpace), At(radial.Center), radial.Radius) {
                    Wrap = Wrapped(radial.Mode), Transform = Affine(radial.LocalMatrix), Tint = tint,
                }),
            TwoPointConicalGradientShader { Colors: { } colors } focal => IO.pure<VectorPaint>(
                new VectorPaint.Radial(Ramped(colors, focal.ColorPos, focal.ColorSpace), At(focal.End), focal.EndRadius) {
                    FocalPoint = At(focal.Start), FocalRadius = focal.StartRadius, Wrap = Wrapped(focal.Mode), Transform = Affine(focal.LocalMatrix), Tint = tint,
                }),
            PictureShader { Src: { } source, Tile: var tile } repeated => Drawn(source, unit, FrozenDictionary<string, string>.Empty).Map<VectorPaint>(cell =>
                new VectorPaint.Pattern(cell with { Mask = VectorMask.Clip(new VectorPath(Framed(tile))) }, tile.Width, new Complex(0d, tile.Height)) {
                    Transform = Affine(repeated.LocalMatrix), Tint = tint,
                }),
            var shader => IO.fail<VectorPaint>(Fault.Of(ImagingReason.Unsupported, shader.GetType())),
        };
    }

    private static ColorRamp.Smooth Ramped(SKColorF[] colors, float[]? positions, SKColorSpace space)
        => new(toSeq(colors.Zip(positions?.Select(Fraction.Clamped) ?? Fraction.Partition(colors.Length), (color, at) => new RampStop(Colored(color, space), at)))) { Space = Stored(space) };

    private static Unicolour Colored(SKColorF color, SKColorSpace space, float share = 1f) => new(Stored(space), color.Red, color.Green, color.Blue, color.Alpha * share);

    private static ColourSpace Stored(SKColorSpace space) => space is SKColorSpace.SrgbLinear ? ColourSpace.RgbLinear : ColourSpace.Rgb;

    private static WrapMode Wrapped(SKShaderTileMode mode)
        => mode switch { SKShaderTileMode.Repeat => WrapMode.Periodic, SKShaderTileMode.Mirror => WrapMode.Mirror, SKShaderTileMode.Decal => WrapMode.TransparentBlack, _ => WrapMode.Clamp };

    // --- [OUTLINES]

    private static VectorDrawing.Group Covered(ClipPath clip) {
        Option<VectorMask> around = Bounded(clip.Clip);
        Seq<VectorDrawing> parts = toSeq(clip.Clips ?? []).Choose(static part => Optional(part.Path).Map(path => VectorMask.Clip(Outlined(path), Ruled(path)).Drawing with {
            Transform = Affine(part.Transform),
            Mask = Bounded(part.Clip),
        })).Strict();
        return new VectorDrawing.Group(parts.IsEmpty ? around.Map(static mask => mask.Drawing).ToSeq() : parts) {
            Transform = Affine(clip.Transform),
            Mask = parts.IsEmpty ? None : around,
        };
    }

    private static Option<VectorMask> Bounded(ClipPath? clip)
        => Optional(clip).Filter(static held => !held.IsEmpty || Bounded(held.Clip).IsSome).Map(static held => new VectorMask(Covered(held)));

    private static VectorPath Outlined(SKPath path) {
        return new(Finished(toSeq(path.Commands ?? []).Fold((Drawn: Seq<VectorSubpath>(), Open: new VectorSubpath(Complex.Zero, [])), static (held, command) => command switch {
            MoveToPathCommand move => (Finished(held), new VectorSubpath(new Complex(move.X, move.Y), [])),
            LineToPathCommand line => Followed(held, new VectorSegment.Line(new Complex(line.X, line.Y))),
            QuadToPathCommand bend => Followed(held, new VectorSegment.Quadratic(new Complex(bend.X0, bend.Y0), new Complex(bend.X1, bend.Y1))),
            CubicToPathCommand bend => Followed(held, new VectorSegment.Cubic(new Complex(bend.X0, bend.Y0), new Complex(bend.X1, bend.Y1), new Complex(bend.X2, bend.Y2))),
            ArcToPathCommand arc => Followed(held, new VectorSegment.Arc(
                arc.Rx, arc.Ry, arc.XAxisRotate, arc.LargeArc is SKPathArcSize.Large, arc.Sweep is SKPathDirection.Clockwise, new Complex(arc.X, arc.Y))),
            ClosePathCommand => Whole((held.Drawn, held.Open with { Segments = [] }), held.Open with { Closed = true }),
            AddRectPathCommand frame => Whole(held, Framed(frame.Rect)),
            AddRoundRectPathCommand round => Whole(held, Rounded(round.Rect, round.Rx, round.Ry)),
            AddOvalPathCommand { Rect: var frame } => Whole(held, Oval((At(frame.TopLeft) + At(frame.BottomRight)) / 2d, frame.Width / 2f, frame.Height / 2f)),
            AddCirclePathCommand circle => Whole(held, Oval(new Complex(circle.X, circle.Y), circle.Radius, circle.Radius)),
            AddPolyPathCommand { Count: > 0 } poly => Whole(held, new VectorSubpath(At(poly[0]), Lines(poly.Skip(1)), poly.Close)),
            _ => held,
        })));

        static Seq<VectorSubpath> Finished((Seq<VectorSubpath> Drawn, VectorSubpath Open) held) => held.Open.Segments.IsEmpty ? held.Drawn : held.Drawn.Add(held.Open);

        static (Seq<VectorSubpath> Drawn, VectorSubpath Open) Followed((Seq<VectorSubpath> Drawn, VectorSubpath Open) held, VectorSegment segment)
            => (held.Drawn, held.Open with { Segments = held.Open.Segments.Add(segment) });

        static (Seq<VectorSubpath> Drawn, VectorSubpath Open) Whole((Seq<VectorSubpath> Drawn, VectorSubpath Open) held, VectorSubpath subpath)
            => (Finished(held).Add(subpath), new VectorSubpath(subpath.Start, []));
    }

    private static VectorSubpath Framed(SKRect frame) => new(At(frame.TopLeft), Lines([frame.TopRight, frame.BottomRight, frame.BottomLeft]), Closed: true);

    private static Seq<VectorSegment> Lines(IEnumerable<SKPoint> ends) => toSeq(ends).Map<VectorSegment>(static end => new VectorSegment.Line(At(end))).Strict();

    private static VectorSubpath Oval(Complex center, float across, float down)
        => new(center + across, [Turned(across, down, center - across), Turned(across, down, center + across)], Closed: true);

    private static VectorSubpath Rounded(SKRect frame, float across, float down) {
        (Complex right, Complex below) = (across, new Complex(0d, down));
        return new(At(frame.TopLeft) + right, [
            new VectorSegment.Line(At(frame.TopRight) - right), Turned(across, down, At(frame.TopRight) + below),
            new VectorSegment.Line(At(frame.BottomRight) - below), Turned(across, down, At(frame.BottomRight) - right),
            new VectorSegment.Line(At(frame.BottomLeft) + right), Turned(across, down, At(frame.BottomLeft) - below),
            new VectorSegment.Line(At(frame.TopLeft) + below), Turned(across, down, At(frame.TopLeft) + right),
        ], Closed: true);
    }

    private static VectorSegment.Arc Turned(float across, float down, Complex end) => new(across, down, 0d, Large: false, Sweep: true, end);

    private static VectorFillRule Ruled(SKPath path) => path.FillType is SKPathFillType.EvenOdd ? VectorFillRule.EvenOdd : VectorFillRule.Nonzero;

    private static Complex At(SKPoint point) => new(point.X, point.Y);

    private static Matrix3x2 Affine(SKMatrix? matrix)
        => matrix is { } held ? new(held.ScaleX, held.SkewY, held.SkewX, held.ScaleY, held.TransX, held.TransY) : Matrix3x2.Identity;
}
