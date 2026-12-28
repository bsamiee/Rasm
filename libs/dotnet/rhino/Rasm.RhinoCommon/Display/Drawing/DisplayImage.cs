using System.Numerics;
using Eto.Drawing;
using Rasm.Geometry.Curves;
using Rasm.RhinoCommon.Bindings;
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
            SKColorType layout = (rows.TranslateArgbToData(Colors.Red.ToArgb()) & 0xFF) is 0xFF ? SKColorType.Rgba8888 : SKColorType.Bgra8888;
            SKImageInfo info = new(bitmap.Width, bitmap.Height, layout, rows.PremultipliedAlpha ? SKAlphaType.Premul : SKAlphaType.Unpremul);
            using SKImage? image = rows.BytesPerPixel == layout.GetBytesPerPixel() && rows.ScanWidth >= info.RowBytes
                ? SKImage.FromPixels(info, rows.Data, rows.ScanWidth) : null;
            return Optional(image).Match(Some: static held => Of(held), None: () => {
                int[] colors = [.. rows.GetPixels().Select(static pixel => pixel.ToArgb())];
                return new Pixels(System.Runtime.InteropServices.MemoryMarshal.AsBytes(colors.AsSpan()).ToArray(), new System.Drawing.Size(bitmap.Width, bitmap.Height));
            });
        }).Run();

        public Fin<int> Stride
            => Format.Stride(Size, RowBytes.Match(
                Some: static bytes => (nuint)bytes, None: () => (nuint)Size.Width * (nuint)Format.Bytes), (nuint)Data.Length);

        internal Fin<System.Drawing.Bitmap> Painted => Stride.Bind(stride => new PixelView(Size, stride, Format, Data.Span, BottomUp).ToBitmap());

        public Fin<DisplayBitmap> Bitmap()
            => Painted.Bind(bitmap => Try.lift(() => {
                using (bitmap)
                    return new DisplayBitmap(bitmap);
            }).Run());
    }

    public sealed record Path(VectorPath Outline) : DisplayImage {
        public Option<PathFill> Fill { get; init; }
        public Option<DisplayPen> Stroke { get; init; }

        internal Seq<rhino_path_segment> Segments
            => Outline.Cubics(tolerance: 0.05d).Subpaths.Bind(static subpath => Seq(subpath.Start).Cons(subpath.Segments.Map(static segment => segment is VectorSegment.Cubic cubic
                ? Seq(cubic.StartControl, cubic.EndControl, cubic.End) : Seq(segment.End))).Map((points, index) => {
                    rhino_path_segment row = new() { point_count = (uint)points.Count, starts = index is 0, closes = subpath.Closed && index == subpath.Segments.Count };
                    points.Map(static point => new Vector2d(point.Real, point.Imaginary)).AsSpan().CopyTo(row.points);
                    return row;
                }));

        internal Path Scaled(double scale) => scale is 1d ? this : new(Outline.Transformed(Matrix3x2.CreateScale((float)scale))) {
            Fill = Fill.Map<PathFill>(fill => fill switch {
                System.Drawing.Color color => color,
                ColorGradient gradient => Graded(gradient, scale),
                PathFill.Texture texture => texture with { Placement = Transform.Scale(Point3d.Origin, scale) * texture.Placement },
            }),
            Stroke = Stroke.Map(pen => pen.Sized(pen.Thickness * scale, pen.ThicknessSpace, scale)),
        };

        private static ColorGradient Graded(ColorGradient gradient, double scale) {
            ColorGradient scaled = gradient.Duplicate();
            (scaled.StartPoint, scaled.EndPoint) = (gradient.StartPoint * scale, gradient.EndPoint * scale);
            return scaled;
        }
    }

    // --- [DRAWING]

    internal IO<Func<DisplayPipeline, System.Drawing.Rectangle, Fin<Unit>>> Loaded
        => this switch {
            Svg svg => Sized(static (_, area) => area.Size, size => (svg with { Size = size }).Raster.Bind(static pixels => Scopes.Acquired(IO.lift(() => pixels.Bitmap()))), Laid),
            Path path => Sized(static (pipeline, _) => pipeline.DotsPerPixel, scale => path.Scaled(scale).Added, Draw),
            Pixels pixels when !Native.Available => Scopes.Acquired(IO.lift(() => pixels.Bitmap()))
                .Map<Func<DisplayPipeline, System.Drawing.Rectangle, Fin<Unit>>>(image => (pipeline, area) => Laid(pipeline, image, area)),
            Pixels => Added.Map<Func<DisplayPipeline, System.Drawing.Rectangle, Fin<Unit>>>(handle => (pipeline, area) => Draw(pipeline, handle, area)),
        };

    private static IO<Func<DisplayPipeline, System.Drawing.Rectangle, Fin<Unit>>> Sized<TSize, T>(
        Func<DisplayPipeline, System.Drawing.Rectangle, TSize> size, Func<TSize, IO<T>> made, Func<DisplayPipeline, T, System.Drawing.Rectangle, Fin<Unit>> draw) where TSize : IEquatable<TSize>
        => from scope in IO.env
           from held in IO.lift(static () => Ref(Option<Owned<(TSize Size, T Value)>>.None))
           select fun((DisplayPipeline pipeline, System.Drawing.Rectangle area) => {
               TSize wanted = size(pipeline, area);
               return held.Value.Map(static drawn => drawn.Value).Filter(drawn => drawn.Size.Equals(wanted)).Match(
                   Some: IO.pure,
                   None: () => Scopes.Replace(held, made(wanted).Map(value => (Size: wanted, Value: value))))
                   .Scoped(Some(scope)).RunSafe().Bind(drawn => draw(pipeline, drawn.Value, area));
           });

    private static Fin<Unit> Laid(DisplayPipeline pipeline, DisplayBitmap image, System.Drawing.Rectangle area)
        => Try.lift(() => pipeline.DrawBitmap(image, area.X, area.Y, area.Width, area.Height)).Run();

    internal unsafe IO<rhino_handle> Added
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
                    return DisplayNative.rhino_drawing_add(session, &drawing, handle);
                }
            })),
            Path path => path.Fill.Bind(static fill => fill switch {
                PathFill.Texture { Image: var image } => Some(image),
                System.Drawing.Color or ColorGradient => Option<Pixels>.None,
            })
                .Traverse(static image => Scopes.Owned(image.Added))
                .As()
                .Bind(texture => Native.Acquire(path, (session, handle) => Outlined(session, path, texture.Map(static owned => owned.Value), handle))
                    .Ensuring(texture.Traverse(static owned => owned.Release).As())),
        };

    private static unsafe Fin<Unit> Draw(DisplayPipeline pipeline, rhino_handle drawing, System.Drawing.Rectangle destination)
        => Native.Call<Unit>((typeof(DisplayImage), destination), (session, _) => {
            rhino_status status = DisplayNative.rhino_drawing_draw(session, (CRhinoDisplayPipeline*)Interop.NativeNonConstPointer(pipeline), drawing, destination);
            GC.KeepAlive(pipeline);
            return status;
        }).RunSafe();

    private static unsafe rhino_status Outlined(rhino_session* session, Path path, Option<rhino_handle> texture, rhino_handle* handle) {
        rhino_path_segment[] segments = [.. path.Segments];
        float[] pattern = path.Stroke.Map(static pen => pen.PatternAsArray()).IfNone([]);
        Option<PathFill> paint = path.Fill.Filter(static fill => fill is not ColorGradient gradient || gradient.Enabled);
        ColorStop[] stops = paint.Bind(static fill => fill switch {
            ColorGradient gradient => Some(gradient.GetColorStops()),
            System.Drawing.Color or PathFill.Texture => Option<ColorStop[]>.None,
        }).IfNone([]);
        rhino_color[] colors = [.. stops.Select(static stop => Native.Argb(stop.Color))];
        float[] positions = [.. stops.Select(static stop => (float)stop.Position)];
        fixed (rhino_path_segment* rows = segments)
        fixed (float* dashes = pattern)
        fixed (rhino_color* tints = colors)
        fixed (float* places = positions) {
            (nint dashed, nint tinted, nint placed) = ((nint)dashes, (nint)tints, (nint)places);
            rhino_pen pen = path.Stroke.Map(stroke => Pen(stroke, dashed, pattern.Length)).IfNone(default(rhino_pen));
            rhino_drawing drawing = new() {
                kind = rhino_drawing_kind.path,
                data = new() {
                    path = new() {
                        segments = rows,
                        count = (nuint)segments.Length,
                        stroke = path.Stroke.IsSome ? &pen : null,
                        fill = paint.Match(
                            Some: fill => Filled(fill, texture, tinted, placed, (nuint)stops.Length),
                            None: static () => new rhino_path_fill { kind = rhino_path_fill_kind.none }),
                    },
                },
            };
            return DisplayNative.rhino_drawing_add(session, &drawing, handle);
        }
    }

    private static unsafe rhino_path_fill Filled(PathFill fill, Option<rhino_handle> texture, nint colors, nint stops, nuint count)
        => fill switch {
            System.Drawing.Color color => new() { kind = rhino_path_fill_kind.color, data = new() { color = Native.Argb(color) } },
            ColorGradient gradient => new() {
                kind = rhino_path_fill_kind.gradient,
                data = new() {
                    gradient = new() {
                        colors = (rhino_color*)colors,
                        stops = (float*)stops,
                        count = count,
                        from = new Vector2d(gradient.StartPoint.X, gradient.StartPoint.Y),
                        to = new Vector2d(gradient.EndPoint.X, gradient.EndPoint.Y),
                        repeat = (float)gradient.Repeat,
                        radial = gradient.GradientType is GradientType.Radial,
                    },
                },
            },
            PathFill.Texture { Placement: var placement, Opacity: var opacity } => new() {
                kind = rhino_path_fill_kind.texture,
                data = new() { texture = new() { placement = placement, bitmap = texture.IfNone(default(rhino_handle)), opacity = opacity } },
            },
        };

    private static unsafe rhino_pen Pen(DisplayPen stroke, nint pattern, int count) {
        (float position, float thickness, float end) = stroke.TaperAsArray() switch {
            [_, var middle, var last] => (middle.X, middle.Y, last.Y),
            [_, var last] => (0f, -1f, last.Y),
            _ => (0f, -1f, -1f),
        };
        return new() {
            pattern = (float*)pattern,
            pattern_count = (nuint)count,
            color = Native.Argb(stroke.Color),
            halo = Native.Argb(stroke.HaloColor),
            cap = (uint)stroke.CapStyle,
            join = (uint)stroke.JoinStyle,
            thickness_space = (uint)stroke.ThicknessSpace,
            pattern_offset = stroke.PatternOffset,
            pattern_scale = stroke.PatternScale,
            thickness = stroke.Thickness,
            taper_position = position,
            taper_thickness = thickness,
            end_thickness = end,
            halo_thickness = stroke.HaloThickness,
            pattern_by_segment = stroke.PatternBySegment,
            pattern_autoscale = stroke.PatternAutoscale,
            pattern_world_lengths = stroke.PatternLengthInWorldUnits,
        };
    }
}
