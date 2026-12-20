using System.Drawing;
using Rasm.RhinoCommon.Display.Analysis;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Skia.Media;
using Rhino.Display;
using Rhino.DocObjects;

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

public closed record Finish {
    public sealed record Material(DisplayMaterial Value) : Finish {
        public Option<Seq<int>> Faces { get; init; }
    }
    public sealed record Pattern(GrasshopperDisplayMaterial Value) : Finish;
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
    public sealed record Arrows(Seq<Line> Along, DisplayPen Pen, ArrowHead Head) : Figure;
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

        internal BoundingBox Extent {
            get {
                BoundingBox bounds = new(Places.Map(place => place.At + Translation));
                bounds.Inflate(InWorld ? Size / 2d : 0d);
                return bounds;
            }
        }
    }
    public sealed record Object(RhinoObject Value) : Figure;
    public sealed record Block(InstanceDefinition Value, Option<DisplayMaterial> Material = default) : Figure;
    public sealed record Analyzed(Seq<GeometryBase> Geometry, SurfaceAnalysis Analysis, Color Color) : Figure {
        public Option<MeshingParameters> Meshing { get; init; }
    }
    public sealed record Field(AnalysisPrepared Prepared, AnalysisPalette Palette) : Figure {
        public Option<AnalysisMeshCache> Cache { get; init; }
    }
    public sealed record Outlined(RhinoObject Subject, ObjectOutline Outline, Color Color) : Figure;
    public sealed record Directions(SurfaceDirectionIndicators Value) : Figure;
    public sealed record Placed(Transform Motion, Seq<Figure> Figures) : Figure;
    public sealed record Held(Seq<DrawState> States, Seq<Figure> Figures) : Figure;
    public sealed record Custom(BoundingBox Area, Action<DisplayPipeline> Draw) : Figure;

    // --- [BOUNDS]

    public BoundingBox Bounds => In(Transform.Identity);

    internal static BoundingBox Joined(Seq<Figure> figures, Transform pose)
        => figures.Fold(BoundingBox.Empty, (box, figure) => BoundingBox.Union(box, figure.In(pose)));

    private BoundingBox In(Transform pose) {
        BoundingBox Moved(BoundingBox box) => box.IsValid && (pose.IsIdentity || box.Transform(pose)) ? box : BoundingBox.Empty;
        BoundingBox Spanned(Seq<GeometryBase> geometry) => geometry.Fold(BoundingBox.Empty, (box, piece) => BoundingBox.Union(box, piece.GetBoundingBox(pose)));
        BoundingBox Label(Words words, TextSpot.Lying at) {
            using Text3d text = new(words.Text, at.Plane, at.Height) {
                FontFace = words.Face, Bold = words.Style.Bold, Italic = words.Style.Italic,
                HorizontalAlignment = words.Align.Across, VerticalAlignment = words.Align.Down,
            };
            return Moved(text.BoundingBox);
        }

        return this switch {
            Shaded shaded => Spanned(shaded.Geometry),
            Wires wires => Spanned(wires.Geometry),
            Analyzed analyzed => Spanned(analyzed.Geometry),
            Field field => Moved(field.Prepared.Bounds),
            Points points => new BoundingBox(points.At.Map(point => pose * point)),
            Arrows arrows => new BoundingBox(arrows.Along.Bind(line => Seq(pose * line.From, pose * line.To))),
            Annotation label => label.Text.GetBoundingBox(pose),
            Words { At: TextSpot.World { At: var at } } => new BoundingBox(pose * at, pose * at),
            Words { At: TextSpot.Lying at } words => Label(words, at),
            Words { At: TextSpot.Screen } or Panel or Picture or Directions => BoundingBox.Empty,
            Dot dot => dot.Value.GetBoundingBox(pose),
            Sprites sprites => Moved(sprites.Extent),
            Object obj => obj.Value.Geometry.GetBoundingBox(pose),
            Outlined outlined => outlined.Subject.Geometry.GetBoundingBox(pose),
            Block block => Spanned(toSeq(block.Value.GetObjects()).Map(static member => member.Geometry)),
            Placed placed => Joined(placed.Figures, pose * placed.Motion),
            Held held when held.States.Exists(static state => state is DrawState.Screen or DrawState.Projection) => BoundingBox.Empty,
            Held held => Joined(held.Figures, held.States.Fold(pose, static (outer, state) => state is DrawState.Model model ? outer * model.Motion : outer)),
            Custom custom => Moved(custom.Area),
        };
    }

    // --- [DRAWING]

    public static IO<(Func<BoundingBox> Bounds, Action<DisplayPipeline> Draw)> Drawn(Atom<Seq<Figure>> shown, Option<IO<Unit>> redraw = default)
        => Scopes.Owned(
            from scene in Scopes.Acquired(IO.lift(static () => new FigureScene()), static held => IO.lift(held.Dispose).OnMainThread)
            from prepared in scene.Update(shown.Value)
            from subscribed in HostEvent.Of(shown).Within(figures => scene.Update(figures) >> redraw.IfNone(unitIO))
            select (Bounds: fun(() => scene.Bounds), Draw: act((DisplayPipeline pipeline) => scene.Draw(pipeline)))).Map(static held => held.Value);
}
