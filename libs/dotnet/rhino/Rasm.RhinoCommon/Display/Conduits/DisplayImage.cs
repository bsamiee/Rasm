using System.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Display;
using Rhino.Runtime;
using Rhino.UI;

namespace Rasm.RhinoCommon.Display.Conduits;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum<uint>]
public sealed partial class DisplayPixelFormat {
    public static readonly DisplayPixelFormat Rgba32f = new(0u, 16);
    public static readonly DisplayPixelFormat Rgba16f = new(1u, 8);
    public static readonly DisplayPixelFormat Rgba8 = new(2u, 4);
    public static readonly DisplayPixelFormat Bgra8 = new(3u, 4);

    public int Bytes { get; }
}

public sealed record ScreenPath(params Seq<PathFigure> Figures) {
    internal rasm_rhino_path_segment[] Rows
        => [.. Figures.Bind(static figure => Seq(figure.Start)
            .Cons(figure.Segments.Map(static segment => segment.Points))
            .Map((points, index) => Segment(points, starts: index is 0, closes: figure.Closed && index == figure.Segments.Count)))];

    private static rasm_rhino_path_segment Segment(Seq<PointF> points, bool starts, bool closes) {
        rasm_rhino_path_segment segment = new() { point_count = (uint)points.Count, starts = starts, closes = closes };
        points.Map(static point => new Vector2d(point.X, point.Y)).AsSpan().CopyTo(segment.points);
        return segment;
    }
}

public sealed record PathFigure(PointF Start, Seq<PathSegment> Segments, bool Closed = false);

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
    public sealed record Svg(string Text, Size Pixels) : DisplayImage;
    public sealed record Pixels(ReadOnlyMemory<byte> Data, Size Size) : DisplayImage {
        public DisplayPixelFormat Format { get; init; } = DisplayPixelFormat.Bgra8;
        public bool BottomUp { get; init; }
    }
    public sealed record Path(ScreenPath Outline) : DisplayImage {
        public Option<PathFill> Fill { get; init; }
        public Option<DisplayPen> Stroke { get; init; }
    }

    // --- [NATIVE]

    internal unsafe IO<rasm_rhino_handle> Added
        => this switch {
            Svg { Text: var text, Pixels: var size } => IO.lift(() => Optional(DrawingUtilities.PixelsFromSvg(text, size.Width, size.Height, premultiplyAlpha: false, Color.Empty, adjustForDarkMode: false))
                    .ToFin(Fault.Of(RhinoReason.Declined, (Type: typeof(Svg), Size: size))))
                .Bind(bytes => new Pixels(bytes, size) { Format = DisplayPixelFormat.Rgba8 }.Added),
            Pixels pixels => Native.Acquire(pixels, (session, handle) => {
                fixed (byte* bytes = pixels.Data.Span) {
                    rasm_rhino_drawing drawing = new() {
                        kind = rasm_rhino_drawing_kind.bitmap,
                        data = new() {
                            bitmap = new() {
                                data = bytes,
                                length = (nuint)pixels.Data.Length,
                                stride = (nuint)(pixels.Size.Width * pixels.Format.Bytes),
                                region = new Rectangle(Point.Empty, pixels.Size),
                                format = pixels.Format.Key,
                                pixel_size = (uint)pixels.Format.Bytes,
                                bottom_up = pixels.BottomUp,
                            },
                        },
                    };
                    return HostNative.rasm_rhino_drawing_add(session, &drawing, handle);
                }
            }),
            Path path => path.Fill.Bind(static fill => fill switch {
                PathFill.Texture { Image: var image } => Some(image),
                PathFill.Solid or PathFill.Gradient => Option<Pixels>.None,
            })
                .Traverse(static image => Products.Owned(image.Added))
                .As()
                .Bind(texture => Native.Acquire(path, (session, handle) => Outlined(session, path, texture.Map(static owned => owned.Value), handle))
                    .Bind(added => texture.Traverse(static owned => owned.Release).As().Map(_ => added))),
        };

    internal unsafe Fin<Unit> Draw(DisplayPipeline pipeline, rasm_rhino_handle drawing, Rectangle destination)
        => Native.Call<Unit>((Type: GetType(), Destination: destination), (session, _) => {
            rasm_rhino_status status = HostNative.rasm_rhino_drawing_draw(session, (void*)Interop.NativeNonConstPointer(pipeline), drawing, destination);
            GC.KeepAlive(pipeline);
            return status;
        }).RunSafe();

    private static unsafe rasm_rhino_status Outlined(rasm_rhino_session* session, Path path, Option<rasm_rhino_handle> texture, rasm_rhino_handle* handle) {
        rasm_rhino_path_segment[] segments = path.Outline.Rows;
        float[] pattern = path.Stroke.Map(static pen => pen.PatternAsArray()).IfNone([]);
        ColorStop[] stops = path.Fill.Bind(static fill => fill switch {
            PathFill.Gradient { Value: var gradient } => Some(gradient.GetColorStops()),
            PathFill.Solid or PathFill.Texture => Option<ColorStop[]>.None,
        }).IfNone([]);
        rasm_rhino_color[] colors = [.. stops.Select(static stop => Native.Argb(stop.Color))];
        float[] positions = [.. stops.Select(static stop => (float)stop.Position)];
        fixed (rasm_rhino_path_segment* rows = segments)
        fixed (float* dashes = pattern)
        fixed (rasm_rhino_color* tints = colors)
        fixed (float* places = positions) {
            (nint dashed, nint tinted, nint placed) = ((nint)dashes, (nint)tints, (nint)places);
            rasm_rhino_pen pen = path.Stroke.Map(stroke => Pen(stroke, dashed, pattern.Length)).IfNone(default(rasm_rhino_pen));
            rasm_rhino_drawing drawing = new() {
                kind = rasm_rhino_drawing_kind.path,
                data = new() {
                    path = new() {
                        segments = rows,
                        count = (nuint)segments.Length,
                        stroke = path.Stroke.IsSome ? &pen : null,
                        fill = path.Fill.Match(
                            Some: fill => Filled(fill, texture, tinted, placed, (nuint)stops.Length),
                            None: static () => new rasm_rhino_path_fill { kind = rasm_rhino_path_fill_kind.none }),
                    },
                },
            };
            return HostNative.rasm_rhino_drawing_add(session, &drawing, handle);
        }
    }

    private static unsafe rasm_rhino_path_fill Filled(PathFill fill, Option<rasm_rhino_handle> texture, nint colors, nint stops, nuint count)
        => fill switch {
            PathFill.Solid { Color: var color } => new() { kind = rasm_rhino_path_fill_kind.color, data = new() { color = Native.Argb(color) } },
            PathFill.Gradient { Value: var gradient } => new() {
                kind = rasm_rhino_path_fill_kind.gradient,
                data = new() {
                    gradient = new() {
                        colors = (rasm_rhino_color*)colors,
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
                kind = rasm_rhino_path_fill_kind.texture,
                data = new() { texture = new() { placement = placement, bitmap = texture.IfNone(default(rasm_rhino_handle)), opacity = opacity } },
            },
        };

    private static unsafe rasm_rhino_pen Pen(DisplayPen stroke, nint pattern, int count) {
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
