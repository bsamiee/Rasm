using System.Collections.Generic;
using System.Drawing;
using Rasm.RhinoCommon.Display.Analysis;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Display.Conduits;

// --- [MODELS] --------------------------------------------------------------------------

public closed record TextSpot {
    public sealed record Screen(Point2d At, float Height) : TextSpot;
    public sealed record World(Point3d At, float Height) : TextSpot;
    public sealed record Lying(Plane Plane, double Height) : TextSpot;
}

public closed record ArrowHead {
    public sealed record Pixels(double Size) : ArrowHead;
    public sealed record OfLength(double Share) : ArrowHead;

    internal (double Screen, double Relative) Sizes
        => this switch {
            Pixels { Size: var size } => (size, 0d),
            OfLength { Share: var share } => (0d, share),
        };
}

public readonly record struct Corners(float TopLeft, float TopRight, float BottomRight, float BottomLeft);

public closed record Finish {
    public sealed record Material(DisplayMaterial Value) : Finish {
        public Option<Seq<int>> Faces { get; init; }
    }
    public sealed record Pattern(GrasshopperDisplayMaterial Value) : Finish;
    public sealed record Contours(Color Color, IsoDrawEffect Effect) : Finish;
    public sealed record Gradient(ColorGradient Value) : Finish {
        public Option<DisplayPen> Boundary { get; init; }
        public Color Background { get; init; }
    }
    public sealed record VertexColors : Finish;
}

public closed record ObjectOutline {
    public sealed record Silhouette(float Thickness = -1f, uint Pattern = uint.MaxValue) : ObjectOutline;
    public sealed record Technical(float Border, float Contour, float Crease) : ObjectOutline;

    internal (rhino_preview_kind Kind, rhino_preview_data Data) Row
        => this switch {
            Silhouette { Thickness: var thickness, Pattern: var pattern } => (rhino_preview_kind.silhouette,
                new() { silhouette = new() { thickness = thickness, pattern = pattern } }),
            Technical { Border: var border, Contour: var silhouette, Crease: var crease } => (rhino_preview_kind.technical_wires,
                new() { technical_wires = new() { border = border, silhouette = silhouette, crease = crease } }),
        };
}

public closed record Figure {
    public sealed record Shaded(Seq<GeometryBase> Geometry, Finish Finish) : Figure;
    public sealed record Wires(Seq<GeometryBase> Geometry, DisplayPen Pen) : Figure {
        public Option<(DisplayPen Smooth, DisplayPen Crease, DisplayPen Nonmanifold)> Interior { get; init; }
        public int WireDensity { get; init; } = 1;
        public Option<ColorGradient> Gradient { get; init; }
    }
    public sealed record Points(Seq<Point3d> At, DisplayPointAttributes Mark) : Figure {
        public DisplayPointAttributes Overrides { get; init; } = new();
    }
    public sealed record Arrows(Seq<Line> Along, DisplayPen Pen, ArrowHead Head) : Figure {
        internal Func<DisplayPipeline, Fin<Unit>> Draw {
            get {
                Line[] lines = Along.ToArray();
                (double pixels, double share) = Head.Sizes;
                return pipeline => Drew(() => {
                    pipeline.DrawLines(lines, Pen);
                    Along.Iter(line => pipeline.DrawArrowHead(line.To, line.Direction, Pen.Color, pixels, share * line.Length));
                });
            }
        }
    }
    public sealed record Annotation(AnnotationBase Text, Color Color, Option<RhinoObject> Parent = default) : Figure;
    public sealed record Words(string Text, TextSpot At, Color Color) : Figure {
        public bool Strikethrough { get; init; }
        public bool Kerning { get; init; } = true;
        public string Face { get; init; } = "";
        public (bool Bold, bool Italic, bool Underlined) Style { get; init; }
        public (TextHorizontalAlignment Across, TextVerticalAlignment Down) Align { get; init; }
    }
    public sealed record Dot(TextDot Value, Color Fill, Color Text, Color Border) : Figure;
    public sealed record Panel(RectangleF Area, Corners Radius, Color Fill, float Border, Color Edge) : Figure;
    public sealed record Picture(DisplayImage Image, Func<DisplayPipeline, Rectangle> Destination) : Figure;
    public sealed record Sprites(DisplayBitmap Image, Seq<(Point3d At, Color Tint)> Places, float Size, bool InWorld) : Figure {
        public Vector3d Translation { get; init; }

        internal Func<DisplayPipeline, Fin<Unit>> Draw {
            get {
                DisplayBitmapDrawList list = new();
                list.SetPoints(Places.Map(static place => place.At), Places.Map(static place => place.Tint));
                return pipeline => Drew(() => pipeline.DrawSprites(Image, list, Size, Translation, InWorld));
            }
        }
    }
    public sealed record Object(RhinoObject Value) : Figure;
    public sealed record Block(InstanceDefinition Value, Option<DisplayMaterial> Material = default) : Figure;
    public sealed record Analyzed(Seq<GeometryBase> Geometry, SurfaceAnalysis Analysis, Color Color) : Figure {
        public Option<MeshingParameters> Meshing { get; init; }
    }
    public sealed record Outlined(RhinoObject Subject, ObjectOutline Outline, Color Color) : Figure;
    public sealed record Directions(SurfaceDirectionIndicators Value) : Figure;
    public sealed record Placed(Transform Motion, Seq<Figure> Figures) : Figure;
    public sealed record Held(Seq<DrawState> States, Seq<Figure> Figures) : Figure;
    public sealed record Custom(BoundingBox Area, Action<DisplayPipeline> Draw) : Figure;

    // --- [BOUNDS]

    public BoundingBox Bounds
        => this switch {
            Shaded { Geometry: var geometry } => Spanned(geometry),
            Wires { Geometry: var geometry } => Spanned(geometry),
            Analyzed { Geometry: var geometry } => Spanned(geometry),
            Points { At: var at } => new BoundingBox(at),
            Arrows { Along: var along } => new BoundingBox(along.Bind(static line => Seq(line.From, line.To))),
            Annotation { Text: var text } => text.GetBoundingBox(accurate: false),
            Words { At: TextSpot.World { At: var at } } => new BoundingBox(at, at),
            Words { At: TextSpot.Lying { Plane.Origin: var origin } } => new BoundingBox(origin, origin),
            Words { At: TextSpot.Screen } => BoundingBox.Empty,
            Dot { Value: var dot } => dot.GetBoundingBox(accurate: false),
            Panel or Picture or Directions => BoundingBox.Empty,
            Sprites sprites => new BoundingBox(sprites.Places.Map(place => place.At + sprites.Translation)),
            Object { Value: var found } => found.Geometry.GetBoundingBox(accurate: false),
            Outlined { Subject: var found } => found.Geometry.GetBoundingBox(accurate: false),
            Block { Value: var block } => Spanned(toSeq(block.GetObjects()).Map(static member => member.Geometry)),
            Placed placed => Transformed(Joined(placed.Figures), placed.Motion),
            Held held => toSeq(held.States.OfType<DrawState.Model>()).FoldBack(Joined(held.Figures), static (box, model) => Transformed(box, model.Motion)),
            Custom { Area: var area } => area,
        };

    private static BoundingBox Transformed(BoundingBox box, Transform motion)
        => box.IsValid && box.Transform(motion) ? box : BoundingBox.Empty;

    private static BoundingBox Spanned(Seq<GeometryBase> geometry)
        => geometry.Fold(BoundingBox.Empty, static (box, piece) => BoundingBox.Union(box, piece.GetBoundingBox(accurate: false)));

    private static BoundingBox Joined(Seq<Figure> figures) => figures.Fold(BoundingBox.Empty, static (box, figure) => BoundingBox.Union(box, figure.Bounds));

    // --- [RESOURCES]

    public static IO<(Func<BoundingBox> Bounds, Action<DisplayPipeline> Draw)> Drawn(Atom<Seq<Figure>> shown)
        => (from scope in IO.env
            from refused in atomIO(HashMap<Guid, Rectangle>())
            from scene in atomIO(new Scene([], ImmutableDictionary.Create<DisplayImage, Owned<rhino_handle>>(ReferenceEqualityComparer.Instance)))
            from synced in Synced(scene, shown.Value)
            from tracked in HostEvent.Of(shown).Within(figures => Synced(scene, figures).Scoped(Some(scope)))
            select (Bounds: fun(() => scene.Value.Bounds), Draw: (Action<DisplayPipeline>)(pipeline => {
                Fin<Unit> drawn = Try.lift<Unit>(() => scene.Value.Draw(pipeline)).Run();
                _ = Reported(pipeline, refused, drawn).IfFail(static error => Session.Failed(error, nameof(Drawn)));
            }))).BracketFail();

    private sealed class Scene(Seq<Figure> figures, ImmutableDictionary<DisplayImage, Owned<rhino_handle>> images) {
        public ImmutableDictionary<DisplayImage, Owned<rhino_handle>> Images { get; } = images;
        public BoundingBox Bounds => Joined(figures);
        public Func<DisplayPipeline, Fin<Unit>> Draw { get; } = Compiled(figures,
            image => images.TryGetValue(image, out Owned<rhino_handle>? owned) ? owned.Value : Fault.Of(RhinoReason.Unavailable, image.GetType()));
    }

    private static IO<Unit> Synced(Atom<Scene> scene, Seq<Figure> figures)
        => (from held in IO.lift(() => scene.Value.Images)
            let wanted = figures.Bind(static figure => figure.Images).ToImmutableHashSet<DisplayImage>(ReferenceEqualityComparer.Instance)
            let dropped = toSeq(held.Keys.Where(image => !wanted.Contains(image))).Strict()
            from next in toSeq(wanted.Where(image => !held.ContainsKey(image)))
                .MapM(static image => Products.Owned(image.Added).Map(handle => KeyValuePair.Create(image, handle)))
                .Map(added => new Scene(figures, held.RemoveRange(dropped).AddRange(added))).BracketFail()
            from swapped in scene.SwapIO(_ => next)
            from released in Products.Each(dropped.Map(image => held[image].Release))
            select unit).OnMainThread.Uninterrupted;

    private static Fin<Unit> Reported(DisplayPipeline pipeline, Atom<HashMap<Guid, Rectangle>> refused, Fin<Unit> drawn) {
        RhinoViewport view = pipeline.Viewport;
        (Guid viewport, Rectangle area) = (view.Id, view.Bounds);
        return drawn switch {
            Fin<Unit>.Succ => Fin.Succ(refused.Swap(known => known.Remove(viewport))).Map(static _ => unit),
            _ when refused.Value.Find(viewport) == Some(area) => unit,
            _ => Fin.Succ(refused.Swap(known => known.AddOrUpdate(viewport, area))).Bind(_ => drawn),
        };
    }

    private Seq<DisplayImage> Images
        => this switch {
            Picture { Image: var image } => [image],
            Placed { Figures: var figures } => figures.Bind(static figure => figure.Images),
            Held { Figures: var figures } => figures.Bind(static figure => figure.Images),
            Shaded or Wires or Points or Arrows or Annotation or Words or Dot or Panel or Sprites or Object or Block or Analyzed or Outlined or Directions or Custom => [],
        };

    // --- [DRAWING]

    private static Func<DisplayPipeline, Fin<Unit>> Compiled(Seq<Figure> figures, Func<DisplayImage, Fin<rhino_handle>> handle) {
        Seq<Func<DisplayPipeline, Fin<Unit>>> draws = figures.Map(figure => figure.Prepared(handle)).Strict();
        return pipeline => draws.Traverse(draw => draw(pipeline)).As().Map(static _ => unit);
    }

    private Func<DisplayPipeline, Fin<Unit>> Prepared(Func<DisplayImage, Fin<rhino_handle>> handle)
        => this switch {
            Shaded { Geometry: var geometry, Finish: var finish } => pipeline => geometry.Traverse(piece => Shade(pipeline, piece, finish)).As().Map(static _ => unit),
            Wires wires => pipeline => wires.Gradient.Match(
                Some: gradient => wires.Geometry
                    .Traverse(static piece => piece switch {
                        LineCurve line => Fin.Succ(line.Line),
                        _ => Fault.Of(RhinoReason.Unsupported, piece.GetType()),
                    })
                    .As()
                    .Bind(lines => Drew(() => pipeline.DrawGradientLines(
                        lines, wires.Pen.Thickness, gradient.GetColorStops(), gradient.StartPoint, gradient.EndPoint, Linear(gradient), (float)gradient.Repeat))),
                None: () => wires.Geometry.Traverse(piece => Wire(pipeline, piece, wires)).As().Map(static _ => unit)),
            Points { At: var at, Mark: var mark, Overrides: var overrides } => pipeline => Try.lift(() => {
                using DisplayPointSet set = DisplayPointSet.Create(at.Map(static point => new DisplayPoint(point)));
                pipeline.DrawPoints(set, mark, overrides);
                return unit;
            }).Run(),
            Arrows arrows => arrows.Draw,
            Annotation label => pipeline => label.Parent.Match(
                Some: parent => Drew(() => pipeline.DrawAnnotation(label.Text, parent, label.Color)),
                None: () => Drew(() => pipeline.DrawAnnotation(label.Text, label.Color))),
            Words { At: TextSpot.Screen { At: var at, Height: var height } } words => pipeline => Drew(() => pipeline.Draw2dText(
                words.Text, words.Color, at, words.Align.Across, words.Align.Down, height, words.Face, words.Style.Bold, words.Style.Italic, words.Style.Underlined, words.Strikethrough, words.Kerning)),
            Words { At: TextSpot.World { At: var at, Height: var height } } words => pipeline => Drew(() => pipeline.Draw2dText(
                words.Text, words.Color, at, words.Align.Across, words.Align.Down, height, words.Face, words.Style.Bold, words.Style.Italic, words.Style.Underlined, words.Strikethrough, words.Kerning)),
            Words { At: TextSpot.Lying, Style.Underlined: true } or Words { At: TextSpot.Lying, Strikethrough: true } or Words { At: TextSpot.Lying, Kerning: false }
                => static _ => Fault.Of(RhinoReason.Unsupported, typeof(TextSpot.Lying)),
            Words { At: TextSpot.Lying { Plane: var plane, Height: var height } } words => pipeline => Drew(() => pipeline.Draw3dText(
                words.Text, words.Color, plane, height, words.Face, words.Style.Bold, words.Style.Italic, words.Align.Across, words.Align.Down)),
            Dot { Value: var dot, Fill: var fill, Text: var text, Border: var border } => pipeline => Drew(() => pipeline.DrawDot(dot, fill, text, border)),
            Panel { Area: var area, Radius: var radius, Fill: var fill, Border: var border, Edge: var edge } => pipeline => Drew(() => pipeline.DrawRoundedRectangle(
                new PointF(area.X + area.Width / 2f, area.Y + area.Height / 2f), area.Width, area.Height,
                radius.TopLeft, radius.TopRight, radius.BottomRight, radius.BottomLeft, edge, border, fill)),
            Picture picture => handle(picture.Image).Match<Func<DisplayPipeline, Fin<Unit>>>(
                Succ: drawing => pipeline => picture.Image.Draw(pipeline, drawing, picture.Destination(pipeline)),
                Fail: error => _ => error),
            Sprites sprites => sprites.Draw,
            Object { Value: var found } => pipeline => Drew(() => pipeline.DrawObject(found)),
            Block { Value: var block, Material: var material } => pipeline => material.Match(
                Some: shaded => Drew(() => pipeline.DrawInstanceDefinitionShaded(block, shaded)),
                None: () => Drew(() => pipeline.DrawInstanceDefinition(block))),
            Analyzed { Geometry: var geometry, Analysis: var analysis, Color: var color, Meshing: var meshing } => pipeline => {
                Either<Rhino.ApplicationSettings.EmapAnalysisSettingsState, (rhino_preview_kind Kind, rhino_preview_data Data)> row = analysis.Row;
                return geometry.Traverse(piece => row.Match(
                    Left: settings => piece switch {
                        Brep brep => Drew(() => pipeline.DrawEmapPreview(brep, color, settings)),
                        Mesh mesh => Drew(() => pipeline.DrawEmapPreview(mesh, color, settings)),
                        _ => Fault.Of(RhinoReason.Unsupported, piece.GetType()),
                    },
                    Right: preview => Previewed(pipeline, Some(piece), meshing, default, color, preview)))
                    .As().Map(static _ => unit);
            },
            Outlined { Subject: var found, Outline.Row: var preview, Color: var color } => pipeline => Previewed(
                pipeline, None, None, new rhino_object { document = Conversions.Unset(Conversions.Serial(found.Document)), id = found.Id }, color, preview),
            Directions { Value: var indicators } => pipeline => Drew(() => pipeline.DrawSurfaceDirectionIndicators(indicators)),
            Placed placed => DrawState.Within([new DrawState.Model(placed.Motion)], Compiled(placed.Figures, handle)),
            Held held => DrawState.Within(held.States, Compiled(held.Figures, handle)),
            Custom { Draw: var draw } => pipeline => Drew(() => draw(pipeline)),
        };

    private static Fin<Unit> Shade(DisplayPipeline pipeline, GeometryBase geometry, Finish finish)
        => (geometry, finish) switch {
            (Mesh mesh, Finish.Material material) => material.Faces.Match(
                Some: indices => indices.Traverse(index => Conversions.Within(index, mesh.Faces.Count)).As()
                    .Bind(_ => Drew(() => pipeline.DrawMeshShaded(mesh, material.Value, indices.ToArray()))),
                None: () => Drew(() => pipeline.DrawMeshShaded(mesh, material.Value))),
            (_, Finish.Material { Faces.IsSome: true }) => Fault.Of(RhinoReason.Unsupported, geometry.GetType()),
            (Brep brep, Finish.Material { Value: var material }) => Drew(() => pipeline.DrawBrepShaded(brep, material)),
            (SubD subd, Finish.Material { Value: var material }) => Drew(() => pipeline.DrawSubDShaded(subd, material)),
            (Surface, Finish.Material { Value: var material }) => Optional(Brep.TryConvertBrep(geometry)).ToFin(Fault.Of(RhinoReason.Declined, geometry.GetType())).Bind(brep => {
                using (brep)
                    return Drew(() => pipeline.DrawBrepShaded(brep, material));
            }),
            (Hatch hatch, Finish.Material { Value.Diffuse: var diffuse }) => Drew(() => pipeline.DrawHatch(hatch, diffuse, diffuse)),
            (Hatch hatch, Finish.Gradient { Value: var gradient } fill) => fill.Boundary.Match(
                Some: pen => Drew(() => pipeline.DrawGradientHatch(hatch, gradient.GetColorStops(), gradient.StartPoint, gradient.EndPoint,
                    Linear(gradient), (float)gradient.Repeat, pen, fill.Background)),
                None: () => Drew(() => pipeline.DrawGradientHatch(hatch, gradient.GetColorStops(), gradient.StartPoint, gradient.EndPoint,
                    Linear(gradient), (float)gradient.Repeat, 0f, Color.Empty))),
            (Mesh mesh, Finish.Gradient { Value: var gradient }) => Drew(() => pipeline.DrawGradientMesh(
                mesh, gradient.GetColorStops(), gradient.StartPoint, gradient.EndPoint, Linear(gradient), (float)gradient.Repeat)),
            (Mesh mesh, Finish.Pattern { Value: var material }) => Drew(() => pipeline.DrawMeshShaded(mesh, material)),
            (Mesh mesh, Finish.Contours { Color: var color, Effect: var effect }) => Drew(() => pipeline.DrawMeshShaded(mesh, color, effect)),
            (Mesh mesh, Finish.VertexColors) => Drew(() => pipeline.DrawMeshFalseColors(mesh)),
            (_, Finish.Material or Finish.Pattern or Finish.Contours or Finish.Gradient or Finish.VertexColors) => Fault.Of(RhinoReason.Unsupported, (Geometry: geometry.GetType(), Finish: finish.GetType())),
        };

    private static Fin<Unit> Wire(DisplayPipeline pipeline, GeometryBase geometry, Wires wires) {
        DisplayPen pen = wires.Pen;
        return geometry switch {
            Curve curve => Drew(() => pipeline.DrawCurve(curve, pen)),
            Brep brep => Drew(() => pipeline.DrawBrepWires(brep, pen.Color, wires.WireDensity)),
            Extrusion extrusion => Drew(() => pipeline.DrawExtrusionWires(extrusion, pen.Color, wires.WireDensity)),
            ClippingPlaneSurface clipping => Drew(() => pipeline.DrawClippingPlaneWires(clipping, pen.Color)),
            Surface surface => Drew(() => pipeline.DrawSurface(surface, pen.Color, wires.WireDensity)),
            Mesh mesh => Drew(() => pipeline.DrawMeshWires(mesh, pen.Color, (int)MathF.Round(pen.Thickness, MidpointRounding.ToEven))),
            SubD subd => wires.Interior.Match(
                Some: pens => Drew(() => pipeline.DrawSubDWires(subd, pen, pens.Smooth, pens.Crease, pens.Nonmanifold)),
                None: () => Drew(() => pipeline.DrawSubDWires(subd, pen.Color, pen.Thickness))),
            PointCloud cloud => Drew(() => pipeline.DrawPointCloud(cloud, pen.Thickness, pen.Color)),
            Hatch hatch => Drew(() => pipeline.DrawHatch(hatch, pen.Color, pen, Color.Empty)),
            Light light => Drew(() => pipeline.DrawLight(light, pen.Color)),
            Rhino.Geometry.Point point => Drew(() => pipeline.DrawPoint(point.Location, pen.Color)),
            _ => Fault.Of(RhinoReason.Unsupported, geometry.GetType()),
        };
    }

    private static unsafe Fin<Unit> Previewed(
        DisplayPipeline pipeline, Option<GeometryBase> geometry, Option<MeshingParameters> meshing, rhino_object owner, Color color,
        (rhino_preview_kind Kind, rhino_preview_data Data) row)
        => Native.Value<Unit>(row.Kind, _ => Native.Sent(meshing.Map(Native.Meshing), fields => {
            rhino_preview preview = new() {
                geometry = (void*)geometry.Map(Interop.NativeGeometryConstPointer).IfNone(nint.Zero),
                mesh_parameters = fields,
                @object = owner,
                color = Native.Argb(color),
                kind = row.Kind,
                data = row.Data,
            };
            return HostNative.rhino_preview_draw((void*)Interop.NativeNonConstPointer(pipeline), &preview);
        }), [pipeline, .. geometry.ToSeq(), .. meshing.ToSeq()]);

    private static bool Linear(ColorGradient gradient) => gradient.GradientType is GradientType.Linear or GradientType.LinearDisabled;

    private static Fin<Unit> Drew(Action draw) => Try.lift(draw).Run();
}
