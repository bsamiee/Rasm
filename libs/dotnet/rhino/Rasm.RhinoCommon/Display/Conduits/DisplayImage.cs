using System.Drawing;
using System.Drawing.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino.Display;
using Rhino.Runtime;
using Rhino.UI;
using SkiaSharp;

namespace Rasm.RhinoCommon.Display.Conduits;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<uint>]
public sealed partial class DisplayPixelFormat {
    public static readonly DisplayPixelFormat Rgba32f = new((uint)rhino_pixel_format.rgba32f, SKColorType.RgbaF32);
    public static readonly DisplayPixelFormat Rgba16f = new((uint)rhino_pixel_format.rgba16f, SKColorType.RgbaF16);
    public static readonly DisplayPixelFormat Rgba8 = new((uint)rhino_pixel_format.rgba8, SKColorType.Rgba8888);
    public static readonly DisplayPixelFormat Bgra8 = new((uint)rhino_pixel_format.bgra8, SKColorType.Bgra8888);

    public SKColorType Layout { get; }

    internal Fin<(PixelExtent Extent, int Stride)> Storage(Size size, nuint stride, nuint length)
        => PixelExtent.Validated(size.Width, size.Height).Bind(extent => stride <= int.MaxValue && length <= int.MaxValue
            && (long)stride % Layout.GetBytesPerPixel() == 0 && (long)stride / Layout.GetBytesPerPixel() >= extent.Width
            && (long)stride * extent.Height == (long)length
                ? Fin.Succ((extent, (int)stride))
                : Fault.Of(RhinoReason.OutOfRange, (size, stride, length)));
}

public sealed record ScreenPath(params Seq<PathFigure> Figures) {
    internal rhino_path_segment[] Rows => [.. Figures.Bind(static figure => figure.Rows)];
}

public sealed record PathFigure(PointF Start, Seq<PathSegment> Segments, bool Closed = false) {
    internal Seq<rhino_path_segment> Rows
        => Seq(Start).Cons(Segments.Map(static segment => segment.Points)).Map((points, index) => {
            rhino_path_segment row = new() { point_count = (uint)points.Count, starts = index is 0, closes = Closed && index == Segments.Count };
            points.Map(static point => new Vector2d(point.X, point.Y)).AsSpan().CopyTo(row.points);
            return row;
        });
}

public closed record PathSegment {
    public sealed record Line(PointF To) : PathSegment;
    public sealed record Quadratic(PointF Control, PointF To) : PathSegment;
    public sealed record Cubic(PointF First, PointF Second, PointF To) : PathSegment;

    internal Seq<PointF> Points
        => this switch {
            Line { To: var to } => [to],
            Quadratic { Control: var control, To: var to } => [control, to],
            Cubic { First: var first, Second: var second, To: var to } => [first, second, to],
        };
}

public closed record PathFill {
    public sealed record Solid(Color Color) : PathFill;
    public sealed record Gradient(ColorGradient Value) : PathFill;
    public sealed record Texture(DisplayImage.Pixels Image, Transform Placement, float Opacity = 1f) : PathFill;
}

public closed record DisplayImage {
    public sealed record Svg(string Text, Size Size) : DisplayImage;
    public sealed record Pixels(ReadOnlyMemory<byte> Data, Size Size) : DisplayImage {
        public DisplayPixelFormat Format { get; init; } = DisplayPixelFormat.Bgra8;
        public bool BottomUp { get; init; }
        public Option<int> RowBytes { get; init; }

        public static Fin<Pixels> Of(SKImage image) {
            DisplayPixelFormat format = toSeq(DisplayPixelFormat.Items).Find(held => held.Layout == image.ColorType).IfNone(DisplayPixelFormat.Rgba8);
            SKImageInfo info = image.Info.WithColorType(format.Layout).WithAlphaType(SKAlphaType.Unpremul);
            byte[] pixels = GC.AllocateUninitializedArray<byte>(checked((int)info.BytesSize64));
            unsafe {
                fixed (byte* start = pixels)
                    return Fault.Unless(image.ReadPixels(info, (nint)start, info.RowBytes), RhinoReason.Declined, info)
                        .Map(_ => new Pixels(pixels, new Size(info.Width, info.Height)) { Format = format });
            }
        }

        public static Fin<Pixels> Of(Eto.Drawing.Bitmap bitmap) {
            using Eto.Drawing.BitmapData rows = bitmap.Lock();
            SKColorType layout = (rows.TranslateArgbToData(Eto.Drawing.Colors.Red.ToArgb()) & 0xFF) is 0xFF ? SKColorType.Rgba8888 : SKColorType.Bgra8888;
            SKImageInfo info = new(bitmap.Width, bitmap.Height, layout, rows.PremultipliedAlpha ? SKAlphaType.Premul : SKAlphaType.Unpremul);
            using SKImage? image = rows.BytesPerPixel == layout.GetBytesPerPixel() && rows.ScanWidth >= info.RowBytes
                ? SKImage.FromPixels(info, rows.Data, rows.ScanWidth) : null;
            return Optional(image).Match(Some: static held => Of(held), None: () => {
                int[] colors = [.. rows.GetPixels().Select(static pixel => pixel.ToArgb())];
                return new Pixels(System.Runtime.InteropServices.MemoryMarshal.AsBytes(colors.AsSpan()).ToArray(), new Size(bitmap.Width, bitmap.Height));
            });
        }

        internal Fin<int> Stride
            => Format.Storage(Size, RowBytes.Match(
                Some: static bytes => (nuint)bytes, None: () => (nuint)Size.Width * (nuint)Format.Layout.GetBytesPerPixel()), (nuint)Data.Length)
                .Map(static storage => storage.Stride);

        internal Fin<DisplayBitmap> Bitmap()
            => Stride.Bind(stride => Try.lift(() => {
                SKImageInfo info = new(Size.Width, Size.Height, Format.Layout, SKAlphaType.Unpremul);
                using Bitmap bitmap = new(Size.Width, Size.Height, System.Drawing.Imaging.PixelFormat.Format32bppArgb);
                BitmapData rows = bitmap.LockBits(new Rectangle(System.Drawing.Point.Empty, Size), ImageLockMode.WriteOnly, bitmap.PixelFormat);
                bool copied;
                try {
                    unsafe {
                        fixed (byte* data = Data.Span) {
                            using SKPixmap source = new(info, (nint)data, stride);
                            copied = source.ReadPixels(info.WithColorType(SKColorType.Bgra8888), rows.Scan0, rows.Stride);
                        }
                    }
                } finally {
                    bitmap.UnlockBits(rows);
                }

                return Fault.Unless(copied, RhinoReason.Declined, info).Map(_ => {
                    bitmap.RotateFlip(BottomUp ? RotateFlipType.RotateNoneFlipY : RotateFlipType.RotateNoneFlipNone);
                    return new DisplayBitmap(bitmap);
                });
            }).Run());
    }
    public sealed record Path(ScreenPath Outline) : DisplayImage {
        public Option<PathFill> Fill { get; init; }
        public Option<DisplayPen> Stroke { get; init; }
    }

    // --- [NATIVE]

    internal unsafe IO<rhino_handle> Added
        => this switch {
            Svg { Text: var text, Size: var size } => IO.lift(() => PixelExtent.Validated(size.Width, size.Height).Bind(extent =>
                    Optional(DrawingUtilities.PixelsFromSvg(text, extent.Width, extent.Height, premultiplyAlpha: false, Color.Empty))
                    .ToFin(Fault.Of(RhinoReason.Declined, (Type: typeof(Svg), Size: size)))))
                .Bind(bytes => new Pixels(bytes, size) { Format = DisplayPixelFormat.Rgba8 }.Added),
            Pixels pixels => IO.lift(() => pixels.Stride).Bind(stride => Native.Acquire(pixels, (session, handle) => {
                fixed (byte* bytes = pixels.Data.Span) {
                    rhino_drawing drawing = new() {
                        kind = rhino_drawing_kind.bitmap,
                        data = new() {
                            bitmap = new() {
                                data = bytes,
                                length = (nuint)pixels.Data.Length,
                                stride = (nuint)stride,
                                region = new Rectangle(System.Drawing.Point.Empty, pixels.Size),
                                format = (rhino_pixel_format)pixels.Format.Key,
                                pixel_size = (uint)pixels.Format.Layout.GetBytesPerPixel(),
                                bottom_up = pixels.BottomUp,
                            },
                        },
                    };
                    return HostNative.rhino_drawing_add(session, &drawing, handle);
                }
            })),
            Path path => path.Fill.Bind(static fill => fill switch {
                PathFill.Texture { Image: var image } => Some(image),
                PathFill.Solid or PathFill.Gradient => Option<Pixels>.None,
            })
                .Traverse(static image => Scopes.Owned(image.Added))
                .As()
                .Bind(texture => Native.Acquire(path, (session, handle) => Outlined(session, path, texture.Map(static owned => owned.Value), handle))
                    .Ensuring(texture.Traverse(static owned => owned.Release).As())),
        };

    internal unsafe Fin<Unit> Draw(DisplayPipeline pipeline, rhino_handle drawing, Rectangle destination)
        => Native.Call<Unit>((Type: GetType(), Destination: destination), (session, _) => {
            rhino_status status = HostNative.rhino_drawing_draw(session, (void*)Interop.NativeNonConstPointer(pipeline), drawing, destination);
            GC.KeepAlive(pipeline);
            return status;
        }).RunSafe();

    private static unsafe rhino_status Outlined(rhino_session* session, Path path, Option<rhino_handle> texture, rhino_handle* handle) {
        rhino_path_segment[] segments = path.Outline.Rows;
        float[] pattern = path.Stroke.Map(static pen => pen.PatternAsArray()).IfNone([]);
        ColorStop[] stops = path.Fill.Bind(static fill => fill switch {
            PathFill.Gradient { Value: var gradient } => Some(gradient.GetColorStops()),
            PathFill.Solid or PathFill.Texture => Option<ColorStop[]>.None,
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
                        fill = path.Fill.Match(
                            Some: fill => Filled(fill, texture, tinted, placed, (nuint)stops.Length),
                            None: static () => new rhino_path_fill { kind = rhino_path_fill_kind.none }),
                    },
                },
            };
            return HostNative.rhino_drawing_add(session, &drawing, handle);
        }
    }

    private static unsafe rhino_path_fill Filled(PathFill fill, Option<rhino_handle> texture, nint colors, nint stops, nuint count)
        => fill switch {
            PathFill.Solid { Color: var color } => new() { kind = rhino_path_fill_kind.color, data = new() { color = Native.Argb(color) } },
            PathFill.Gradient { Value: var gradient } => new() {
                kind = rhino_path_fill_kind.gradient,
                data = new() {
                    gradient = new() {
                        colors = (rhino_color*)colors,
                        stops = (float*)stops,
                        count = count,
                        from = new Vector2d(gradient.StartPoint.X, gradient.StartPoint.Y),
                        to = new Vector2d(gradient.EndPoint.X, gradient.EndPoint.Y),
                        repeat = (float)gradient.Repeat,
                        radial = gradient.GradientType is GradientType.Radial or GradientType.RadialDisabled,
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
