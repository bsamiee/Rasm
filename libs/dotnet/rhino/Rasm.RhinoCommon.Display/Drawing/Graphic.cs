using System.ComponentModel;
using System.Drawing;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Display.Analysis;
using Rasm.RhinoCommon.Events;
using Rasm.Skia.Media;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Geometry.Intersect;
using UnitsNet;

namespace Rasm.RhinoCommon.Display.Drawing;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ViewLine(Point2d Through, Angle Turn) {
    public static ViewLine Middle { get; } = new(new Point2d(0.5, 0.5), Angle.Zero);

    public Option<Guid> Viewport { get; init; }

    private Vector2d Along => new(double.Sin(Turn.Radians.ToDouble()), double.Cos(Turn.Radians.ToDouble()));

    public Option<Line> Across(Size frame) {
        Line course = new(new Point3d(Through.X * frame.Width, Through.Y * frame.Height, 0d), new Vector3d(Along.X, Along.Y, 0d));
        return Intersection.LineBox(course, new BoundingBox(Point3d.Origin, new Point3d(frame.Width, frame.Height, 0d)), tolerance: 0d, out Interval inside)
            ? Some(new Line(course.PointAt(inside.T0), course.PointAt(inside.T1)))
            : None;
    }

    internal rhino_view_side Beside(bool opposite) => new() {
        viewport = Viewport.IfNone(Guid.Empty),
        through = new Vector2d(Through.X, Through.Y),
        toward = (opposite ? -1d : 1d) * new Vector2d(Along.Y, -Along.X),
    };
}

public enum GraphicStage {
    BeforeObjects,
    BeforeTransparentObjects,
    AfterObjects,
    Foreground,
    Overlay,
}

[Description("A point of two numbers lies flat on the view, in pixels of 1/96 inch from its upper left")]
public readonly union TextSpot(Point2d, Point3d, Plane);

public readonly union Finish(Color, DisplayPen, DisplayMaterial, GrasshopperDisplayMaterial, Finish.Gradient, Finish.VertexColors, Finish.Analysis) {
    [Description("Fills a hatch or a mesh, and colors a line along its course. The boundary is the pen around a hatch, or the pen of the line")]
    public sealed record Gradient(ColorGradient Value) {
        public Option<DisplayPen> Boundary { get; init; }
        public Color Background { get; init; }
    }
    public sealed record VertexColors;
    public sealed record Analysis(SurfaceAnalysis Value, Color Color);
}

public closed record Graphic {
    public sealed record Geometry(Finish Finish, params Seq<GeometryBase> Shapes) : Graphic {
        public Seq<ComponentIndex> Faces { get; init; }
        public Option<MeshingParameters> Meshing { get; init; }
        [Description("The annotation of the model whose text fields fill those of the drawn one")]
        public Option<RhinoObject> Parent { get; init; }
        public Option<DrawnLength> Width { get; init; }
        [Description("Height of the words of an annotation, with its arrows and gaps in proportion. Without one it is as large as its style makes it")]
        public Option<DrawnLength> TextHeight { get; init; }
        public Option<(DisplayPen Smooth, DisplayPen Crease, DisplayPen Nonmanifold)> Interior { get; init; }
        public int WireDensity { get; init; } = 1;
    }
    public sealed record Points(Seq<Point3d> At, DisplayPointAttributes Mark) : Graphic {
        public DisplayPointAttributes Overrides { get; init; } = new();
    }
    public sealed record Arrows(Seq<Line> Along, DisplayPen Pen, Func<Line, DrawnLength> Head) : Graphic {
        public Option<DrawnLength> Width { get; init; }
    }
    public sealed record Words(string Text, TextSpot At, DrawnLength Height, Color Color) : Graphic {
        public bool Strikethrough { get; init; }
        public bool Kerning { get; init; } = true;
        public string Face { get; init; } = "";
        public (bool Bold, bool Italic, bool Underlined) Style { get; init; }
        public (TextHorizontalAlignment Across, TextVerticalAlignment Down) Align { get; init; }
    }
    public sealed record Dot(TextDot Value, Color Fill, Color Text, Color Border) : Graphic;
    public sealed record Panel(Func<SizeF, RectangleF> Area, Corners Radius, Color Fill, DrawnLength Border, Color Edge) : Graphic;
    public sealed record Picture(DisplayImage Image, Func<SizeF, RectangleF> Area) : Graphic;
    public sealed record Sprites(DisplayBitmap Image, Seq<(Point3d At, Color Tint)> Places, DrawnLength Size) : Graphic {
        public Vector3d Translation { get; init; }

        internal BoundingBox Extent {
            get {
                BoundingBox bounds = new(Places.Map(place => place.At + Translation));
                bounds.Inflate(Size is DrawnLength.Model { Units: var units } ? units / 2d : 0d);
                return bounds;
            }
        }
    }
    public sealed record Object(RhinoObject Value) : Graphic;
    public sealed record Block(InstanceDefinition Value, Option<DisplayMaterial> Material = default) : Graphic;
    public sealed record Outlined(RhinoObject Subject, Color Color) : Graphic {
        public Option<DrawnLength> Width { get; init; }
        public uint Pattern { get; init; } = uint.MaxValue;
    }
    public sealed record TechnicalWires(RhinoObject Subject, Color Color, DrawnLength Border, DrawnLength Contour, DrawnLength Crease) : Graphic;
    public sealed record Held(DrawState State, params Seq<Graphic> Graphics) : Graphic;
    public sealed record Custom(Func<BoundingBox> Area, Func<DisplayPipeline, Fin<Unit>> Draw) : Graphic {
        internal Func<rhino_handle> List { get; init; } = static () => default;
    }

    public Option<GraphicStage> Stage { get; init; }

    internal Option<rhino_handle> Hosted => this is Custom { Stage.IsNone: true, List: var list } ? Some(list()).Filter(static handle => handle.pool is not 0u) : None;

    // --- [STAGES]

    internal Seq<(GraphicStage Stage, Graphic Graphic)> Staged(GraphicStage outer) {
        GraphicStage stage = Stage.IfNone(outer);
        return this is Held held
            ? toSeq(held.Graphics.Bind(graphic => graphic.Staged(stage)).GroupBy(static row => row.Stage))
                .Map(group => (group.Key, (Graphic)(held with { Graphics = toSeq(group.Select(static row => row.Graphic)).Strict() }))).Strict()
            : [(stage, this)];
    }

    // --- [BOUNDS]

    public BoundingBox Bounds => In(Transform.Identity);

    internal bool ReadsBounds => this is Custom || (this is Held held && held.Graphics.Exists(static graphic => graphic.ReadsBounds));

    internal static BoundingBox Joined(Seq<Graphic> graphics, Transform pose)
        => graphics.Fold(BoundingBox.Empty, (box, graphic) => BoundingBox.Union(box, graphic.In(pose)));

    private BoundingBox In(Transform pose) {
        BoundingBox Moved(BoundingBox box) => box.IsValid && (pose.IsIdentity || box.Transform(pose)) ? box : BoundingBox.Empty;
        BoundingBox Spanned(Seq<GeometryBase> geometry) => geometry.Fold(BoundingBox.Empty, (box, piece) => BoundingBox.Union(box, piece.GetBoundingBox(pose)));
        BoundingBox Label(Words words, Plane plane, double height) {
            using Text3d text = new(words.Text, plane, height) {
                FontFace = words.Face, Bold = words.Style.Bold, Italic = words.Style.Italic,
                HorizontalAlignment = words.Align.Across, VerticalAlignment = words.Align.Down,
            };
            return Moved(text.BoundingBox);
        }

        return this switch {
            Geometry drawn => Spanned(drawn.Shapes),
            Points points => new BoundingBox(points.At.Map(point => pose * point)),
            Arrows arrows => new BoundingBox(arrows.Along.Bind(line => Seq(pose * line.From, pose * line.To))),
            Words words => (words.At, words.Height) switch {
                (Point2d, _) => BoundingBox.Empty,
                (Point3d at, _) => new BoundingBox(pose * at, pose * at),
                (Plane plane, DrawnLength.Model { Units: var units }) => Label(words, plane, units),
                (Plane plane, _) => new BoundingBox(pose * plane.Origin, pose * plane.Origin),
            },
            Panel or Picture => BoundingBox.Empty,
            Dot dot => dot.Value.GetBoundingBox(pose),
            Sprites sprites => Moved(sprites.Extent),
            Object obj => obj.Value.Geometry.GetBoundingBox(pose),
            Outlined { Subject: var subject } => subject.Geometry.GetBoundingBox(pose),
            TechnicalWires { Subject: var subject } => subject.Geometry.GetBoundingBox(pose),
            Block block => Spanned(toSeq(block.Value.GetObjects()).Map(static member => member.Geometry)),
            Held { State: { Projection2d: true } or { Projection.IsSome: true } } => BoundingBox.Empty,
            Held held => Joined(held.Graphics, held.State.ModelTransform.Map(motion => pose * motion).IfNone(pose)),
            Custom custom => Moved(custom.Area()),
        };
    }

    // --- [DRAWING]

    public static IO<(Func<BoundingBox> Bounds, Action<DisplayPipeline> Draw)> Drawn(Atom<Seq<Graphic>> shown, Option<IO<Unit>> redraw = default)
        => Scopes.Owned(
            from scene in GraphicScene.Open(shown.Value)
            from subscribed in HostEvent.Of(shown).Within(graphics => scene.Update(graphics) >> redraw.IfNone(unitIO))
            select (Bounds: fun(() => scene.Bounds), Draw: act((DisplayPipeline pipeline) => scene.Draw(pipeline, Enum.GetValues<GraphicStage>())))).Map(static held => held.Value);
}
