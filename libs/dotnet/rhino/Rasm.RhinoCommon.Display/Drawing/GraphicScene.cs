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

internal sealed class GraphicScene : IDisposable {
    private sealed class Painting(Func<DisplayPipeline, Fin<Unit>> paint) {
        private HashSet<Error> _told = HashSet<Error>();

        internal void Draw(DisplayPipeline pipeline)
            => Try.lift(() => paint(pipeline)).Run().Match(Succ: static _ => Option<Error>.None, Fail: static error => Some(error))
                .Filter(error => !_told.Contains(error)).Iter(error => {
                    _told = _told.Add(error);
                    ignore(Session.Failed(error, nameof(Graphic.Drawn)));
                });
    }

    private sealed record Image(DisplayImage Source, Owned<Func<DisplayPipeline, Rectangle, Fin<Unit>>> Loaded);

    private readonly EnvIO _resources = EnvIO.New(token: CancellationToken.None);
    private Seq<Image> _images = [];
    private Option<Owned<HashMap<GraphicStage, Painting>>> _stages;
    private (BoundingBox Still, Seq<Graphic> Moving) _bounds = (BoundingBox.Empty, []);

    internal static IO<GraphicScene> Open(Seq<Graphic> graphics)
        => from scene in Scopes.Acquired(IO.lift(static () => new GraphicScene()), static held => IO.lift(held.Dispose).OnMainThread)
           from prepared in scene.Update(graphics)
           select scene;

    // --- [DRAWING]

    internal BoundingBox Bounds => BoundingBox.Union(_bounds.Still, Graphic.Joined(_bounds.Moving, Transform.Identity));

    internal bool Draws => _stages.Exists(static held => !held.Value.IsEmpty);

    internal void Draw(DisplayPipeline pipeline, params ReadOnlySpan<GraphicStage> stages) {
        foreach (GraphicStage stage in stages)
            _ = _stages.Bind(held => held.Value.Find(stage)).Iter(painting => painting.Draw(pipeline));
    }

    // --- [CHANGES]

    internal IO<Unit> Update(Seq<Graphic> graphics)
        => (from stages in Scopes.Owned(toSeq(graphics.Bind(static graphic => graphic.Staged(GraphicStage.AfterObjects)).GroupBy(static row => row.Stage))
                .MapM(stage => new GraphicDrawing(Loaded).Compile(toSeq(stage).Map(static row => row.Graphic).Strict()).Map(paint => (stage.Key, new Painting(paint))))
                .Map(static rows => toHashMap(rows)))
            from retired in IO.lift(() => Shown(graphics, stages))
            from released in retired.RunEvery()
            select released).Scoped(Some(_resources)).Uninterrupted.OnMainThread;

    private Seq<IO<Unit>> Shown(Seq<Graphic> graphics, Owned<HashMap<GraphicStage, Painting>> stages) {
        Seq<DisplayImage> pictures = Pictures(graphics).Strict();
        (Seq<Image> kept, Seq<Image> left) = _images.Partition(row => pictures.Exists(source => ReferenceEquals(source, row.Source)));
        Seq<IO<Unit>> retired = (_stages.ToSeq().Map(static held => held.Release) + left.Map(static row => row.Loaded.Release)).Strict();
        (_images, _stages) = (kept.Strict(), Some(stages));
        _bounds = (Graphic.Joined(graphics.Filter(static graphic => !graphic.ReadsBounds), Transform.Identity), graphics.Filter(static graphic => graphic.ReadsBounds).Strict());
        return retired;
    }

    private static Seq<DisplayImage> Pictures(Seq<Graphic> graphics)
        => graphics.Bind(static graphic => graphic switch {
            Graphic.Picture picture => Seq(picture.Image),
            Graphic.Held held => Pictures(held.Graphics),
            Graphic.Geometry or Graphic.Points or Graphic.Arrows or Graphic.Words or Graphic.Dot or Graphic.Panel or Graphic.Sprites or Graphic.Object
                or Graphic.Block or Graphic.Outlined or Graphic.TechnicalWires or Graphic.Custom => [],
        });

    private IO<Func<DisplayPipeline, Rectangle, Fin<Unit>>> Loaded(DisplayImage source)
        => IO.lift(() => _images.Find(row => ReferenceEquals(row.Source, source)).Map(static row => row.Loaded)).Bind(held => held.Match(
            Some: IO.pure,
            None: () => from loaded in Scopes.Owned(source.Loaded)
                        from kept in IO.lift(() => { _images = _images.Add(new Image(source, loaded)); })
                        select loaded)).Scoped(Some(_resources)).Map(static loaded => loaded.Value);

    public void Dispose() {
        (_images, _stages, _bounds) = ([], None, (BoundingBox.Empty, []));
        _resources.Dispose();
    }
}

file sealed class GraphicDrawing(Func<DisplayImage, IO<Func<DisplayPipeline, Rectangle, Fin<Unit>>>> picture) {
    private const float ModeWidth = -1f;

    // --- [COMMANDS]

    internal IO<Func<DisplayPipeline, Fin<Unit>>> Compile(Seq<Graphic> graphics) => Batch(graphics, Compile);

    private static IO<Func<DisplayPipeline, Fin<Unit>>> Batch<T>(Seq<T> items, Func<T, IO<Func<DisplayPipeline, Fin<Unit>>>> compile)
        => items.MapM(compile).Map(static Func<DisplayPipeline, Fin<Unit>> (draws) => {
            ImmutableArray<Func<DisplayPipeline, Fin<Unit>>> commands = [.. draws];
            return commands.Length is 1 ? commands[0] : pipeline => {
                Seq<Error> failures = [];
                foreach (Func<DisplayPipeline, Fin<Unit>> draw in commands) {
                    Fin<Unit> outcome = Try.lift(() => draw(pipeline)).Run();
                    if (outcome.IsFail)
                        failures = failures.Add((Error)outcome);
                }

                return failures.IsEmpty ? unit : Error.Many(failures);
            };
        });

    private static IO<Func<DisplayPipeline, Fin<Unit>>> Paint(Action<DisplayPipeline> draw)
        => IO.pure<Func<DisplayPipeline, Fin<Unit>>>(pipeline => {
            draw(pipeline);
            return unit;
        });

    private static IO<Func<DisplayPipeline, Fin<Unit>>> Unsupported(object subject) => IO.fail<Func<DisplayPipeline, Fin<Unit>>>(Fault.Of(RhinoReason.Unsupported, subject));

    private IO<Func<DisplayPipeline, Fin<Unit>>> Compile(Graphic graphic)
        => graphic switch {
            Graphic.Geometry drawn => Geometry(drawn),
            Graphic.Points { At.IsEmpty: true } or Graphic.Arrows { Along.IsEmpty: true } or Graphic.Sprites { Places.IsEmpty: true } => IO.pure<Func<DisplayPipeline, Fin<Unit>>>(static _ => unit),
            Graphic.Points points => Scopes.Acquired(Calls.Of(() => DisplayPointSet.Create(points.At.Map(static point => new DisplayPoint(point)))))
                .Bind(set => Paint(pipeline => pipeline.DrawPoints(set, Scaled(points.Mark, pipeline), Scaled(points.Overrides, pipeline)))),
            Graphic.Arrows arrows => Arrows(arrows),
            Graphic.Words words => Words(words),
            Graphic.Dot dot => Paint(pipeline => Dotted(pipeline, dot.Value, dot.Fill, dot.Text, dot.Border)),
            Graphic.Panel panel => Paint(pipeline => Panel(pipeline, panel)),
            Graphic.Picture image => picture(image.Image).Map<Func<DisplayPipeline, Fin<Unit>>>(draw => pipeline => draw(pipeline, Rectangle.Round(pipeline.Placed(image.Area)))),
            Graphic.Sprites sprites => Sprites(sprites),
            Graphic.Object obj => Paint(pipeline => pipeline.DrawObject(obj.Value)),
            Graphic.Block block => block.Material.Match(
                Some: material => Paint(pipeline => pipeline.DrawInstanceDefinitionShaded(block.Value, material)),
                None: () => Paint(pipeline => pipeline.DrawInstanceDefinition(block.Value))),
            Graphic.Outlined { Width: var width, Pattern: var pattern } outlined => Traced(outlined.Subject, outlined.Color, rhino_preview_kind.silhouette,
                pixels => new() { silhouette = new() { thickness = width.Map(pixels).IfNone(ModeWidth), pattern = pattern } }),
            Graphic.TechnicalWires wires => Traced(wires.Subject, wires.Color, rhino_preview_kind.technical_wires,
                pixels => new() { technical_wires = new() { border = pixels(wires.Border), silhouette = pixels(wires.Contour), crease = pixels(wires.Crease) } }),
            Graphic.Held held => Compile(held.Graphics).Map(held.State.Around),
            Graphic.Custom custom => IO.pure(custom.Draw),
        };

    // --- [GEOMETRY]

    private static IO<Func<DisplayPipeline, Fin<Unit>>> Geometry(Graphic.Geometry drawn)
        => drawn.Finish switch {
            Color color => Wireframe(drawn, new DisplayPen { Color = color }),
            DisplayPen pen => Wireframe(drawn, pen),
            DisplayMaterial material => Batch(drawn.Shapes, piece => piece is Mesh mesh && !drawn.Faces.IsEmpty
                ? IO.lift(drawn.Faces.Traverse(face => Conversions.Within(face.Index, mesh.Faces.Count)).As()).Bind(_ => {
                    int[] faces = [.. drawn.Faces.Map(static face => face.Index)];
                    return Paint(pipeline => pipeline.DrawMeshShaded(mesh, material, faces));
                })
                : piece.DuplicateFaces(drawn.Faces).Bind(part => Material(part, material))),
            GrasshopperDisplayMaterial pattern => drawn.Shapes.MapM(piece => piece.DuplicateFaces(drawn.Faces).Bind(part => Meshes(part, drawn.Meshing)))
                .Map(static parts => parts.Flatten().Strict())
                .Map<Func<DisplayPipeline, Fin<Unit>>>(meshes => pipeline => pipeline.DrawPattern(meshes, pattern)),
            Finish.Gradient fill when !fill.Value.Enabled => Batch(drawn.Shapes, piece => piece.DuplicateFaces(drawn.Faces).Bind(part => (part, fill.Boundary.ToSeq()) switch {
                (Hatch hatch, [var pen]) => Batch<bool>([true, false], outer => Framed(() => hatch.Get3dCurves(outer), pen, drawn.Width)),
                (LineCurve line, [var pen]) => Curves([line], pen, drawn.Width),
                (Hatch or LineCurve or Mesh, _) => IO.pure<Func<DisplayPipeline, Fin<Unit>>>(static _ => unit),
                _ => Unsupported(part.GetType()),
            })),
            Finish.Gradient fill => Batch(drawn.Shapes, piece => piece.DuplicateFaces(drawn.Faces).Bind(part => Gradient(part, fill, drawn.Width))),
            Finish.VertexColors => Batch(drawn.Shapes, piece => piece.DuplicateFaces(drawn.Faces).Bind(static part => part is Mesh mesh
                ? Paint(pipeline => pipeline.DrawMeshFalseColors(mesh)) : Unsupported(part.GetType()))),
            Finish.Analysis analysis => Batch(drawn.Shapes, piece => piece.DuplicateFaces(drawn.Faces).Bind(part => Analyze(part, analysis, drawn.Meshing))),
        };

    private static IO<Seq<Mesh>> Meshes(GeometryBase piece, Option<MeshingParameters> meshing)
        => piece is Mesh mesh ? IO.pure(Seq(mesh))
            : MeshRequest.Tessellate(piece, MeshType.Analysis, meshing);

    private static IO<Func<DisplayPipeline, Fin<Unit>>> Material(GeometryBase piece, DisplayMaterial material)
        => piece switch {
            Mesh mesh => Paint(pipeline => pipeline.DrawMeshShaded(mesh, material)),
            Brep brep => Paint(pipeline => pipeline.DrawBrepShaded(brep, material)),
            SubD subd => Paint(pipeline => pipeline.DrawSubDShaded(subd, material)),
            Surface surface => Solid(surface).Bind(brep => Paint(pipeline => pipeline.DrawBrepShaded(brep, material))),
            Hatch hatch => Paint(pipeline => pipeline.DrawHatch(hatch, material.Diffuse, material.Diffuse)),
            _ => Unsupported(piece.GetType()),
        };

    private static IO<Brep> Solid(Surface surface) => Scopes.Acquired(Calls.Of(() => Brep.TryConvertBrep(surface)));

    private static IO<Func<DisplayPipeline, Fin<Unit>>> Gradient(GeometryBase piece, Finish.Gradient fill, Option<DrawnLength> width) {
        (ColorStop[] stops, Point3d start, Point3d end, float repeat) = (fill.Value.GetColorStops(), fill.Value.StartPoint, fill.Value.EndPoint, (float)fill.Value.Repeat);
        bool linear = fill.Value.GradientType is GradientType.Linear;
        return piece switch {
            Hatch hatch => fill.Boundary.Match(
                Some: pen => Paint(pipeline => pipeline.DrawGradientHatch(hatch, stops, start, end, linear, repeat, pipeline.PenOf(pen, width), fill.Background)),
                None: () => Paint(pipeline => pipeline.DrawGradientHatch(hatch, stops, start, end, linear, repeat, 0f, Color.Empty))),
            Mesh mesh => Paint(pipeline => pipeline.DrawGradientMesh(mesh, stops, start, end, linear, repeat)),
            LineCurve line => Paint(pipeline => pipeline.DrawGradientLines([line.Line],
                pipeline.PixelsOf(fill.Boundary.IfNone(static () => new DisplayPen()), width, start), stops, start, end, linear, repeat)),
            _ => Unsupported(piece.GetType()),
        };
    }

    // --- [STROKES]

    private static IO<Func<DisplayPipeline, Fin<Unit>>> Wireframe(Graphic.Geometry drawn, DisplayPen pen)
        => Batch(drawn.Shapes, piece => piece.DuplicateFaces(drawn.Faces).Bind(part => Wires(part, pen, drawn)));

    private static IO<Func<DisplayPipeline, Fin<Unit>>> Wires(GeometryBase piece, DisplayPen pen, Graphic.Geometry drawn) {
        Color color = pen.Color;
        float Pixels(DisplayPipeline pipeline) => pipeline.PixelsOf(pen, drawn.Width, piece.GetBoundingBox(accurate: false).Center);

        return piece switch {
            Curve curve => Curves([curve], pen, drawn.Width),
            Brep brep => Framed(() => brep.GetWireframe(drawn.WireDensity), pen, drawn.Width),
            Extrusion extrusion => Framed(extrusion.GetWireframe, pen, drawn.Width),
            ClippingPlaneSurface clipping => Paint(pipeline => pipeline.DrawClippingPlaneWires(clipping, color)),
            Surface surface => Solid(surface).Bind(brep => Framed(() => brep.GetWireframe(drawn.WireDensity), pen, drawn.Width)),
            Mesh mesh => Paint(pipeline => pipeline.DrawMeshWires(mesh, color, int.Max(1, (int)float.Round(Pixels(pipeline), MidpointRounding.ToEven)))),
            SubD subd => Paint(pipeline => {
                DisplayPen boundary = pipeline.PenOf(pen, drawn.Width);
                (DisplayPen smooth, DisplayPen crease, DisplayPen nonmanifold) = drawn.Interior.Match(
                    Some: pens => (pipeline.PenOf(pens.Smooth), pipeline.PenOf(pens.Crease), pipeline.PenOf(pens.Nonmanifold)),
                    None: () => (boundary, boundary, boundary));
                pipeline.DrawSubDWires(subd, boundary, smooth, crease, nonmanifold);
            }),
            PointCloud cloud => Paint(pipeline => pipeline.DrawPointCloud(cloud, Pixels(pipeline), color)),
            Hatch hatch => Paint(pipeline => pipeline.DrawHatch(hatch, color, pipeline.PenOf(pen, drawn.Width), Color.Empty)),
            Light light => Paint(pipeline => pipeline.DrawLight(light, color)),
            Rhino.Geometry.Point point => Paint(pipeline => pipeline.DrawPoint(point.Location, color)),
            AnnotationBase annotation when Native.Available => Preview(Some<GeometryBase>(annotation), None, drawn.Parent.Map(Addressed).IfNone(default(rhino_object)), color, pipeline => (rhino_preview_kind.annotation, new() {
                annotation = new() {
                    height = drawn.TextHeight.Bind(height => pipeline.UnitsOf(height, annotation.Plane.Origin)).IfNone(0d),
                    thickness = Pixels(pipeline) is > 0f and var width ? width : (float)pipeline.Scale.Pixel,
                },
            })),
            AnnotationBase annotation => drawn.Parent.Match(
                Some: owner => Paint(pipeline => pipeline.DrawAnnotation(annotation, owner, color)),
                None: () => Paint(pipeline => pipeline.DrawAnnotation(annotation, color))),
            TextDot dot => Paint(pipeline => Dotted(pipeline, dot, color, Legible(color), Legible(color))),
            _ => Unsupported(piece.GetType()),
        };
    }

    private static Color Legible(Color fill) => fill.GetBrightness() > 0.5f ? Color.Black : Color.White;

    private static IO<Func<DisplayPipeline, Fin<Unit>>> Framed(Func<Curve[]?> read, DisplayPen pen, Option<DrawnLength> width)
        => Scopes.Acquired(Calls.Many(read, minimum: 0)).Bind(curves => Curves(curves, pen, width));

    private static IO<Func<DisplayPipeline, Fin<Unit>>> Curves(Seq<Curve> curves, DisplayPen stated, Option<DrawnLength> width)
        => Paint(pipeline => {
            DisplayPen pen = pipeline.PenOf(stated, width);
            foreach (Curve curve in curves.AsSpan())
                pipeline.DrawCurve(curve, pen);
        });

    private static IO<Func<DisplayPipeline, Fin<Unit>>> Arrows(Graphic.Arrows arrows) {
        Line[] lines = [.. arrows.Along];
        return Paint(pipeline => {
            pipeline.DrawLines(lines, pipeline.PenOf(arrows.Pen, arrows.Width));
            foreach (Line line in lines) {
                DrawnLength head = arrows.Head(line);
                (double pixels, double units) = head is DrawnLength.Model { Units: var size } ? (0d, size) : (pipeline.DotsOf(head, line.To).IfNone(0d), 0d);
                pipeline.DrawArrowHead(line.To, line.Direction, arrows.Pen.Color, pixels, units);
            }
        });
    }

    // --- [MARKS]

    private static DisplayPointAttributes Scaled(DisplayPointAttributes mark, DisplayPipeline pipeline) {
        float scale = (float)pipeline.Scale.Pixel;
        return scale is 1f ? mark : new DisplayPointAttributes(mark) {
            Diameter = mark.Diameter * scale, StrokeWidth = mark.StrokeWidth * scale, SecondarySize = mark.SecondarySize * scale,
        };
    }

    private static void Dotted(DisplayPipeline pipeline, TextDot dot, Color fill, Color text, Color border) {
        double scale = pipeline.Scale.Pixel;
        using TextDot? sized = scale is 1d ? null : (TextDot)dot.Duplicate();
        _ = Optional(sized).Iter(copy => { copy.FontHeight = (int)double.Round(dot.FontHeight * scale, MidpointRounding.ToEven); });
        pipeline.DrawDot(sized ?? dot, fill, text, border);
    }

    private static IO<Func<DisplayPipeline, Fin<Unit>>> Words(Graphic.Words words) {
        ((TextHorizontalAlignment across, TextVerticalAlignment down), (bool bold, bool italic, bool underlined)) = (words.Align, words.Style);
        return words.At switch {
            Point2d at => Paint(pipeline => pipeline.DotsOf(words.Height, Point3d.Origin).Iter(height => {
                RectangleF place = pipeline.Placed(_ => new RectangleF((float)at.X, (float)at.Y, 0f, 0f));
                pipeline.Draw2dText(words.Text, words.Color, new Point2d(place.X, place.Y), across, down, (float)height, words.Face, bold, italic, underlined, words.Strikethrough, words.Kerning);
            })),
            Point3d at => Paint(pipeline => pipeline.DotsOf(words.Height, at).Iter(height =>
                pipeline.Draw2dText(words.Text, words.Color, at, across, down, (float)height, words.Face, bold, italic, underlined, words.Strikethrough, words.Kerning))),
            Plane plane when underlined || words.Strikethrough || !words.Kerning => Unsupported(plane),
            Plane plane => Paint(pipeline => pipeline.UnitsOf(words.Height, plane.Origin).Iter(height =>
                pipeline.Draw3dText(words.Text, words.Color, plane, height, words.Face, bold, italic, across, down))),
        };
    }

    private static void Panel(DisplayPipeline pipeline, Graphic.Panel panel) {
        RectangleF area = pipeline.Placed(panel.Area);
        float scale = (float)pipeline.DotsPerPixel;
        pipeline.DrawRoundedRectangle(new PointF(area.X + area.Width / 2f, area.Y + area.Height / 2f), area.Width, area.Height,
            panel.Radius.TopLeft * scale, panel.Radius.TopRight * scale, panel.Radius.BottomRight * scale, panel.Radius.BottomLeft * scale,
            panel.Edge, (float)pipeline.DotsOf(panel.Border, Point3d.Origin).IfNone(0d), panel.Fill);
    }

    private static IO<Func<DisplayPipeline, Fin<Unit>>> Sprites(Graphic.Sprites sprites) {
        DisplayBitmapDrawList list = new();
        list.SetPoints(sprites.Places.Map(static place => place.At), sprites.Places.Map(static place => place.Tint));
        Point3d middle = sprites.Extent.Center;
        return sprites.Size is DrawnLength.Model { Units: var units }
            ? Paint(pipeline => pipeline.DrawSprites(sprites.Image, list, (float)units, sprites.Translation, sizeInWorldSpace: true))
            : Paint(pipeline => pipeline.DotsOf(sprites.Size, middle).Iter(pixels =>
                pipeline.DrawSprites(sprites.Image, list, (float)pixels, sprites.Translation, sizeInWorldSpace: false)));
    }

    // --- [PREVIEWS]

    private static IO<Func<DisplayPipeline, Fin<Unit>>> Analyze(GeometryBase piece, Finish.Analysis analysis, Option<MeshingParameters> meshing) {
        IO<Func<DisplayPipeline, Fin<Unit>>> PaintMeshes(Action<DisplayPipeline, Mesh> draw)
            => Meshes(piece, meshing).Bind(meshes => Paint(pipeline => {
                foreach (Mesh part in meshes.AsSpan())
                    draw(pipeline, part);
            }));

        IO<Func<DisplayPipeline, Fin<Unit>>> PaintHost(rhino_preview_kind kind, rhino_preview_data data) => Preview(Some(piece), meshing, default, analysis.Color, _ => (kind, data));

        return analysis.Value switch {
            EmapAnalysisSettingsState settings => piece is Brep brep && meshing.IsNone
                ? Paint(pipeline => pipeline.DrawEmapPreview(brep, analysis.Color, settings))
                : PaintMeshes((pipeline, mesh) => pipeline.DrawEmapPreview(mesh, analysis.Color, settings)),
            IsoDrawEffect effect => IO.lift((
                    Conversions.Known(effect.DrawMode),
                    Fault.Unless(effect.UsedBandColorCount is >= 0 and <= 10, RhinoReason.OutOfRange, effect.UsedBandColorCount),
                    Fault.Unless(effect.DrawMode is IsoDrawMode.None || effect.Frequency > 0, RhinoReason.OutOfRange, effect.Frequency))
                .Apply(static (_, _, _) => unit).As()).Bind(_ => PaintMeshes((pipeline, mesh) => pipeline.DrawMeshShaded(mesh, analysis.Color, effect))),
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

    private static IO<Func<DisplayPipeline, Fin<Unit>>> Traced(RhinoObject subject, Color color, rhino_preview_kind kind, Func<Func<DrawnLength, float>, rhino_preview_data> data)
        => Preview(None, None, Addressed(subject), color, pipeline => {
            Point3d at = subject.Geometry.GetBoundingBox(accurate: false).Center;
            return (kind, data(length => (float)pipeline.PixelsOf(length, at).IfNone(ModeWidth)));
        });

    private static rhino_object Addressed(RhinoObject subject) => new() { document = Conversions.Unset(Conversions.Serial(subject.Document)), id = subject.Id };

    private static unsafe IO<Func<DisplayPipeline, Fin<Unit>>> Preview(Option<GeometryBase> geometry, Option<MeshingParameters> meshing,
        rhino_object owner, Color color, Func<DisplayPipeline, (rhino_preview_kind Kind, rhino_preview_data Data)> read)
        => IO.pure<Func<DisplayPipeline, Fin<Unit>>>(pipeline => {
            (rhino_preview_kind kind, rhino_preview_data data) = read(pipeline);
            return Native.Value<Unit>(kind, _ => {
                rhino_preview preview = new() {
                    geometry = (ON_Geometry*)geometry.Map(Interop.NativeGeometryConstPointer).IfNone(nint.Zero),
                    mesh_parameters = (ON_MeshParameters*)meshing.Map(Native.ConstPointer).IfNone(nint.Zero),
                    @object = owner,
                    color = Native.Argb(color),
                    kind = kind,
                    data = data,
                };
                return DisplayNative.rhino_preview_draw((CRhinoDisplayPipeline*)Interop.NativeNonConstPointer(pipeline), &preview);
            }, [pipeline, .. geometry.ToSeq(), .. meshing.ToSeq()]);
        });
}
