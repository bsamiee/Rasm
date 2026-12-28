using System.Drawing;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;
using UnitsNet;

namespace Rasm.RhinoCommon.Display.Drawing;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record DrawnLength {
    public sealed record Pixels(double Count) : DrawnLength;
    public sealed record Paper(Length Length) : DrawnLength;
    public sealed record Model(double Units) : DrawnLength;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class FrameDrawing {
    private static readonly double s_pixelsPerMillimeter = 96d * Length.FromMillimeters(1d).Inches.ToDouble();

    extension(DisplayPipeline pipeline) {
        private unsafe Option<rhino_frame> Facts {
            get {
                if (!Native.Available)
                    return None;
                rhino_frame frame = default;
                rhino_status status = HostNative.rhino_frame_read((CRhinoDisplayPipeline*)Interop.NativeNonConstPointer(pipeline), RhinoMath.ZeroTolerance, &frame, pass: null);
                GC.KeepAlive(pipeline);
                return Conversions.Present(status is rhino_status.done, frame);
            }
        }

        public bool IsCapturing
            => pipeline.Facts.Map(static frame => (frame.flags & (rhino_frame_flags.requires_complete_draw | rhino_frame_flags.printing | rhino_frame_flags.view_capture)) is not rhino_frame_flags.none)
                .IfNone(() => pipeline.IsPrinting || pipeline.IsInViewCapture);

        // --- [LENGTHS]

        internal (double Pixel, double Paper, double Width) Scale
            => pipeline.Facts.Map(static frame => (frame.pixel_scale, frame.paper_scale, frame.width_scale)).IfNone((1d, s_pixelsPerMillimeter, s_pixelsPerMillimeter));

        public Option<double> PixelsOf(DrawnLength length, Point3d at)
            => length switch {
                DrawnLength.Pixels { Count: var count } => count * pipeline.Scale.Pixel,
                DrawnLength.Paper { Length: var size } => size.Millimeters.ToDouble() * pipeline.Scale.Paper,
                DrawnLength.Model { Units: var units } => pipeline.PixelsPerUnit(at).Map(pixels => units * pixels),
            };

        public Option<double> UnitsOf(DrawnLength length, Point3d at)
            => length is DrawnLength.Model { Units: var units } ? units
                : from pixels in pipeline.PixelsOf(length, at)
                  from scale in pipeline.PixelsPerUnit(at)
                  select pixels / scale;

        internal DisplayPen PenOf(DisplayPen stated, Option<DrawnLength> width = default) {
            (double pixel, _, double paper) = pipeline.Scale;
            (double thickness, CoordinateSystem space) = width.Match(
                Some: length => length switch {
                    DrawnLength.Pixels { Count: var count } => (count * pixel, CoordinateSystem.Screen),
                    DrawnLength.Paper { Length: var size } => (size.Millimeters.ToDouble() * paper, CoordinateSystem.Screen),
                    DrawnLength.Model { Units: var units } => (units, CoordinateSystem.World),
                },
                None: () => (stated.Thickness * (stated.ThicknessSpace is CoordinateSystem.Screen ? pixel : 1d), stated.ThicknessSpace));
            float factor = stated.Thickness > 0f ? (float)(thickness / stated.Thickness) : 1f;
            DisplayPen pen = stated.Duplicate();
            pen.ThicknessSpace = space;
            pen.HaloThickness *= factor;
            pen.PatternScale *= stated.PatternLengthInWorldUnits ? 1f : (float)pixel;
            pen.Thickness = stated.Thickness > 0f || width.IsSome ? (float)thickness : 0f;
            _ = stated.TaperAsArray() switch {
                [var start, var middle, var end] => fun(() => pen.SetTaper(start.Y * factor, end.Y * factor, new Point2f(middle.X, middle.Y * factor)))(),
                [var start, var end] => fun(() => pen.SetTaper(start.Y * factor, end.Y * factor, new Point2f(0f, -1f)))(),
                _ => unit,
            };
            return pen;
        }

        internal float PixelsOf(DisplayPen stated, Option<DrawnLength> width, Point3d at)
            => pipeline.PenOf(stated, width) switch {
                { ThicknessSpace: CoordinateSystem.World } pen => (float)pipeline.PixelsOf(new DrawnLength.Model(pen.Thickness), at).IfNone(pen.Thickness),
                var pen => pen.Thickness,
            };

        private Option<double> PixelsPerUnit(Point3d at)
            => pipeline.Viewport is { } viewport && viewport.GetWorldToScreenScale(at, out double dots) && dots > 0d && pipeline.DpiScale > 0f ? dots / pipeline.DpiScale : None;

        // --- [DRAWS]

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
                return HostNative.rhino_frame_draw_nested((CRhinoDisplayPipeline*)Interop.NativeNonConstPointer(pipeline), &nested);
            }, pipeline)));

        public unsafe Fin<Unit> DrawCapturedFrame(ViewportInfo destination, bool refresh = true)
            => Try.lift(pipeline.Flush).Run().Bind(_ => Native.Value<Unit>(destination, _ => HostNative.rhino_frame_draw_captured(
                (CRhinoDisplayPipeline*)Interop.NativeNonConstPointer(pipeline), (ON_Viewport*)Interop.NativeNonConstPointer(destination), refresh), pipeline, destination));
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
}
