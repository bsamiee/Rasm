using System.Collections.Generic;
using System.Drawing;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.Traversals;
using Rhino.ApplicationSettings;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Display.Drawing;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class GraphicScene {
    private const float ModeWidth = -1f;

    private sealed class Drawing(HashMap<GraphicStage, Func<FrameMetrics, Fin<Unit>>> stages, BoundingBox still, Seq<Graphic> moving) {
        private LanguageExt.HashSet<(GraphicStage, Error)> _told = [];

        internal BoundingBox Bounds => BoundingBox.Union(still, Graphic.Joined(moving, Transform.Identity));
        internal bool Draws(Option<GraphicStage> stage) => stage.Fold(!stages.IsEmpty, (_, asked) => stages.ContainsKey(asked));

        internal void Draw(FrameMetrics frame, GraphicStage stage)
            => stages.Find(stage).Iter(paint => Try.lift(() => paint(frame)).Run().Match(Succ: static _ => Option<Error>.None, Fail: static error => Some(error))
                .Filter(error => !_told.Contains((stage, error))).Iter(error => {
                    _told = _told.Add((stage, error));
                    ignore(Session.Failed(error, nameof(Graphic.Drawn)));
                }));
    }

    private readonly EnvIO _resources = EnvIO.New(token: CancellationToken.None);
    private readonly OrderedDictionary<DisplayImage, (Owned<Func<FrameMetrics, Rectangle, Fin<Unit>>> Image, int Uses)> _images = [with(ReferenceEqualityComparer.Instance)];
    private readonly Ref<Option<Owned<Drawing>>> _drawing = Ref(Option<Owned<Drawing>>.None);

    internal static IO<GraphicScene> Open(Seq<Graphic> graphics)
        => from scene in Scopes.Acquired(IO.lift(static () => new GraphicScene()),
               static held => Scopes.Clear(held._drawing).Ensuring(IO.lift(held._resources.Dispose)).OnMainThread)
           from prepared in scene.Update(graphics)
           select scene;

    private Option<Drawing> Current => _drawing.Value.Map(static held => held.Value);
    internal BoundingBox Bounds => Current.Map(static drawing => drawing.Bounds).IfNone(BoundingBox.Empty);
    internal bool Draws(Option<GraphicStage> stage = default) => Current.Exists(drawing => drawing.Draws(stage));

    internal void Draw(FrameMetrics frame, params ReadOnlySpan<GraphicStage> stages) {
        Option<Drawing> active = Current;
        foreach (GraphicStage stage in stages)
            _ = active.Iter(drawing => drawing.Draw(frame, stage));
    }

    internal IO<Unit> Update(Seq<Graphic> graphics)
        => Scopes.Replace(_drawing,
            from stages in Graphic.Grouped(graphics, GraphicStage.AfterObjects)
                .MapM(stage => Compile(stage.Graphics).Map(paint => (stage.Stage, paint)))
            let parts = graphics.Partition(static graphic => graphic.ReadsBounds)
            select new Drawing(toHashMap(stages), Graphic.Joined(parts.Second, Transform.Identity), parts.First.Strict()))
            .Scoped(Some(_resources)).Map(unit).OnMainThread;

    private IO<Func<FrameMetrics, Rectangle, Fin<Unit>>> Loaded(DisplayImage source)
        => Scopes.Acquired(
            from held in IO.lift(() => _images.GetValueOrDefault(source))
            from image in held.Uses is 0 ? Scopes.Owned(source.Loaded).Scoped(Some(_resources)) : IO.pure(held.Image)
            from kept in IO.lift(() => { _images[source] = (image, held.Uses + 1); })
            select image.Value,
            _ => Released(source));

    private IO<Unit> Released(DisplayImage source) {
        (Owned<Func<FrameMetrics, Rectangle, Fin<Unit>>> image, int uses) = _images[source];
        return uses is 1
            ? IO.lift(() => ignore(_images.Remove(source))) >> image.Release
            : IO.lift(() => { _images[source] = (image, uses - 1); });
    }

    // --- [COMMANDS]

    private IO<Func<FrameMetrics, Fin<Unit>>> Compile(Seq<Graphic> graphics) => Batch(graphics, Compile);

    private static IO<Func<FrameMetrics, Fin<Unit>>> Batch<T>(Seq<T> items, Func<T, IO<Func<FrameMetrics, Fin<Unit>>>> compile)
        => items.MapM(compile).Map(static Func<FrameMetrics, Fin<Unit>> (draws) => draws.Count is 1 ? draws[0]
            : frame => Calls.Each(draws, (draw, _) => Try.lift(() => draw(frame)).Run()).Map(static _ => unit));

    private static IO<Func<FrameMetrics, Fin<Unit>>> Paint(Action<FrameMetrics> draw)
        => IO.pure<Func<FrameMetrics, Fin<Unit>>>(frame => {
            draw(frame);
            return unit;
        });

    private static IO<Func<FrameMetrics, Fin<Unit>>> Unsupported(object subject) => IO.fail<Func<FrameMetrics, Fin<Unit>>>(Fault.Of(RhinoReason.Unsupported, subject));

    private IO<Func<FrameMetrics, Fin<Unit>>> Compile(Graphic graphic)
        => graphic switch {
            Graphic.Geometry drawn => Geometry(drawn),
            Graphic.Points { At.IsEmpty: true } or Graphic.Arrows { Along.IsEmpty: true } or Graphic.Sprites { Places.IsEmpty: true } => IO.pure<Func<FrameMetrics, Fin<Unit>>>(static _ => unit),
            Graphic.Points points => Scopes.Acquired(Calls.Of(() => DisplayPointSet.Create(points.At.Map(static point => new DisplayPoint(point)))))
                .Bind(set => Paint(frame => frame.Pipeline.DrawPoints(set, Scaled(points.Mark, frame), Scaled(points.Overrides, frame)))),
            Graphic.Arrows arrows => Arrows(arrows),
            Graphic.Words words => Words(words),
            Graphic.Dot dot => Paint(frame => Dotted(frame, dot.Value, dot.Fill, dot.Text, dot.Border)),
            Graphic.Panel panel => Paint(frame => Panel(frame, panel)),
            Graphic.Picture image => Loaded(image.Image).Map<Func<FrameMetrics, Fin<Unit>>>(draw => frame => draw(frame, Rectangle.Round(frame.Placed(image.Area)))),
            Graphic.Sprites sprites => Sprites(sprites),
            Graphic.Object obj => Paint(frame => frame.Pipeline.DrawObject(obj.Value)),
            Graphic.Block block => block.Material.Match(
                Some: material => Paint(frame => frame.Pipeline.DrawInstanceDefinitionShaded(block.Value, material)),
                None: () => Paint(frame => frame.Pipeline.DrawInstanceDefinition(block.Value))),
            Graphic.Outlined { Width: var width, Pattern: var pattern } outlined => Traced(outlined.Subject, outlined.Color, rhino_preview_kind.silhouette,
                pixels => new() { silhouette = new() { thickness = width.Map(pixels).IfNone(ModeWidth), pattern = pattern } }),
            Graphic.TechnicalWires wires => Traced(wires.Subject, wires.Color, rhino_preview_kind.technical_wires,
                pixels => new() { technical_wires = new() { border = pixels(wires.Border), silhouette = pixels(wires.Contour), crease = pixels(wires.Crease) } }),
            Graphic.Held held => Compile(held.Graphics).Map(draw => held.State.Around(pipeline => draw(new FrameMetrics(pipeline))))
                .Map<Func<FrameMetrics, Fin<Unit>>>(draw => frame => draw(frame.Pipeline)),
            Graphic.Custom custom => IO.pure<Func<FrameMetrics, Fin<Unit>>>(frame => custom.Draw(frame.Pipeline)),
        };

    // --- [GEOMETRY]

    private static IO<Func<FrameMetrics, Fin<Unit>>> Geometry(Graphic.Geometry drawn) {
        IO<Func<FrameMetrics, Fin<Unit>>> Parts(Func<GeometryBase, IO<Func<FrameMetrics, Fin<Unit>>>> paint)
            => Batch(drawn.Shapes, piece => piece.DuplicateFaces(drawn.Faces).Bind(paint));

        return drawn.Finish switch {
            Color color => Parts(part => Wires(part, new DisplayPen { Color = color }, drawn)),
            DisplayPen pen => Parts(part => Wires(part, pen, drawn)),
            DisplayMaterial material => Batch(drawn.Shapes, piece => piece is Mesh mesh && !drawn.Faces.IsEmpty
                ? IO.lift(drawn.Faces.Traverse(face => Conversions.Within(face.Index, mesh.Faces.Count)).As()).Bind(_ => {
                    int[] faces = [.. drawn.Faces.Map(static face => face.Index)];
                    return Paint(frame => frame.Pipeline.DrawMeshShaded(mesh, material, faces));
                })
                : piece.DuplicateFaces(drawn.Faces).Bind(part => Material(part, material))),
            GrasshopperDisplayMaterial pattern => drawn.Shapes.MapM(piece => piece.DuplicateFaces(drawn.Faces).Bind(part => Meshes(part, drawn.Meshing)))
                .Bind(static parts => parts.Flatten().MapM(mesh => mesh.Vertices.UseDoublePrecisionVertices || mesh.Normals.Count != mesh.Vertices.Count
                    ? from copy in Scopes.Acquired(Calls.Copied(mesh, static owned => owned.Vertices.UseDoublePrecisionVertices = false))
                      from ready in Calls.Accepted(() => copy.Normals.Count == copy.Vertices.Count || copy.Normals.ComputeNormals())
                      select copy
                    : IO.pure(mesh)))
                .Map<Func<FrameMetrics, Fin<Unit>>>(meshes => frame => frame.Pipeline.DrawPattern(meshes, pattern)),
            Finish.Gradient fill when !fill.Value.Enabled => Parts(part => (part, fill.Boundary.ToSeq()) switch {
                (Hatch hatch, [var pen]) => Batch([true, false], outer => Framed(() => hatch.Get3dCurves(outer), pen, drawn.Width)),
                (LineCurve line, [var pen]) => Curves([line], pen, drawn.Width),
                (Hatch or LineCurve or Mesh, _) => IO.pure<Func<FrameMetrics, Fin<Unit>>>(static _ => unit),
                _ => Unsupported(part.GetType()),
            }),
            Finish.Gradient fill => Parts(part => Gradient(part, fill, drawn.Width)),
            Finish.VertexColors => Parts(static part => part is Mesh mesh ? Paint(frame => frame.Pipeline.DrawMeshFalseColors(mesh)) : Unsupported(part.GetType())),
            Finish.Analysis analysis => Parts(part => Analyze(part, analysis, drawn.Meshing)),
        };
    }

    private static IO<Seq<Mesh>> Meshes(GeometryBase piece, Option<MeshingParameters> meshing)
        => piece is Mesh mesh ? IO.pure(Seq(mesh))
            : MeshRequest.Tessellate(piece, MeshType.Analysis, meshing);

    private static IO<Func<FrameMetrics, Fin<Unit>>> Material(GeometryBase piece, DisplayMaterial material)
        => piece switch {
            Mesh mesh => Paint(frame => frame.Pipeline.DrawMeshShaded(mesh, material)),
            Brep brep => Paint(frame => frame.Pipeline.DrawBrepShaded(brep, material)),
            SubD subd => Paint(frame => frame.Pipeline.DrawSubDShaded(subd, material)),
            Surface surface => Solid(surface).Bind(brep => Paint(frame => frame.Pipeline.DrawBrepShaded(brep, material))),
            Hatch hatch => Paint(frame => frame.Pipeline.DrawHatch(hatch, material.Diffuse, material.Diffuse)),
            _ => Unsupported(piece.GetType()),
        };

    private static IO<Brep> Solid(Surface surface) => Scopes.Acquired(Calls.Of(() => Brep.TryConvertBrep(surface)));

    private static IO<Func<FrameMetrics, Fin<Unit>>> Gradient(GeometryBase piece, Finish.Gradient fill, Option<DrawnLength> width) {
        (ColorStop[] stops, Point3d start, Point3d end, float repeat) = (fill.Value.GetColorStops(), fill.Value.StartPoint, fill.Value.EndPoint, (float)fill.Value.Repeat);
        bool linear = fill.Value.GradientType is GradientType.Linear;
        return piece switch {
            Hatch hatch => fill.Boundary.Match(
                Some: pen => Paint(frame => frame.Pipeline.DrawGradientHatch(hatch, stops, start, end, linear, repeat, frame.PenOf(pen, width), fill.Background)),
                None: () => Paint(frame => frame.Pipeline.DrawGradientHatch(hatch, stops, start, end, linear, repeat, 0f, Color.Empty))),
            Mesh mesh => Paint(frame => frame.Pipeline.DrawGradientMesh(mesh, stops, start, end, linear, repeat)),
            LineCurve line => Paint(frame => frame.Pipeline.DrawGradientLines([line.Line],
                frame.PixelsOf(fill.Boundary.IfNone(static () => new DisplayPen()), width, start), stops, start, end, linear, repeat)),
            _ => Unsupported(piece.GetType()),
        };
    }

    // --- [STROKES]

    private static IO<Func<FrameMetrics, Fin<Unit>>> Wires(GeometryBase piece, DisplayPen pen, Graphic.Geometry drawn) {
        Color color = pen.Color;
        float Pixels(FrameMetrics frame) => frame.PixelsOf(pen, drawn.Width, piece.GetBoundingBox(accurate: false).Center);

        return piece switch {
            Curve curve => Curves([curve], pen, drawn.Width),
            Brep brep => Framed(() => brep.GetWireframe(drawn.WireDensity), pen, drawn.Width),
            Extrusion extrusion => Framed(extrusion.GetWireframe, pen, drawn.Width),
            ClippingPlaneSurface clipping => Paint(frame => frame.Pipeline.DrawClippingPlaneWires(clipping, color)),
            Surface surface => Solid(surface).Bind(brep => Framed(() => brep.GetWireframe(drawn.WireDensity), pen, drawn.Width)),
            Mesh mesh => Paint(frame => frame.Pipeline.DrawMeshWires(mesh, color, int.Max(1, (int)float.Round(Pixels(frame), MidpointRounding.ToEven)))),
            SubD subd => Paint(frame => {
                DisplayPen boundary = frame.PenOf(pen, drawn.Width);
                (DisplayPen smooth, DisplayPen crease, DisplayPen nonmanifold) = drawn.Interior.Match(
                    Some: pens => (frame.PenOf(pens.Smooth), frame.PenOf(pens.Crease), frame.PenOf(pens.Nonmanifold)),
                    None: () => (boundary, boundary, boundary));
                frame.Pipeline.DrawSubDWires(subd, boundary, smooth, crease, nonmanifold);
            }),
            PointCloud cloud => Paint(frame => frame.Pipeline.DrawPointCloud(cloud, Pixels(frame), color)),
            Hatch hatch => Paint(frame => frame.Pipeline.DrawHatch(hatch, color, frame.PenOf(pen, drawn.Width), Color.Empty)),
            Light light => Paint(frame => frame.Pipeline.DrawLight(light, color)),
            Rhino.Geometry.Point point => Paint(frame => frame.Pipeline.DrawPoint(point.Location, color)),
            AnnotationBase annotation when Native.Available => Preview(Some<GeometryBase>(annotation), None, drawn.Parent.Map(Addressed).IfNone(default(rhino_object)), color, frame => (rhino_preview_kind.annotation, new() {
                annotation = new() {
                    height = drawn.TextHeight.Bind(height => frame.UnitsOf(height, annotation.Plane.Origin)).IfNone(0d),
                    thickness = Pixels(frame) is > 0f and var width ? width : (float)frame.Pixel,
                },
            })),
            AnnotationBase annotation => drawn.Parent.Match(
                Some: owner => Paint(frame => frame.Pipeline.DrawAnnotation(annotation, owner, color)),
                None: () => Paint(frame => frame.Pipeline.DrawAnnotation(annotation, color))),
            TextDot dot => Paint(frame => Dotted(frame, dot, color, Legible(color), Legible(color))),
            _ => Unsupported(piece.GetType()),
        };
    }

    private static Color Legible(Color fill) => fill.GetBrightness() > 0.5f ? Color.Black : Color.White;

    private static IO<Func<FrameMetrics, Fin<Unit>>> Framed(Func<Curve[]?> read, DisplayPen pen, Option<DrawnLength> width)
        => Scopes.Acquired(Calls.Many(read, minimum: 0)).Bind(curves => Curves(curves, pen, width));

    private static IO<Func<FrameMetrics, Fin<Unit>>> Curves(Seq<Curve> curves, DisplayPen stated, Option<DrawnLength> width)
        => Paint(frame => {
            DisplayPen pen = frame.PenOf(stated, width);
            foreach (Curve curve in curves.AsSpan())
                frame.Pipeline.DrawCurve(curve, pen);
        });

    private static IO<Func<FrameMetrics, Fin<Unit>>> Arrows(Graphic.Arrows arrows) {
        Line[] lines = [.. arrows.Along];
        return Paint(frame => {
            frame.Pipeline.DrawLines(lines, frame.PenOf(arrows.Pen, arrows.Width));
            foreach (Line line in lines) {
                DrawnLength head = arrows.Head(line);
                (double pixels, double units) = head is DrawnLength.Model { Units: var size } ? (0d, size) : (frame.DotsOf(head, line.To).IfNone(0d), 0d);
                frame.Pipeline.DrawArrowHead(line.To, line.Direction, arrows.Pen.Color, pixels, units);
            }
        });
    }

    // --- [MARKS]

    private static DisplayPointAttributes Scaled(DisplayPointAttributes mark, FrameMetrics frame) {
        float scale = (float)frame.Pixel;
        return scale is 1f ? mark : new DisplayPointAttributes(mark) {
            Diameter = mark.Diameter * scale, StrokeWidth = mark.StrokeWidth * scale, SecondarySize = mark.SecondarySize * scale,
        };
    }

    private static void Dotted(FrameMetrics frame, TextDot dot, Color fill, Color text, Color border) {
        double scale = frame.Pixel;
        using TextDot? sized = scale is 1d ? null : (TextDot)dot.Duplicate();
        _ = Optional(sized).Iter(copy => { copy.FontHeight = (int)double.Round(dot.FontHeight * scale, MidpointRounding.ToEven); });
        frame.Pipeline.DrawDot(sized ?? dot, fill, text, border);
    }

    private static IO<Func<FrameMetrics, Fin<Unit>>> Words(Graphic.Words words) {
        ((TextHorizontalAlignment across, TextVerticalAlignment down), (bool bold, bool italic, bool underlined)) = (words.Align, words.Style);
        return words.At switch {
            Point2d at => Paint(frame => frame.DotsOf(words.Height, Point3d.Origin).Iter(height => {
                RectangleF place = frame.Placed(_ => new RectangleF((float)at.X, (float)at.Y, 0f, 0f));
                frame.Pipeline.Draw2dText(words.Text, words.Color, new Point2d(place.X, place.Y), across, down, (float)height, words.Face, bold, italic, underlined, words.Strikethrough, words.Kerning);
            })),
            Point3d at => Paint(frame => frame.DotsOf(words.Height, at).Iter(height =>
                frame.Pipeline.Draw2dText(words.Text, words.Color, at, across, down, (float)height, words.Face, bold, italic, underlined, words.Strikethrough, words.Kerning))),
            Plane plane when underlined || words.Strikethrough || !words.Kerning => Unsupported(plane),
            Plane plane => Paint(frame => frame.UnitsOf(words.Height, plane.Origin).Iter(height =>
                frame.Pipeline.Draw3dText(words.Text, words.Color, plane, height, words.Face, bold, italic, across, down))),
        };
    }

    private static void Panel(FrameMetrics frame, Graphic.Panel panel) {
        RectangleF area = frame.Placed(panel.Area);
        float scale = (float)frame.DotsPerPixel;
        frame.Pipeline.DrawRoundedRectangle(new PointF(area.X + area.Width / 2f, area.Y + area.Height / 2f), area.Width, area.Height,
            panel.Radius.TopLeft * scale, panel.Radius.TopRight * scale, panel.Radius.BottomRight * scale, panel.Radius.BottomLeft * scale,
            panel.Edge, (float)frame.DotsOf(panel.Border, Point3d.Origin).IfNone(0d), panel.Fill);
    }

    private static IO<Func<FrameMetrics, Fin<Unit>>> Sprites(Graphic.Sprites sprites) {
        DisplayBitmapDrawList list = new();
        list.SetPoints(sprites.Places.Map(static place => place.At), sprites.Places.Map(static place => place.Tint));
        Point3d middle = sprites.Extent.Center;
        return sprites.Size is DrawnLength.Model { Units: var units }
            ? Paint(frame => frame.Pipeline.DrawSprites(sprites.Image, list, (float)units, sprites.Translation, sizeInWorldSpace: true))
            : Paint(frame => frame.DotsOf(sprites.Size, middle).Iter(pixels =>
                frame.Pipeline.DrawSprites(sprites.Image, list, (float)pixels, sprites.Translation, sizeInWorldSpace: false)));
    }

    // --- [PREVIEWS]

    private static IO<Func<FrameMetrics, Fin<Unit>>> Analyze(GeometryBase piece, Finish.Analysis analysis, Option<MeshingParameters> meshing) {
        IO<Func<FrameMetrics, Fin<Unit>>> PaintMeshes(Action<FrameMetrics, Mesh> draw)
            => Meshes(piece, meshing).Bind(meshes => Paint(frame => {
                foreach (Mesh part in meshes.AsSpan())
                    draw(frame, part);
            }));

        IO<Func<FrameMetrics, Fin<Unit>>> PaintHost(rhino_preview_kind kind, rhino_preview_data data) => Preview(Some(piece), meshing, default, analysis.Color, _ => (kind, data));

        rhino_mode_iso iso = default;
        return analysis.Value switch {
            EmapAnalysisSettingsState settings => piece is Brep brep && meshing.IsNone
                ? Paint(frame => frame.Pipeline.DrawEmapPreview(brep, analysis.Color, settings))
                : PaintMeshes((frame, mesh) => frame.Pipeline.DrawEmapPreview(mesh, analysis.Color, settings)),
            IsoDrawEffect { UsedBandColorCount: var count } effect => IO.lift((
                    Conversions.Known(effect.DrawMode),
                    Fault.Unless(count >= 0 && count <= iso.bands[..].Length, RhinoReason.OutOfRange, count),
                    Fault.Unless(effect.DrawMode is IsoDrawMode.None || effect.Frequency > 0, RhinoReason.OutOfRange, effect.Frequency))
                .Apply(static (_, _, _) => unit).As()).Bind(_ => PaintMeshes((frame, mesh) => frame.Pipeline.DrawMeshShaded(mesh, analysis.Color, effect))),
            ZebraAnalysisSettingsState settings => PaintHost(rhino_preview_kind.zebra, new() {
                zebra = new() {
                    thickness = settings.StripeThickness, stripe = Native.Argb(settings.StripeColor), vertical = settings.VerticalStripes, isocurves = settings.ShowIsoCurves,
                },
            }),
            CurvatureAnalysisSettingsState settings => IO.lift(Conversions.Known(settings.Style)).Bind(style => PaintHost(rhino_preview_kind.curvature, new() {
                curvature = new() {
                    style = (int)style, gaussian = settings.GaussRange, mean = settings.MeanRange,
                    minimum_radius = settings.MinRadiusRange, maximum_radius = settings.MaxRadiusRange, isocurves = settings.ShowIsoCurves,
                },
            })),
            DraftAngleAnalysisSettingsState settings => IO.lift(Fault.Unless(settings.UpDirection.IsValid && !settings.UpDirection.IsZero, RhinoReason.Invalid, settings.UpDirection))
                .Bind(_ => PaintHost(rhino_preview_kind.draft_angle, new() {
                    draft_angle = new() { degrees = settings.AngleRange, up = settings.UpDirection, isocurves = settings.ShowIsoCurves },
                })),
        };
    }

    private static IO<Func<FrameMetrics, Fin<Unit>>> Traced(RhinoObject subject, Color color, rhino_preview_kind kind, Func<Func<DrawnLength, float>, rhino_preview_data> data)
        => Preview(None, None, Addressed(subject), color, frame => {
            Point3d at = subject.Geometry.GetBoundingBox(accurate: false).Center;
            return (kind, data(length => (float)frame.PixelsOf(length, at).IfNone(ModeWidth)));
        });

    private static rhino_object Addressed(RhinoObject subject) => new() { document = Conversions.Unset(Conversions.Serial(subject.Document)), id = subject.Id };

    private static unsafe IO<Func<FrameMetrics, Fin<Unit>>> Preview(Option<GeometryBase> geometry, Option<MeshingParameters> meshing,
        rhino_object owner, Color color, Func<FrameMetrics, (rhino_preview_kind Kind, rhino_preview_data Data)> read)
        => IO.pure<Func<FrameMetrics, Fin<Unit>>>(frame => {
            (rhino_preview_kind kind, rhino_preview_data data) = read(frame);
            return Native.Value<Unit>(kind, _ => {
                rhino_preview preview = new() {
                    geometry = (ON_Geometry*)geometry.Map(Interop.NativeGeometryConstPointer).IfNone(nint.Zero),
                    mesh_parameters = (ON_MeshParameters*)meshing.Map(Native.ConstPointer).IfNone(nint.Zero),
                    @object = owner,
                    color = Native.Argb(color),
                    kind = kind,
                    data = data,
                };
                return NativeMethods.rhino_preview_draw((CRhinoDisplayPipeline*)Interop.NativeNonConstPointer(frame.Pipeline), &preview);
            }, [frame, .. geometry.ToSeq(), .. meshing.ToSeq()]);
        });
}
