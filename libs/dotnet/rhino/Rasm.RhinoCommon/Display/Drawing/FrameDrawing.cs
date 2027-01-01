using System.Drawing;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Documents.Objects;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Display.Drawing;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record DrawnLength {
    public sealed record Pixels(double Count) : DrawnLength;
    public sealed record Paper(UnitsNet.Length Length) : DrawnLength;
    public sealed record Model(double Units) : DrawnLength;
}

public sealed class FrameMetrics {
    private static readonly double s_pixelsPerMillimeter = 96d * UnitsNet.Length.FromMillimeters(1d).Inches.ToDouble();
    private readonly double _density;
    private readonly double _paper;
    private readonly double _width;

    internal DisplayPipeline Pipeline { get; }
    internal double Pixel { get; }
    public bool IsCapturing { get; }

    public FrameMetrics(DisplayPipeline pipeline) {
        Pipeline = pipeline;
        _density = pipeline.DpiScale is > 0f and var density ? density : 1d;
        (Pixel, _paper, _width, IsCapturing) = pipeline.FrameInfo(pipeline).Match(
            Succ: static frame => (frame.pixel_scale, frame.paper_scale, frame.width_scale, frame.IsCapturing),
            Fail: _ => (1d, s_pixelsPerMillimeter, s_pixelsPerMillimeter, pipeline.IsPrinting || pipeline.IsInViewCapture));
    }

    public double DotsPerPixel => Pixel * _density;

    public Option<double> PixelsOf(DrawnLength length, Point3d at)
        => length switch {
            DrawnLength.Pixels { Count: var count } => count * Pixel,
            DrawnLength.Paper { Length: var size } => size.Millimeters.ToDouble() * _paper,
            DrawnLength.Model { Units: var units } => PixelsPerUnit(at).Map(pixels => units * pixels),
        };

    public Option<double> DotsOf(DrawnLength length, Point3d at) => PixelsOf(length, at).Map(pixels => pixels * _density);

    public Option<double> UnitsOf(DrawnLength length, Point3d at)
        => length is DrawnLength.Model { Units: var units } ? units
            : from pixels in PixelsOf(length, at)
              from scale in PixelsPerUnit(at)
              select pixels / scale;

    private Option<double> PixelsPerUnit(Point3d at)
        => Pipeline.Viewport is { } viewport && viewport.GetWorldToScreenScale(at, out double dots) && dots > 0d ? dots / _density : None;

    private (double Thickness, CoordinateSystem Space) Thickness(DisplayPen pen, Option<DrawnLength> width)
        => width.Match(
            Some: length => length switch {
                DrawnLength.Pixels { Count: var count } => (count * Pixel, CoordinateSystem.Screen),
                DrawnLength.Paper { Length: var size } => (size.Millimeters.ToDouble() * _width, CoordinateSystem.Screen),
                DrawnLength.Model { Units: var units } => (units, CoordinateSystem.World),
            },
            None: () => (pen.Thickness * (pen.ThicknessSpace is CoordinateSystem.Screen ? Pixel : 1d), pen.ThicknessSpace));

    internal DisplayPen PenOf(DisplayPen pen, Option<DrawnLength> width = default) {
        (double thickness, CoordinateSystem space) = Thickness(pen, width);
        return pen.Sized(thickness, space, Pixel);
    }

    internal float PixelsOf(DisplayPen pen, Option<DrawnLength> width, Point3d at)
        => Thickness(pen, width) switch {
            (var units, CoordinateSystem.World) => (float)(units * PixelsPerUnit(at).IfNone(1d)),
            (var pixels, _) => (float)pixels,
        };

    public RectangleF Placed(Func<SizeF, RectangleF> area) {
        float scale = (float)DotsPerPixel;
        Rectangle whole = Pipeline.Viewport is { ViewportType: ViewportType.DetailViewport, Bounds: var detail } ? detail
            : Pipeline.IsInTiledDraw(out Size full, out Rectangle tile) ? new Rectangle(-tile.X, -tile.Y, full.Width, full.Height)
            : new Rectangle(System.Drawing.Point.Empty, Pipeline.FrameSize);
        RectangleF stated = area(new SizeF(whole.Width / scale, whole.Height / scale));
        return new RectangleF(whole.X + stated.X * scale, whole.Y + stated.Y * scale, stated.Width * scale, stated.Height * scale);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class FrameDrawing {
    extension(rhino_frame frame) {
        internal bool IsCapturing => (frame.flags & (rhino_frame_flags.requires_complete_draw | rhino_frame_flags.printing | rhino_frame_flags.view_capture)) is not rhino_frame_flags.none;
    }

    extension(DisplayPipeline pipeline) {
        internal unsafe Fin<rhino_frame> FrameInfo(object subject)
            => Native.Value<rhino_frame>(subject, frame => NativeMethods.rhino_frame_read((CRhinoDisplayPipeline*)Interop.NativeNonConstPointer(pipeline),
                RhinoMath.ZeroTolerance, draws: false, frame, pass: null, clip_planes: default), pipeline);

        public bool IsCapturing => pipeline.FrameInfo(pipeline).Match(Succ: static frame => frame.IsCapturing, Fail: _ => pipeline.IsPrinting || pipeline.IsInViewCapture);

        public Fin<Unit> DrawPattern(Seq<Mesh> meshes, GrasshopperDisplayMaterial material, Option<Color> fill = default) {
            Color diffuse = fill.IfNone(material.Diffuse);
            GrasshopperDisplayMaterial shaded = diffuse.ToArgb() == material.Diffuse.ToArgb() ? material : new GrasshopperDisplayMaterial(diffuse) {
                Striping = material.Striping,
                StripeWidth = material.StripeWidth,
                StripeContrast = material.StripeContrast,
                Stippling = material.Stippling,
                StipplingAmount = material.StipplingAmount,
                Desaturation = material.Desaturation,
                ShadeFalseColor = material.ShadeFalseColor,
            };
            return diffuse.A is 0 ? unit
                : new DrawState { DepthWriting = Conversions.Present(diffuse.A < byte.MaxValue, value: false) }.Around(active => {
                    active.DrawMeshesShaded(meshes, shaded);
                    return unit;
                })(pipeline);
        }

        public unsafe Fin<Unit> DrawNestedFrame(DrawFrameStages stages, Option<Guid> mode = default, int level = 1, bool active = false)
            => Try.lift(pipeline.Flush).Run().Bind(_ => Native.Sent(mode, id => Native.Value<Unit>(stages, _ => {
                rhino_frame_nested nested = new() { mode = id, channels = (uint)stages, level = level, active = active };
                return NativeMethods.rhino_frame_draw_nested((CRhinoDisplayPipeline*)Interop.NativeNonConstPointer(pipeline), &nested);
            }, pipeline)));

        public unsafe Fin<Unit> DrawCapturedFrame(ViewportInfo destination, bool refresh = true)
            => Try.lift(pipeline.Flush).Run().Bind(_ => Native.Value<Unit>(destination, _ => NativeMethods.rhino_frame_draw_captured(
                (CRhinoDisplayPipeline*)Interop.NativeNonConstPointer(pipeline), (ON_Viewport*)Interop.NativeNonConstPointer(destination), refresh), pipeline, destination));
    }

    // --- [PENS]

    extension(DisplayPen pen) {
        internal DisplayPen Sized(double thickness, CoordinateSystem space, double pattern) {
            float factor = pen.Thickness > 0f ? (float)(thickness / pen.Thickness) : 1f;
            DisplayPen sized = pen.Duplicate();
            sized.ThicknessSpace = space;
            sized.HaloThickness *= factor;
            sized.PatternScale *= pen.PatternLengthInWorldUnits ? 1f : (float)pattern;
            sized.Thickness = (float)thickness;
            _ = pen.TaperAsArray() switch {
                [var start, var middle, var end] => fun(() => sized.SetTaper(start.Y * factor, end.Y * factor, new Point2f(middle.X, middle.Y * factor)))(),
                [var start, var end] => fun(() => sized.SetTaper(start.Y * factor, end.Y * factor, new Point2f(0f, -1f)))(),
                _ => unit,
            };
            return sized;
        }
    }

    // --- [PIXELS]

    extension(PostProcessFrameBufferEventArgs args) {
        public unsafe Fin<Unit> Read(Action<PixelView> read, bool alpha = false, bool bottomUp = false) {
            if (args.FrameBufferSize is not { Width: > 0, Height: > 0 } size)
                return Fault.Of(RhinoReason.Missing, args.FrameBufferSize);
            DisplayPixelFormat format = DisplayPixelFormat.Bgra8;
            int stride = size.Width * format.Bytes;
            using MemoryOwner<byte> buffer = MemoryOwner<byte>.Allocate(stride * size.Height);
            fixed (byte* data = buffer.Span) {
                if (!args.TryCopyFrameBuffer((nint)data, bottomUp ? -stride : stride, buffer.Length, alpha))
                    return Fault.Of(RhinoReason.Declined, size);
            }

            read(new PixelView(size, stride, format, buffer.Span, bottomUp));
            return unit;
        }
    }

    // --- [FACES]

    extension(GeometryBase geometry) {
        public IO<GeometryBase> DuplicateFaces(Seq<ComponentIndex> faces)
            => geometry switch {
                _ when faces.IsEmpty => IO.pure(geometry),
                Mesh mesh => Scopes.Acquired(Calls.Copied(mesh)).Bind(copy => Scopes.Acquired(Calls.Of(() => copy.Faces.ExtractFaces(faces.Map(static face => face.Index)))))
                    .Map<GeometryBase>(static part => part),
                Brep brep => Cut(brep, faces),
                Extrusion extrusion => Scopes.Acquired(Calls.Of(() => extrusion.ToBrep(splitKinkyFaces: false)))
                    .Bind(brep => Cut(brep, faces.Map(extrusion.GetBrepFormComponentIndex))),
                SubD subd => use(static () => SubDToBrepOptions.DefaultUnpacked).Bind(options => Scopes.Acquired(Calls.Of(() => subd.ToBrep(options))))
                    .Bind(brep => Cut(brep, toSeq(brep.Faces).Filter(face => subd.FaceOf(face).Exists(part => faces.Exists(part.Equals))).Map(static face => face.ComponentIndex()).Strict())),
                _ => IO.fail<GeometryBase>(Fault.Of(RhinoReason.Unsupported, geometry.ObjectType)),
            };
    }

    private static IO<GeometryBase> Cut(Brep source, Seq<ComponentIndex> faces)
        => Scopes.Acquired(Calls.Of(() => source.DuplicateSubBrep(faces.Map(static face => face.Index)))).Map<GeometryBase>(static brep => brep);
}
