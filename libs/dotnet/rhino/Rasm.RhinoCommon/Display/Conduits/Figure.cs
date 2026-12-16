using System.Drawing;
using System.Runtime.CompilerServices;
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
    public sealed record Screen(Point2d At, int Height) : TextSpot;
    public sealed record World(Point3d At, int Height) : TextSpot;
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
    public sealed record Material(DisplayMaterial Value) : Finish;
    public sealed record Pattern(GrasshopperDisplayMaterial Value) : Finish;
    public sealed record Contours(Color Color, IsoDrawEffect Effect) : Finish;
    public sealed record Gradient(ColorGradient Value) : Finish;
    public sealed record VertexColors : Finish;
}

public closed record ObjectOutline {
    public sealed record Silhouette(float Thickness = -1f, uint Pattern = uint.MaxValue) : ObjectOutline;
    public sealed record Technical(float Border, float Contour, float Crease) : ObjectOutline;

    internal (rasm_rhino_preview_kind Kind, rasm_rhino_preview_data Data) Row
        => this switch {
            Silhouette { Thickness: var thickness, Pattern: var pattern } => (rasm_rhino_preview_kind.silhouette,
                new() { silhouette = new() { thickness = thickness, pattern = pattern } }),
            Technical { Border: var border, Contour: var silhouette, Crease: var crease } => (rasm_rhino_preview_kind.technical_wires,
                new() { technical_wires = new() { border = border, silhouette = silhouette, crease = crease } }),
        };
}

public closed record Figure {
    public sealed record Shaded(Seq<GeometryBase> Geometry, Finish Finish) : Figure;
    public sealed record Wires(Seq<GeometryBase> Geometry, DisplayPen Pen) : Figure {
        public int WireDensity { get; init; } = 1;
        public Option<ColorGradient> Gradient { get; init; }
    }
    public sealed record Points(Seq<Point3d> At, DisplayPointAttributes Mark) : Figure;
    public sealed record Arrows(Seq<Line> Along, DisplayPen Pen, ArrowHead Head) : Figure;
    public sealed record Annotation(AnnotationBase Text, Color Color) : Figure;
    public sealed record Words(string Text, TextSpot At, Color Color) : Figure {
        public string Face { get; init; } = "";
        public (bool Bold, bool Italic, bool Underlined) Style { get; init; }
        public (TextHorizontalAlignment Across, TextVerticalAlignment Down) Align { get; init; }
    }
    public sealed record Dot(TextDot Value, Color Fill, Color Text, Color Border) : Figure;
    public sealed record Panel(RectangleF Area, Corners Radius, Color Fill, float Border, Color Edge) : Figure;
    public sealed record Picture(DisplayImage Image, Func<DisplayPipeline, Rectangle> Destination) : Figure;
    public sealed record Sprites(DisplayBitmap Image, Seq<(Point3d At, Color Tint)> Places, float Size, bool InWorld) : Figure;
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
            Sprites { Places: var places } => new BoundingBox(places.Map(static place => place.At)),
            Object { Value: var found } => found.Geometry.GetBoundingBox(accurate: false),
            Outlined { Subject: var found } => found.Geometry.GetBoundingBox(accurate: false),
            Block { Value: var block } => Spanned(toSeq(block.GetObjects()).Map(static member => member.Geometry)),
            Placed { Motion: var motion, Figures: var figures } => Joined(figures) switch {
                { IsValid: true } box => new BoundingBox(box.GetCorners().Select(corner => motion * corner)),
                _ => BoundingBox.Empty,
            },
            Held { Figures: var figures } => Joined(figures),
            Custom { Area: var area } => area,
        };

    private static BoundingBox Spanned(Seq<GeometryBase> geometry)
        => geometry.Fold(BoundingBox.Empty, static (box, piece) => BoundingBox.Union(box, piece.GetBoundingBox(accurate: false)));

    internal static BoundingBox Joined(Seq<Figure> figures) => figures.Fold(BoundingBox.Empty, static (box, figure) => BoundingBox.Union(box, figure.Bounds));

    // --- [DRAWING]

    public static IO<Action<DisplayPipeline>> Drawn(Atom<Seq<Figure>> shown)
        => from images in atomIO(Seq<(DisplayImage Image, Owned<rasm_rhino_handle> Handle)>())
           from refused in atomIO(HashMap<Guid, Rectangle>())
           from released in Products.Released(IO.lift(() => images.Value).Bind(static held => held.MapM(static row => row.Handle.Release)).Map(static _ => unit))
           from synced in Synced(images, shown.Value)
           from tracked in HostEvent.Of(shown).Within(figures => Synced(images, figures))
           select (Action<DisplayPipeline>)(pipeline => Session.Run(IO.lift(() => Reported(pipeline, refused, DrawAll(shown.Value, pipeline, image => images.Value
               .Find(row => ReferenceEquals(row.Image, image))
               .Map(static row => row.Handle.Value)
               .ToFin(Fault.Of(RhinoReason.Unavailable, image.GetType()))))), nameof(Drawn)));

    private static IO<Unit> Synced(Atom<Seq<(DisplayImage Image, Owned<rasm_rhino_handle> Handle)>> images, Seq<Figure> figures)
        => from held in IO.lift(() => images.Value)
           let wanted = figures.Bind(static figure => figure.Images)
           let kept = held.Filter(row => wanted.Exists(image => ReferenceEquals(image, row.Image)))
           from dropped in held.Filter(row => !kept.Exists(keep => ReferenceEquals(keep.Image, row.Image))).MapM(static row => row.Handle.Release)
           from added in Native.Available
               ? toSeq(wanted.Filter(image => !kept.Exists(row => ReferenceEquals(row.Image, image))).Distinct<DisplayImage>(System.Collections.Generic.ReferenceEqualityComparer.Instance))
                   .MapM(image => Products.Owned(image.Added).Map(owned => (Image: image, Handle: owned)))
               : IO.pure(Seq<(DisplayImage Image, Owned<rasm_rhino_handle> Handle)>())
           from swapped in images.SwapIO(_ => kept + added)
           select unit;

    private static Fin<Unit> Reported(DisplayPipeline pipeline, Atom<HashMap<Guid, Rectangle>> refused, Fin<Unit> drawn) {
        (Guid viewport, Rectangle area) = (pipeline.Viewport.Id, pipeline.Viewport.Bounds);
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

    private Fin<Unit> Drawn(DisplayPipeline pipeline, Func<DisplayImage, Fin<rasm_rhino_handle>> handle)
        => this switch {
            Shaded { Geometry: var geometry, Finish: var finish } => geometry.Traverse(piece => Shade(pipeline, piece, finish)).As().Map(static _ => unit),
            Wires wires => wires.Gradient.Match(
                Some: gradient => wires.Geometry
                    .Traverse(static piece => piece switch {
                        LineCurve line => Fin.Succ(line.Line),
                        _ => Fault.Of(RhinoReason.Unsupported, piece.GetType()),
                    })
                    .As()
                    .Bind(lines => Drew(() => pipeline.DrawGradientLines(
                        lines, wires.Pen.Thickness, gradient.GetColorStops(), gradient.StartPoint, gradient.EndPoint, Linear(gradient), (float)gradient.Repeat))),
                None: () => wires.Geometry.Traverse(piece => Wire(pipeline, piece, wires.Pen, wires.WireDensity)).As().Map(static _ => unit)),
            Points { At: var at, Mark: var mark } => Try.lift(() => {
                using DisplayPointSet set = DisplayPointSet.Create(at.Map(static point => new DisplayPoint(point)));
                pipeline.DrawPoints(set, mark, new DisplayPointAttributes());
                return unit;
            }).Run(),
            Arrows { Along: var along, Pen.Color: var color, Head.Sizes: var sizes } => along.Traverse(line => Drew(() => pipeline.DrawArrow(line, color, sizes.Screen, sizes.Relative)))
                .As()
                .Map(static _ => unit),
            Annotation { Text: var text, Color: var color } => Drew(() => pipeline.DrawAnnotation(text, color)),
            Words { At: TextSpot.Screen { At: var at, Height: var height } } words => Drew(() => pipeline.Draw2dText(
                words.Text, words.Color, at, words.Align.Across, words.Align.Down, height, words.Face, words.Style.Bold, words.Style.Italic, words.Style.Underlined, strikethrough: false, applyKerning: true)),
            Words { At: TextSpot.World { At: var at, Height: var height } } words => Drew(() => pipeline.Draw2dText(
                words.Text, words.Color, at, words.Align.Across, words.Align.Down, height, words.Face, words.Style.Bold, words.Style.Italic, words.Style.Underlined, strikethrough: false, applyKerning: true)),
            Words { At: TextSpot.Lying { Plane: var plane, Height: var height } } words => Drew(() => pipeline.Draw3dText(
                words.Text, words.Color, plane, height, words.Face, words.Style.Bold, words.Style.Italic, words.Align.Across, words.Align.Down)),
            Dot { Value: var dot, Fill: var fill, Text: var text, Border: var border } => Drew(() => pipeline.DrawDot(dot, fill, text, border)),
            Panel { Area: var area, Radius: var radius, Fill: var fill, Border: var border, Edge: var edge } => Drew(() => pipeline.DrawRoundedRectangle(
                new PointF(area.X + area.Width / 2f, area.Y + area.Height / 2f), area.Width, area.Height,
                radius.TopLeft, radius.TopRight, radius.BottomRight, radius.BottomLeft, edge, border, fill)),
            Picture { Image: var image, Destination: var destination } => handle(image).Bind(drawing => image.Draw(pipeline, drawing, destination(pipeline))),
            Sprites { Image: var image, Places: var places, Size: var size, InWorld: var inWorld } => Try.lift(() => {
                DisplayBitmapDrawList list = new();
                list.SetPoints(places.Map(static place => place.At), places.Map(static place => place.Tint));
                pipeline.DrawSprites(image, list, size, inWorld);
                return unit;
            }).Run(),
            Object { Value: var found } => Drew(() => pipeline.DrawObject(found)),
            Block { Value: var block, Material: var material } => material.Match(
                Some: shaded => Drew(() => pipeline.DrawInstanceDefinitionShaded(block, shaded)),
                None: () => Drew(() => pipeline.DrawInstanceDefinition(block))),
            Analyzed { Geometry: var geometry, Analysis.Row: var row, Color: var color, Meshing: var meshing } => geometry.Traverse(piece => row.Match(
                    Left: settings => piece switch {
                        Brep brep => Drew(() => pipeline.DrawEmapPreview(brep, color, settings)),
                        Mesh mesh => Drew(() => pipeline.DrawEmapPreview(mesh, color, settings)),
                        _ => Fault.Of(RhinoReason.Unsupported, piece.GetType()),
                    },
                    Right: preview => Previewed(pipeline, Some(piece), meshing, default, color, preview)))
                .As()
                .Map(static _ => unit),
            Outlined { Subject: var found, Outline.Row: var preview, Color: var color } => Previewed(
                pipeline, None, None, new rasm_rhino_object { document = Conversions.Unset(Conversions.Serial(found.Document)), id = found.Id }, color, preview),
            Directions { Value: var indicators } => Drew(() => pipeline.DrawSurfaceDirectionIndicators(indicators)),
            Placed { Motion: var motion, Figures: var figures } => DrawState.Within([new DrawState.Model(motion)], pipeline, inner => DrawAll(figures, inner, handle)),
            Held { States: var states, Figures: var figures } => DrawState.Within(states, pipeline, inner => DrawAll(figures, inner, handle)),
            Custom { Draw: var draw } => Drew(() => draw(pipeline)),
        };

    private static Fin<Unit> DrawAll(Seq<Figure> figures, DisplayPipeline pipeline, Func<DisplayImage, Fin<rasm_rhino_handle>> handle)
        => figures.Traverse(figure => figure.Drawn(pipeline, handle)).As().Map(static _ => unit);

    private static Fin<Unit> Shade(DisplayPipeline pipeline, GeometryBase geometry, Finish finish)
        => (geometry, finish) switch {
            (Brep brep, Finish.Material { Value: var material }) => Drew(() => pipeline.DrawBrepShaded(brep, material)),
            (Mesh mesh, Finish.Material { Value: var material }) => Drew(() => pipeline.DrawMeshShaded(mesh, material)),
            (SubD subd, Finish.Material { Value: var material }) => Drew(() => pipeline.DrawSubDShaded(subd, material)),
            (Surface, Finish.Material { Value: var material }) => Optional(Brep.TryConvertBrep(geometry)).ToFin(Fault.Of(RhinoReason.Declined, geometry.GetType())).Bind(brep => {
                using (brep)
                    return Drew(() => pipeline.DrawBrepShaded(brep, material));
            }),
            (Hatch hatch, Finish.Material { Value.Diffuse: var diffuse }) => Drew(() => pipeline.DrawHatch(hatch, diffuse, diffuse)),
            (Hatch hatch, Finish.Gradient { Value: var gradient }) => Drew(() => pipeline.DrawGradientHatch(
                hatch, gradient.GetColorStops(), gradient.StartPoint, gradient.EndPoint, Linear(gradient), (float)gradient.Repeat, 0f, Color.Empty)),
            (Mesh mesh, Finish.Gradient { Value: var gradient }) => Drew(() => pipeline.DrawGradientMesh(
                mesh, gradient.GetColorStops(), gradient.StartPoint, gradient.EndPoint, Linear(gradient), (float)gradient.Repeat)),
            (Mesh mesh, Finish.Pattern { Value: var material }) => Drew(() => pipeline.DrawMeshShaded(mesh, material)),
            (Mesh mesh, Finish.Contours { Color: var color, Effect: var effect }) => Drew(() => pipeline.DrawMeshShaded(mesh, color, effect)),
            (Mesh mesh, Finish.VertexColors) => Drew(() => pipeline.DrawMeshFalseColors(mesh)),
            (_, Finish.Material or Finish.Pattern or Finish.Contours or Finish.Gradient or Finish.VertexColors) => Fault.Of(RhinoReason.Unsupported, (Geometry: geometry.GetType(), Finish: finish.GetType())),
        };

    private static Fin<Unit> Wire(DisplayPipeline pipeline, GeometryBase geometry, DisplayPen pen, int density)
        => geometry switch {
            Curve curve => Drew(() => pipeline.DrawCurve(curve, pen)),
            Brep brep => Drew(() => pipeline.DrawBrepWires(brep, pen.Color, density)),
            Extrusion extrusion => Drew(() => pipeline.DrawExtrusionWires(extrusion, pen.Color, density)),
            ClippingPlaneSurface clipping => Drew(() => pipeline.DrawClippingPlaneWires(clipping, pen.Color)),
            Surface surface => Drew(() => pipeline.DrawSurface(surface, pen.Color, density)),
            Mesh mesh => Drew(() => pipeline.DrawMeshWires(mesh, pen.Color, (int)MathF.Round(pen.Thickness, MidpointRounding.ToEven))),
            SubD subd => Drew(() => pipeline.DrawSubDWires(subd, pen.Color, pen.Thickness)),
            PointCloud cloud => Drew(() => pipeline.DrawPointCloud(cloud, pen.Thickness, pen.Color)),
            Hatch hatch => Drew(() => pipeline.DrawHatch(hatch, pen.Color, pen, Color.Empty)),
            Light light => Drew(() => pipeline.DrawLight(light, pen.Color)),
            Rhino.Geometry.Point point => Drew(() => pipeline.DrawPoint(point.Location, pen.Color)),
            _ => Fault.Of(RhinoReason.Unsupported, geometry.GetType()),
        };

    private static unsafe Fin<Unit> Previewed(
        DisplayPipeline pipeline, Option<GeometryBase> geometry, Option<MeshingParameters> meshing, rasm_rhino_object owner, Color color,
        (rasm_rhino_preview_kind Kind, rasm_rhino_preview_data Data) row)
        => Native.Value<Unit>(row.Kind, _ => {
            rasm_rhino_preview preview = new() {
                geometry = (void*)geometry.Map(Interop.NativeGeometryConstPointer).IfNone(nint.Zero),
                mesh_parameters = (void*)meshing.Map(MeshingPointer).IfNone(nint.Zero),
                @object = owner,
                color = Native.Argb(color),
                kind = row.Kind,
                data = row.Data,
            };
            return HostNative.rasm_rhino_preview_draw((void*)Interop.NativeNonConstPointer(pipeline), &preview);
        }, [pipeline, .. geometry.ToSeq(), .. meshing.ToSeq()]);

    private static bool Linear(ColorGradient gradient) => gradient.GradientType is GradientType.Linear or GradientType.LinearDisabled;

    private static Fin<Unit> Drew(Action draw) => Try.lift(fun(draw)).Run();

    [UnsafeAccessor(UnsafeAccessorKind.Method, Name = "ConstPointer")]
    private static extern nint MeshingPointer(MeshingParameters parameters);
}
