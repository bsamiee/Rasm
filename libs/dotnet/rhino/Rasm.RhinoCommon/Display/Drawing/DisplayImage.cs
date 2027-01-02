using Eto.Drawing;
using Rasm.ClangSharp;
using Rasm.Editing.Values;
using Rasm.Geometry.Curves;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Panels;
using Rasm.Traversals;
using Rhino.Display;
using Rhino.Runtime;
using Rhino.UI;
using SkiaSharp;

namespace Rasm.RhinoCommon.Display.Drawing;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<uint>]
public sealed partial class DisplayPixelFormat {
    public static readonly DisplayPixelFormat Rgba32f = new((uint)rhino_pixel_format.rgba32f, SKColorType.RgbaF32);
    public static readonly DisplayPixelFormat Rgba16f = new((uint)rhino_pixel_format.rgba16f, SKColorType.RgbaF16);
    public static readonly DisplayPixelFormat Rgba8 = new((uint)rhino_pixel_format.rgba8, SKColorType.Rgba8888);
    public static readonly DisplayPixelFormat Bgra8 = new((uint)rhino_pixel_format.bgra8, SKColorType.Bgra8888);

    public SKColorType Layout { get; }

    internal int Bytes => Layout.GetBytesPerPixel();

    internal Fin<int> Stride(System.Drawing.Size size, nuint stride, nuint length)
        => Fault.Unless(size is { Width: > 0, Height: > 0 } && stride <= int.MaxValue && length <= int.MaxValue
            && (long)stride % Bytes == 0 && (long)stride / Bytes >= size.Width && (long)length <= (long)stride * size.Height && (long)length >= (long)stride * (size.Height - 1) + (long)size.Width * Bytes,
            RhinoReason.OutOfRange, (size, stride, length)).Map(_ => (int)stride);
}

public readonly union PathFill(System.Drawing.Color, ColorGradient, PathFill.Texture) {
    public sealed record Texture(DisplayImage.Pixels Image, Transform Placement, float Opacity = 1f);
}

public closed record DisplayImage {
    public sealed record Svg(string Text, System.Drawing.Size Size) : DisplayImage {
        public IO<Pixels> Raster => IO.lift(() => Fault.Unless(Size is { Width: > 0, Height: > 0 }, RhinoReason.OutOfRange, Size).Bind(_ =>
            Optional(DrawingUtilities.PixelsFromSvg(Text, Size.Width, Size.Height, premultiplyAlpha: false, System.Drawing.Color.Empty))
                .Map(bytes => new Pixels(bytes, Size) { Format = DisplayPixelFormat.Rgba8 })
                .ToFin(Fault.Of(RhinoReason.Declined, (typeof(Svg), Size)))));
    }

    public sealed record Pixels(ReadOnlyMemory<byte> Data, System.Drawing.Size Size) : DisplayImage {
        public DisplayPixelFormat Format { get; init; } = DisplayPixelFormat.Bgra8;
        public bool BottomUp { get; init; }
        public Option<int> RowBytes { get; init; }

        public Fin<int> Stride
            => Format.Stride(Size, RowBytes.Match(
                Some: static bytes => (nuint)bytes, None: () => (nuint)Size.Width * (nuint)Format.Bytes), (nuint)Data.Length);

        internal Fin<System.Drawing.Bitmap> Painted => Stride.Bind(stride => new PixelView(Size, stride, Format, Data.Span, BottomUp).ToBitmap());

        public static Fin<Pixels> Of(SKImage image) => Try.lift(Fin<Pixels> () => {
            DisplayPixelFormat format = toSeq(DisplayPixelFormat.Items).Find(held => held.Layout == image.ColorType).IfNone(DisplayPixelFormat.Rgba8);
            SKImageInfo info = image.Info.WithColorType(format.Layout).WithAlphaType(SKAlphaType.Unpremul);
            System.Drawing.Size size = new(info.Width, info.Height);
            return format.Stride(size, (nuint)info.RowBytes, (nuint)info.BytesSize64).Bind(stride => {
                byte[] pixels = GC.AllocateUninitializedArray<byte>(stride * size.Height);
                unsafe {
                    fixed (byte* start = pixels)
                        return Fault.Unless(image.ReadPixels(info, (nint)start, stride), RhinoReason.Declined, info)
                            .Map(_ => new Pixels(pixels, size) { Format = format });
                }
            });
        }).Run();

        public static Fin<Pixels> Of(Bitmap bitmap) => Try.lift(Fin<Pixels> () => {
            using BitmapData rows = bitmap.Lock();
            SKImageInfo info = RasterSurface.Format(rows, bitmap.Size);
            using SKImage? image = rows.BytesPerPixel == info.ColorType.GetBytesPerPixel() && rows.ScanWidth >= info.RowBytes
                ? SKImage.FromPixels(info, rows.Data, rows.ScanWidth) : null;
            return Optional(image).Match(Some: held => Of(held).Map(pixels => pixels with { BottomUp = rows.Flipped }), None: () => {
                int[] colors = [.. rows.GetPixels().Select(static pixel => pixel.ToArgb())];
                return new Pixels(System.Runtime.InteropServices.MemoryMarshal.AsBytes(colors.AsSpan()).ToArray(), new System.Drawing.Size(bitmap.Width, bitmap.Height));
            });
        }).Run();

        public Fin<DisplayBitmap> Bitmap()
            => Painted.Bind(bitmap => Try.lift(() => {
                using (bitmap)
                    return new DisplayBitmap(bitmap);
            }).Run());
    }

    public sealed record Path(VectorPath Outline) : DisplayImage {
        public Option<PathFill> Fill { get; init; }
        public Option<DisplayPen> Stroke { get; init; }
        public Factor PixelTolerance { get; init; } = Factor.Create(0.05f);

        internal Seq<rhino_path_segment> Segments(double scale)
            => Outline.Cubics((float)PixelTolerance / scale).Subpaths.Bind(subpath => Seq(subpath.Start).Cons(subpath.Segments.Map(static segment => segment is VectorSegment.Cubic cubic
                ? Seq(cubic.StartControl, cubic.EndControl, cubic.End) : Seq(segment.End))).Map((points, index) => {
                    rhino_path_segment row = new() { point_count = (uint)points.Count, starts = index is 0, closes = subpath.Closed && index == subpath.Segments.Count };
                    points.Map(point => new Vector2d(point.Real * scale, point.Imaginary * scale)).AsSpan().CopyTo(row.points);
                    return row;
                }));
    }

    internal IO<Func<FrameMetrics, System.Drawing.Rectangle, Fin<Unit>>> Loaded
        => this switch {
            Svg svg => Sized(static (_, area) => area.Size, size => (svg with { Size = size }).Raster.Bind(static pixels => Scopes.Acquired(IO.lift(() => pixels.Bitmap()))), Laid),
            Path path => Sized(static (frame, _) => frame.DotsPerPixel, path.AtScale, Draw),
            Pixels pixels when !Native.Available => Scopes.Acquired(IO.lift(() => pixels.Bitmap()))
                .Map<Func<FrameMetrics, System.Drawing.Rectangle, Fin<Unit>>>(image => (frame, area) => Laid(frame, image, area)),
            Pixels => Added.Map<Func<FrameMetrics, System.Drawing.Rectangle, Fin<Unit>>>(handle => (frame, area) => Draw(frame, handle, area)),
        };

    internal IO<rhino_handle> Added => AtScale(1d);

    private unsafe IO<rhino_handle> AtScale(double scale)
        => this switch {
            Svg svg => svg.Raster.Bind(static pixels => pixels.Added),
            Pixels pixels => IO.lift(() => pixels.Stride).Bind(stride => Native.Acquire(pixels, (session, handle) => {
                fixed (byte* bytes = pixels.Data.Span) {
                    rhino_drawing drawing = new() {
                        kind = rhino_drawing_kind.bitmap,
                        data = new() {
                            bitmap = new() {
                                data = bytes,
                                length = (nuint)pixels.Data.Length,
                                stride = (nuint)stride,
                                region = new System.Drawing.Rectangle(System.Drawing.Point.Empty, pixels.Size),
                                format = (rhino_pixel_format)pixels.Format.Key,
                                pixel_size = (uint)pixels.Format.Bytes,
                                bottom_up = Convert.ToByte(pixels.BottomUp),
                            },
                        },
                    };
                    return NativeMethods.rhino_drawing_add(session, &drawing, handle);
                }
            })),
            Path path => path.Fill.Bind(static fill => fill switch {
                PathFill.Texture { Image: var image } => Some(image),
                System.Drawing.Color or ColorGradient => Option<Pixels>.None,
            })
                .Traverse(static image => Scopes.Owned(image.Added))
                .As()
                .Bind(texture => Native.Acquire(path, (session, handle) => Outlined(session, path, scale, texture.Map(static owned => owned.Value), handle))
                    .Ensuring(texture.Traverse(static owned => owned.Release).As())),
        };

    private static IO<Func<FrameMetrics, System.Drawing.Rectangle, Fin<Unit>>> Sized<TSize, T>(
        Func<FrameMetrics, System.Drawing.Rectangle, TSize> size, Func<TSize, IO<T>> made, Func<FrameMetrics, T, System.Drawing.Rectangle, Fin<Unit>> draw) where TSize : IEquatable<TSize>
        => from scope in IO.env
           from held in IO.lift(static () => Ref(Option<Owned<(TSize Size, T Value)>>.None))
           select fun((FrameMetrics frame, System.Drawing.Rectangle area) => {
               TSize wanted = size(frame, area);
               return held.Value.Map(static drawn => drawn.Value).Filter(drawn => drawn.Size.Equals(wanted)).Match(
                   Some: IO.pure,
                   None: () => Scopes.Replace(held, made(wanted).Map(value => (Size: wanted, Value: value))))
                   .Scoped(Some(scope)).RunSafe().Bind(drawn => draw(frame, drawn.Value, area));
           });

    private static Fin<Unit> Laid(FrameMetrics frame, DisplayBitmap image, System.Drawing.Rectangle area)
        => Try.lift(() => frame.Pipeline.DrawBitmap(image, area.X, area.Y, area.Width, area.Height)).Run();

    private static unsafe Fin<Unit> Draw(FrameMetrics frame, rhino_handle drawing, System.Drawing.Rectangle destination)
        => Native.Call<Unit>((typeof(DisplayImage), destination), (session, _) => {
            rhino_status status = NativeMethods.rhino_drawing_draw(session, (CRhinoDisplayPipeline*)Interop.NativeNonConstPointer(frame.Pipeline), drawing, destination);
            GC.KeepAlive(frame);
            return status;
        }).RunSafe();

    private static unsafe rhino_status Outlined(rhino_session* session, Path path, double scale, Option<rhino_handle> texture, rhino_handle* handle) {
        using PinnedMemory held = new();
        rhino_path_segment[] segments = [.. path.Segments(scale)];
        rhino_drawing drawing = new() {
            kind = rhino_drawing_kind.path,
            data = new() {
                path = new() {
                    segments = held.Of<rhino_path_segment>(segments),
                    count = (nuint)segments.Length,
                    stroke = held.Of(path.Stroke.Map(stroke => Pen(stroke, (float)scale, held)).ToNullable()),
                    fill = path.Fill.IfNone(default(PathFill)) switch {
                        System.Drawing.Color color => new() { kind = rhino_path_fill_kind.color, data = new() { color = Native.Argb(color) } },
                        ColorGradient { Enabled: true } gradient => Gradient(gradient, held, scale),
                        PathFill.Texture brush => new() {
                            kind = rhino_path_fill_kind.texture,
                            data = new() {
                                texture = new() {
                                    placement = Transform.Scale(Point3d.Origin, scale) * brush.Placement,
                                    bitmap = texture.IfNone(default(rhino_handle)),
                                    opacity = brush.Opacity,
                                }
                            },
                        },
                        ColorGradient or null => new() { kind = rhino_path_fill_kind.none },
                    },
                },
            },
        };
        return NativeMethods.rhino_drawing_add(session, &drawing, handle);
    }

    private static unsafe rhino_path_fill Gradient(ColorGradient gradient, PinnedMemory held, double scale) {
        ColorStop[] stops = gradient.GetColorStops();
        return new() {
            kind = rhino_path_fill_kind.gradient,
            data = new() {
                gradient = new() {
                    colors = held.Of<rhino_color>(stops.Select(static stop => Native.Argb(stop.Color)).ToArray()),
                    stops = held.Of<float>(stops.Select(static stop => (float)stop.Position).ToArray()),
                    count = (nuint)stops.Length,
                    from = new Vector2d(gradient.StartPoint.X * scale, gradient.StartPoint.Y * scale),
                    to = new Vector2d(gradient.EndPoint.X * scale, gradient.EndPoint.Y * scale),
                    repeat = (float)gradient.Repeat,
                    radial = gradient.GradientType is GradientType.Radial,
                },
            },
        };
    }

    private static unsafe rhino_pen Pen(DisplayPen stroke, float scale, PinnedMemory held) {
        float[] pattern = stroke.PatternAsArray();
        (float position, float thickness, float end) = stroke.TaperAsArray() switch {
            [_, var middle, var last] => (middle.X, middle.Y * scale, last.Y * scale),
            [_, var last] => (0f, -1f, last.Y * scale),
            _ => (0f, -1f, -1f),
        };
        return new() {
            pattern = held.Of<float>(pattern),
            pattern_count = (nuint)pattern.Length,
            color = Native.Argb(stroke.Color),
            halo = Native.Argb(stroke.HaloColor),
            cap = (uint)stroke.CapStyle,
            join = (uint)stroke.JoinStyle,
            thickness_space = (uint)stroke.ThicknessSpace,
            pattern_offset = stroke.PatternOffset,
            pattern_scale = stroke.PatternScale * (stroke.PatternLengthInWorldUnits ? 1f : scale),
            thickness = stroke.Thickness * scale,
            taper_position = position,
            taper_thickness = thickness,
            end_thickness = end,
            halo_thickness = stroke.HaloThickness * scale,
            pattern_by_segment = stroke.PatternBySegment,
            pattern_autoscale = stroke.PatternAutoscale,
            pattern_world_lengths = stroke.PatternLengthInWorldUnits,
        };
    }
}
