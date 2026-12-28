using System.ComponentModel;
using System.Drawing;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Display.Drawing;

using UnitsNet;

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
        private unsafe Option<rhino_frame> Facts
            => Native.Value<rhino_frame>(pipeline, frame => HostNative.rhino_frame_read((CRhinoDisplayPipeline*)Interop.NativeNonConstPointer(pipeline),
                RhinoMath.ZeroTolerance, draws: false, frame, pass: null, clip_planes: default), pipeline).ToOption();

        public bool IsCapturing
            => pipeline.Facts.Map(static frame => (frame.flags & (rhino_frame_flags.requires_complete_draw | rhino_frame_flags.printing | rhino_frame_flags.view_capture)) is not rhino_frame_flags.none)
                .IfNone(() => pipeline.IsPrinting || pipeline.IsInViewCapture);

        // --- [LENGTHS]

        internal (double Pixel, double Paper, double Width) Scale
            => pipeline.Facts.Map(static frame => (frame.pixel_scale, frame.paper_scale, frame.width_scale)).IfNone((1d, s_pixelsPerMillimeter, s_pixelsPerMillimeter));

        private double Density => pipeline.DpiScale is > 0f and var density ? density : 1d;

        internal double DotsPerPixel => pipeline.Scale.Pixel * pipeline.Density;

        [Description("In pixels of 1/96 inch on screen, which Rhino multiplies by the scale of the screen itself for pens and points")]
        public Option<double> PixelsOf(DrawnLength length, Point3d at)
            => length switch {
                DrawnLength.Pixels { Count: var count } => count * pipeline.Scale.Pixel,
                DrawnLength.Paper { Length: var size } => size.Millimeters.ToDouble() * pipeline.Scale.Paper,
                DrawnLength.Model { Units: var units } => pipeline.PixelsPerUnit(at).Map(pixels => units * pixels),
            };

        [Description("In pixels of the picture drawn, as Rhino takes them for flat text, pictures, sprites, arrowheads and rectangles")]
        public Option<double> DotsOf(DrawnLength length, Point3d at) => pipeline.PixelsOf(length, at).Map(pixels => pixels * pipeline.Density);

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
            return stated.Sized(thickness, space, pixel);
        }

        internal float PixelsOf(DisplayPen stated, Option<DrawnLength> width, Point3d at)
            => pipeline.PenOf(stated, width) switch {
                { ThicknessSpace: CoordinateSystem.World } pen => (float)pipeline.PixelsOf(new DrawnLength.Model(pen.Thickness), at).IfNone(pen.Thickness),
                var pen => pen.Thickness,
            };

        private Option<double> PixelsPerUnit(Point3d at)
            => pipeline.Viewport is { } viewport && viewport.GetWorldToScreenScale(at, out double dots) && dots > 0d ? dots / pipeline.Density : None;

        // --- [PLACES]

        [Description("Where a flat drawing goes in the picture drawn. The area is stated in pixels of 1/96 inch from the upper left of a view of the size given, so it keeps its place and size on every screen, in a print and across the tiles of a large capture")]
        public RectangleF Placed(Func<SizeF, RectangleF> area) {
            float scale = (float)pipeline.DotsPerPixel;
            Rectangle whole = pipeline.IsInTiledDraw(out Size full, out Rectangle tile) ? new Rectangle(-tile.X, -tile.Y, full.Width, full.Height)
                : pipeline.Viewport is { ViewportType: ViewportType.DetailViewport, Bounds: var detail } ? detail
                : new Rectangle(System.Drawing.Point.Empty, pipeline.FrameSize);
            RectangleF stated = area(new SizeF(whole.Width / scale, whole.Height / scale));
            return new RectangleF(whole.X + stated.X * scale, whole.Y + stated.Y * scale, stated.Width * scale, stated.Height * scale);
        }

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
                    .Bind(brep => Cut(brep, toSeq(brep.Faces).Filter(face => face.ProxyBrepSubDFaceId switch {
                        0 => subd.ClosestPoint(face.PointAt(face.Domain(0).Mid, face.Domain(1).Mid), out Point3d _, out SubDComponentParameter parameter)
                            && faces.Exists(part => part.Index == parameter.ActiveFaceId),
                        var id => faces.Exists(part => part.Index == id),
                    }).Map(static face => face.ComponentIndex()).Strict())),
                _ => IO.fail<GeometryBase>(Fault.Of(RhinoReason.Unsupported, geometry.ObjectType)),
            };
    }

    private static IO<GeometryBase> Cut(Brep source, Seq<ComponentIndex> faces)
        => Scopes.Acquired(Calls.Of(() => source.DuplicateSubBrep(faces.Map(static face => face.Index)))).Map<GeometryBase>(static brep => brep);
}
