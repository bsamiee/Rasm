using System.Collections.Generic;
using System.Drawing;
using BitFaster.Caching;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.Traversals;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Display.Drawing;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class GraphicScene : IDisposable {
    private sealed class Frame(Scoped<EnvIO> resources, Seq<Graphic> graphics,
        FrozenDictionary<DisplayImage, Image> images, FrozenDictionary<GraphicStage, Painting> stages) {
        private readonly BoundingBox _still = Graphic.Joined(graphics.Filter(static graphic => !graphic.ReadsBounds), Transform.Identity);
        private readonly Seq<Graphic> _moving = graphics.Filter(static graphic => graphic.ReadsBounds).Strict();

        internal Scoped<EnvIO> Resources { get; } = resources;
        internal BoundingBox Bounds => BoundingBox.Union(_still, Graphic.Joined(_moving, Transform.Identity));
        internal FrozenDictionary<DisplayImage, Image> Images { get; } = images;
        internal FrozenDictionary<GraphicStage, Painting> Stages { get; } = stages;
    }

    private sealed class Painting(Func<DisplayPipeline, Fin<Unit>> paint) {
        private readonly Lock _gate = new();
        private (Guid View, Rectangle Area, Error Failure)? _last;

        internal void Draw(DisplayPipeline pipeline) {
            (Guid, Rectangle, Error)? next = Try.lift(() => paint(pipeline)).Run().Match<(Guid, Rectangle, Error)?>(
                Succ: static _ => null,
                Fail: error => pipeline.Viewport is { } view ? (view.Id, view.Bounds, error) : (Guid.Empty, Rectangle.Empty, error));
            lock (_gate) {
                if (_last == next)
                    return;
                _last = next;
            }

            if (next is { } failure)
                _ = Session.Failed(failure.Item3, nameof(Graphic.Drawn));
        }
    }

    private sealed class Image(EnvIO resources, Func<DisplayPipeline, Rectangle, Fin<Unit>> draw) : IDisposable {
        private int _references = 1;

        internal Func<DisplayPipeline, Rectangle, Fin<Unit>> Draw { get; } = draw;

        internal Image Retain() {
            Interlocked.Increment(ref _references);
            return this;
        }

        public void Dispose() {
            if (Interlocked.Decrement(ref _references) is 0)
                resources.Dispose();
        }
    }

    private readonly Lock _gate = new();
    private Frame? _frame;
    private bool _closed;

    internal static IO<GraphicScene> Open(Seq<Graphic> graphics)
        => from scene in Scopes.Acquired(IO.lift(static () => new GraphicScene()), static held => IO.lift(held.Dispose).OnMainThread)
           from prepared in scene.Update(graphics)
           select scene;

    internal BoundingBox Bounds => Volatile.Read(ref _frame)?.Bounds ?? BoundingBox.Empty;

    internal bool Draws => Volatile.Read(ref _frame) is { Stages.Count: > 0 };

    internal void Draw(DisplayPipeline pipeline, params ReadOnlySpan<GraphicStage> stages) {
        (Frame? frame, Lifetime<EnvIO>? lifetime) = Read();
        using (lifetime)
            foreach (GraphicStage stage in stages)
                frame?.Stages.GetValueOrDefault(stage)?.Draw(pipeline);
    }

    internal IO<Unit> Update(Seq<Graphic> graphics)
        => IO.lift(Read).Using(held => Prepare(graphics, held.Frame), static held => IO.lift(() => held.Lifetime?.Dispose())).Uninterrupted.OnMainThread;

    private (Frame? Frame, Lifetime<EnvIO>? Lifetime) Read() {
        lock (_gate)
            return (_frame, _frame?.Resources.CreateLifetime());
    }

    private IO<Unit> Prepare(Seq<Graphic> graphics, Frame? prior) {
        static Seq<DisplayImage> Pictures(Seq<Graphic> nodes) => nodes.Bind(static node => node switch {
            Graphic.Picture picture => Seq(picture.Image),
            Graphic.Held held => Pictures(held.Graphics),
            _ => Seq<DisplayImage>(),
        });
        IEqualityComparer<DisplayImage> identity = ReferenceEqualityComparer.Instance;
        IO<(DisplayImage Source, Image Image)> PrepareImage(DisplayImage source)
            => Scopes.Acquired(prior is not null && prior.Images.TryGetValue(source, out Image? kept)
                    ? IO.lift(kept.Retain)
                    : Retained(source.Loaded, static (draw, scope) => new Image(scope, draw)))
                .Map(image => (source, image));

        return Retained(
                from loaded in toSeq(Pictures(graphics).AsEnumerable().Distinct(identity)).MapM(PrepareImage)
                let images = loaded.ToFrozenDictionary(static row => row.Source, static row => row.Image, identity)
                let drawing = new FigureDrawing(source => IO.pure(images[source].Draw))
                from stages in toSeq(graphics.Bind(static graphic => graphic.Staged(GraphicStage.AfterObjects)).GroupBy(static row => row.Stage))
                    .MapM(stage => drawing.Compile(toSeq(stage).Map(static row => row.Graphic).Strict()).Map(paint => (stage.Key, Painting: new Painting(paint))))
                select (Images: images, Stages: stages.ToFrozenDictionary(static row => row.Key, static row => row.Painting)),
                (scene, resources) => new Frame(new Scoped<EnvIO>(resources), graphics, scene.Images, scene.Stages))
            .Bind(next => IO.lift(() => {
                Frame? retired;
                lock (_gate)
                    retired = _closed || !ReferenceEquals(prior, _frame) ? next : Interlocked.Exchange(ref _frame, next);
                retired?.Resources.Dispose();
            }));
    }

    private static IO<TOut> Retained<T, TOut>(IO<T> acquire, Func<T, EnvIO, TOut> retain)
        => IO.lift(static () => EnvIO.New(token: CancellationToken.None))
            .Transferring(scope => acquire.Scoped(Some(scope)).Map(value => retain(value, scope)), static scope => IO.lift(scope.Dispose));

    public void Dispose() {
        Frame? retired;
        lock (_gate) {
            _closed = true;
            retired = Interlocked.Exchange(ref _frame, value: null);
        }

        retired?.Resources.Dispose();
    }
}

internal sealed class FigureDrawing(Func<DisplayImage, IO<Func<DisplayPipeline, Rectangle, Fin<Unit>>>> picture) {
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
            Graphic.Dot dot => Paint(pipeline => pipeline.DrawDot(dot.Value, dot.Fill, dot.Text, dot.Border)),
            Graphic.Panel panel => Paint(pipeline => Panel(pipeline, panel, panel.Area(pipeline))),
            Graphic.Picture image => picture(image.Image).Map<Func<DisplayPipeline, Fin<Unit>>>(draw => pipeline => draw(pipeline, image.Destination(pipeline))),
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
            Color color => Stroked(drawn, new DisplayPen { Color = color }),
            DisplayPen pen => Stroked(drawn, pen),
            DisplayMaterial material => Batch(drawn.Shapes, piece => piece is Mesh mesh && !drawn.Faces.IsEmpty
                ? IO.lift(drawn.Faces.Traverse(face => Conversions.Within(face.Index, mesh.Faces.Count)).As()).Bind(_ => {
                    int[] faces = [.. drawn.Faces.Map(static face => face.Index)];
                    return Paint(pipeline => pipeline.DrawMeshShaded(mesh, material, faces));
                })
                : piece.DuplicateFaces(drawn.Faces).Bind(part => Material(part, material))),
            GrasshopperDisplayMaterial pattern => drawn.Shapes.MapM(piece => piece.DuplicateFaces(drawn.Faces).Bind(part => Meshes(part, drawn.Meshing)))
                .Map(static parts => parts.Flatten().Strict())
                .Map<Func<DisplayPipeline, Fin<Unit>>>(meshes => pipeline => pipeline.DrawPattern(meshes, pattern)),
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
        (ColorStop[] stops, Point3d start, Point3d end, bool linear, float repeat) = Ramp(fill.Value);
        return piece switch {
            Hatch hatch => fill.Boundary.Match(
                Some: pen => Paint(pipeline => pipeline.DrawGradientHatch(hatch, stops, start, end, linear, repeat, pipeline.PenOf(pen, width), fill.Background)),
                None: () => Paint(pipeline => pipeline.DrawGradientHatch(hatch, stops, start, end, linear, repeat, 0f, Color.Empty))),
            Mesh mesh => Paint(pipeline => pipeline.DrawGradientMesh(mesh, stops, start, end, linear, repeat)),
            _ => Unsupported(piece.GetType()),
        };
    }

    private static (ColorStop[], Point3d, Point3d, bool, float) Ramp(ColorGradient gradient)
        => (gradient.GetColorStops(), gradient.StartPoint, gradient.EndPoint, gradient.GradientType is GradientType.Linear or GradientType.LinearDisabled, (float)gradient.Repeat);

    // --- [STROKES]

    private static IO<Func<DisplayPipeline, Fin<Unit>>> Stroked(Graphic.Geometry drawn, DisplayPen pen)
        => drawn.Gradient.Match(
            Some: gradient => IO.lift(drawn.Shapes.Traverse(static piece => piece is LineCurve line
                    ? Fin.Succ(line.Line) : Fault.Of(RhinoReason.Unsupported, piece.GetType())).As())
                .Bind(lines => {
                    Line[] baked = [.. lines];
                    (ColorStop[] stops, Point3d start, Point3d end, bool linear, float repeat) = Ramp(gradient);
                    return Paint(pipeline => pipeline.DrawGradientLines(baked, pipeline.PixelsOf(pen, drawn.Width, start), stops, start, end, linear, repeat));
                }),
            None: () => Batch(drawn.Shapes, piece => piece.DuplicateFaces(drawn.Faces).Bind(part => Wires(part, pen, drawn))));

    private static IO<Func<DisplayPipeline, Fin<Unit>>> Wires(GeometryBase piece, DisplayPen pen, Graphic.Geometry drawn) {
        Color color = pen.Color;
        float Pixels(DisplayPipeline pipeline) => pipeline.PixelsOf(pen, drawn.Width, piece.GetBoundingBox(accurate: false).Center);

        return piece switch {
            Curve curve => Curves([curve], pen, drawn.Width),
            Brep brep => Framed(() => brep.GetWireframe(drawn.WireDensity), pen, drawn.Width),
            Extrusion extrusion => Framed(extrusion.GetWireframe, pen, drawn.Width),
            ClippingPlaneSurface clipping => Paint(pipeline => pipeline.DrawClippingPlaneWires(clipping, color)),
            Surface surface => Solid(surface).Bind(brep => Framed(() => brep.GetWireframe(drawn.WireDensity), pen, drawn.Width)),
            Mesh mesh => Paint(pipeline => pipeline.DrawMeshWires(mesh, color, int.Max(1, (int)float.Round(Pixels(pipeline))))),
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
            AnnotationBase annotation => drawn.Parent.Match(
                Some: owner => Paint(pipeline => pipeline.DrawAnnotation(annotation, owner, color)),
                None: () => Paint(pipeline => pipeline.DrawAnnotation(annotation, color))),
            TextDot dot => Paint(pipeline => pipeline.DrawDot(dot, color, Legible(color), Legible(color))),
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
                (double pixels, double units) = head is DrawnLength.Model { Units: var size } ? (0d, size) : (pipeline.PixelsOf(head, line.To).IfNone(0d), 0d);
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

    private static IO<Func<DisplayPipeline, Fin<Unit>>> Words(Graphic.Words words)
        => words.At switch {
            Point2d at => Paint(pipeline => pipeline.PixelsOf(words.Height, Point3d.Origin).Iter(height => pipeline.Draw2dText(
                words.Text, words.Color, at, words.Align.Across, words.Align.Down, (float)height, words.Face,
                words.Style.Bold, words.Style.Italic, words.Style.Underlined, words.Strikethrough, words.Kerning))),
            Point3d at => Paint(pipeline => pipeline.PixelsOf(words.Height, at).Iter(height => pipeline.Draw2dText(
                words.Text, words.Color, at, words.Align.Across, words.Align.Down, (float)height, words.Face,
                words.Style.Bold, words.Style.Italic, words.Style.Underlined, words.Strikethrough, words.Kerning))),
            Plane plane when words.Style.Underlined || words.Strikethrough || !words.Kerning => Unsupported(plane),
            Plane plane => Paint(pipeline => pipeline.UnitsOf(words.Height, plane.Origin).Iter(height => pipeline.Draw3dText(
                words.Text, words.Color, plane, height, words.Face, words.Style.Bold, words.Style.Italic, words.Align.Across, words.Align.Down))),
        };

    private static void Panel(DisplayPipeline pipeline, Graphic.Panel panel, RectangleF area) {
        float scale = (float)pipeline.Scale.Pixel;
        pipeline.DrawRoundedRectangle(new PointF(area.X + area.Width / 2f, area.Y + area.Height / 2f), area.Width, area.Height,
            panel.Radius.TopLeft * scale, panel.Radius.TopRight * scale, panel.Radius.BottomRight * scale, panel.Radius.BottomLeft * scale,
            panel.Edge, (float)pipeline.PixelsOf(panel.Border, Point3d.Origin).IfNone(0d), panel.Fill);
    }

    private static IO<Func<DisplayPipeline, Fin<Unit>>> Sprites(Graphic.Sprites sprites) {
        DisplayBitmapDrawList list = new();
        list.SetPoints(sprites.Places.Map(static place => place.At), sprites.Places.Map(static place => place.Tint));
        Point3d middle = sprites.Extent.Center;
        return sprites.Size is DrawnLength.Model { Units: var units }
            ? Paint(pipeline => pipeline.DrawSprites(sprites.Image, list, (float)units, sprites.Translation, sizeInWorldSpace: true))
            : Paint(pipeline => pipeline.PixelsOf(sprites.Size, middle).Iter(pixels =>
                pipeline.DrawSprites(sprites.Image, list, (float)pixels, sprites.Translation, sizeInWorldSpace: false)));
    }

    // --- [PREVIEWS]

    private static IO<Func<DisplayPipeline, Fin<Unit>>> Analyze(GeometryBase piece, Finish.Analysis analysis, Option<MeshingParameters> meshing) {
        IO<Func<DisplayPipeline, Fin<Unit>>> PaintMeshes(Action<DisplayPipeline, Mesh> draw)
            => Meshes(piece, meshing).Bind(meshes => Paint(pipeline => {
                foreach (Mesh part in meshes.AsSpan())
                    draw(pipeline, part);
            }));

        return analysis.Value.Preview(
            environment: settings => piece is Brep brep && meshing.IsNone
                ? Paint(pipeline => pipeline.DrawEmapPreview(brep, analysis.Color, settings))
                : PaintMeshes((pipeline, mesh) => pipeline.DrawEmapPreview(mesh, analysis.Color, settings)),
            contours: effect => PaintMeshes((pipeline, mesh) => pipeline.DrawMeshShaded(mesh, analysis.Color, effect)),
            native: row => Preview(Some(piece), meshing, default, analysis.Color, _ => row));
    }

    private static IO<Func<DisplayPipeline, Fin<Unit>>> Traced(RhinoObject subject, Color color, rhino_preview_kind kind, Func<Func<DrawnLength, float>, rhino_preview_data> data)
        => Preview(None, None, new() { document = Conversions.Unset(Conversions.Serial(subject.Document)), id = subject.Id }, color, pipeline => {
            Point3d at = subject.Geometry.GetBoundingBox(accurate: false).Center;
            return (kind, data(length => (float)pipeline.PixelsOf(length, at).IfNone(ModeWidth)));
        });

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
                return HostNative.rhino_preview_draw((CRhinoDisplayPipeline*)Interop.NativeNonConstPointer(pipeline), &preview);
            }, [pipeline, .. geometry.ToSeq(), .. meshing.ToSeq()]);
        });
}
