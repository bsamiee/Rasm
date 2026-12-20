using Rasm.RhinoCommon.Widgets.Details;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using System.Drawing;
using Rasm.RhinoCommon.Display.Conduits;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Media;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Display;
using Rhino.DocObjects;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Widgets.Hosts;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class ViewportFrame(RhinoDoc document, Widget widget, WidgetPresence presence, Func<ThemeKey, Fin<Unicolour>> palette,
    ScalarScope scope, Atom<Option<(Guid Viewport, Point2d Client)>> pointer, Func<DisplayImage, Option<DisplayBitmap>> bitmap) {
    private static readonly BoundingBox s_unit = new(-1d, -1d, -1d, 1d, 1d, 1d);
    private const int Samples = 64;
    private readonly RhinoDoc _document = document;

    internal Widget Shown { get; } = widget;
    internal WidgetPresence Presence { get; } = presence;
    private ScalarScope Scope { get; } = scope;
    private WidgetStyleSheet Styles { get; } = WidgetStyleSheet.Base.Combine(widget.StyleSheet).Combine(presence.StyleSheet);
    private QuantityFormat Format { get; } = RhinoQuantities.Of(document, coordinates: true);
    private double Scale => double.Max(Presence.Scale, 0.25d);

    private Seq<WidgetPart> PartsIn(Guid viewport) => Shown.Parts.Filter(part => part.Viewport.ForAll(viewport.Equals));

    // --- [PICKING]

    internal bool Live(WidgetPart part)
        => Presence is { Visible: true, Enabled: true } && part.Input is not PartInput.Passive
            && part.Enabled && part.Group.ForAll(static group => group.Enabled) && part.Shown.ForAll(shown => shown.Value(Scope) > 0d);

    internal Option<(WidgetPart Part, double Distance, double Depth, Option<Point3d> Surface)> Hit(RhinoViewport viewport, Point2d at, double dpi)
        => Presence is not { Visible: true, Enabled: true } ? None
            : toSeq(PartsIn(viewport.Id).Filter(Live)
                .Choose(part => Pick(part, viewport, at, dpi))
                .OrderBy(static row => row.Surface.IsSome)
                .ThenByDescending(static row => row.Part.Rank.IfNone(0))
                .ThenBy(static row => row.Distance)
                .ThenBy(static row => row.Depth))
                .Head;

    private Option<(WidgetPart Part, double Distance, double Depth, Option<Point3d> Surface)> Pick(WidgetPart part, RhinoViewport viewport, Point2d pointer, double dpi)
        => Placed(part, Scope, viewport, dpi).ToOption().Bind(placed => {
            WidgetStyle style = Styles.For(part);
            ScalarScope scope = Scope with { Proximity = at => viewport.WorldToClient(at.Anchor(Scope)).DistanceTo(pointer) / dpi };
            Point2d Client(Point3d point) => viewport.WorldToClient(placed * point);
            Point3d anchor = part.Anchor(scope, placed);
            Point3d sample = new(pointer.X, pointer.Y, 0d);
            Point3d Screen(Point2d at) => new(at.X, at.Y, 0d);
            double Along(Primitive.Path path)
                => new Polyline(Closed(path.Through.Map(point => point.Value(scope)), path.Closed).Map(point => Screen(Client(point))))
                    .ClosestPoint(sample).DistanceTo(sample);

            Option<Point3d> Interior(Primitive.Path path) {
                Seq<Point3d> corners = path.Through.Map(point => placed * point.Value(scope)).Strict();
                using Curve? outline = path.CurveThrough(corners.Map(corner => Screen(viewport.WorldToClient(corner))));
                return outline?.Contains(sample, Plane.WorldXY, RhinoMath.ZeroTolerance) is PointContainment.Inside
                    && Plane.FitPlaneToPoints(corners, out Plane plane) is PlaneFitResult.Success ? viewport.Unproject(pointer, plane) : None;
            }

            double Around(Primitive.Sector sector) {
                Arc arc = sector.Swept(scope);
                Plane plane = arc.Plane;
                return arc.IsValid && plane.Transform(placed) && placed.TryGetInverse(out Transform local)
                    ? viewport.Unproject(pointer, plane).Map(hit => pointer.DistanceTo(Client(arc.ClosestPoint(local * hit)))).IfNone(double.PositiveInfinity)
                    : double.PositiveInfinity;
            }

            bool clear = Colored(style.Fill, scope).Exists(static fill => fill.A is 0)
                && Colored(style.Stroke, scope).Exists(static stroke => stroke.A is 0);
            Option<Point3d> surface = clear && part.Primitives is [Primitive.Path { Degree: 1, Closed: true, Fill.IsNone: true } outline]
                ? Interior(outline) : None;
            double Gap(Primitive primitive) => primitive switch {
                Primitive.Path { Degree: 1 } path when path.Through.Count > 1 => Along(path),
                Primitive.Geometry { Value: Rhino.Geometry.Point point } => pointer.DistanceTo(Client(point.Location)),
                Primitive.Grip grip => pointer.DistanceTo(Client(grip.At.Value(scope))),
                Primitive.Sector sector => Around(sector),
                Primitive.Path or Primitive.Geometry or Primitive.Built or Primitive.Samples or Primitive.Ruler or Primitive.Shape or Primitive.Label
                    or Primitive.Field or Primitive.Burst or Primitive.Inset or Primitive.Painting or Primitive.Image or Primitive.Object or CameraPicture
                    => double.PositiveInfinity,
            };
            double distance = part.Primitives.Fold(part.Primitives.Exists(static primitive => primitive is Primitive.Sector)
                ? double.PositiveInfinity : viewport.WorldToClient(anchor).DistanceTo(pointer),
                (nearest, primitive) => double.Min(nearest, Gap(primitive)));
            double radius = style.PickboxRadius.Map(radius => radius * Scale).IfNone(ModelAidSettings.MousePickboxRadius) * dpi;
            return Conversions.Present((surface.IsSome || distance <= radius) && Revealed(part, style, scope),
                (part, distance, (anchor - viewport.CameraLocation) * viewport.CameraDirection, surface));
        });

    // --- [DRAWING]

    internal BoundingBox Bounds
        => !Presence.Visible ? BoundingBox.Empty : Shown.Parts.Filter(part => part.Shown.ForAll(shown => shown.Value(Scope) > 0d))
            .Fold(BoundingBox.Empty, (box, part) => BoundingBox.Union(box, part.Placed(Scope).Map(moved =>
                part.Frame is PartFrame.Model
                    ? new BoundingBox(part.Primitives.Bind(primitive => primitive.Positions(Scope)).Map(place => moved * place))
                    : new BoundingBox(moved * Point3d.Origin, moved * Point3d.Origin)).IfFail(BoundingBox.Empty)));

    private Fin<Transform> Placed(WidgetPart part, ScalarScope scope, RhinoViewport viewport, double dpi)
        => part.Placed(scope).Bind(Fin<Transform> (Transform model) => (part.Frame, Origin: model * Point3d.Origin) switch {
            (PartFrame.Model, _) => model,
            (PartFrame.Sized or PartFrame.Facing, var origin) when (!viewport.IsPerspectiveProjection || (origin - viewport.CameraLocation) * viewport.CameraDirection > 0d)
                && viewport.GetWorldToScreenScale(origin, out double pixels) && pixels > 0d
                => (part.Frame is PartFrame.Facing ? Transform.PlaneToPlane(Plane.WorldXY, new Plane(origin, viewport.CameraX, viewport.CameraY)) : model)
                    * Transform.Scale(Point3d.Origin, Scale * dpi / pixels),
            (PartFrame.Sized or PartFrame.Facing, _) => Fault.Of(RhinoReason.Unavailable, viewport.Id),
        });

    internal Unit Paint(DisplayPipeline pipeline)
        => !Presence.Visible || (FrameStage.Completes(pipeline) && !Shown.Output) ? unit
            : Painted(pipeline, Scope with {
                PointSize = pipeline.DisplayPipelineAttributes.PointRadius,
                Viewport = at => new Point2d((float)at.X * pipeline.Viewport.Size.Width / pipeline.DpiScale, (float)at.Y * pipeline.Viewport.Size.Height / pipeline.DpiScale),
                Projected = (part, axis) => Origin(part).Map(place => pipeline.Viewport.WorldToClient(place)[axis] / pipeline.DpiScale).IfFail(double.NaN),
                Proximity = part => Distance(pipeline, part, Point3d.Origin),
                ProximityAt = (part, at) => Distance(pipeline, part, at),
                PointAt = part => Origin(part).Map(place => (pipeline.Viewport.GetWorldToScreenScale(place, out double pixels), pixels) switch {
                    (true, > 0d) => pipeline.DpiScale / pixels,
                    _ => 0d,
                }).IfFail(0d),
                Seen = part => Origin(part).Map(place => Sighted(pipeline, place) ? 1d : 0d).IfFail(1d),
                Taken = (first, second) => Fits(pipeline, first) || !Fits(pipeline, second) ? 0d : 1d,
            });

    private double Distance(DisplayPipeline pipeline, WidgetPart part, Point3d at)
        => (from moved in Placed(part, Scope, pipeline.Viewport, pipeline.DpiScale).ToOption()
            from pointer in pointer.Value.Filter(point => point.Viewport == pipeline.Viewport.Id)
            select pipeline.Viewport.WorldToClient(moved * at).DistanceTo(pointer.Client) / pipeline.DpiScale).IfNone(double.MaxValue);

    private Fin<Point3d> Origin(WidgetPart part) => part.Placed(Scope).Map(static moved => moved * Point3d.Origin);

    private bool Fits(DisplayPipeline pipeline, WidgetPart part) => Origin(part).Map(pipeline.IsVisible).IfFail(static _ => false);

    private static unsafe bool Sighted(DisplayPipeline pipeline, Point3d place)
        => Native.Available
            ? Native.Value<bool>(place, seen => HostNative.rhino_depth_seen((void*)Rhino.Runtime.Interop.NativeNonConstPointer(pipeline), place, seen), pipeline)
                .IfFail(_ => pipeline.IsVisible(place))
            : pipeline.IsVisible(place);

    private Unit Painted(DisplayPipeline pipeline, ScalarScope scope)
        => PartsIn(pipeline.Viewport.Id).Map(part => (Part: part, Style: Styles.For(part)))
            .Filter(row => row.Part.Shown.ForAll(shown => shown.Value(scope) > 0d) && Revealed(row.Part, row.Style, scope))
            .Iter(row => Placed(row.Part, scope, pipeline.Viewport, pipeline.DpiScale).Iter(moved => {
                WidgetStyle style = Stated(row.Part, row.Style, scope);
                Color stroke = Colored(style.Stroke, scope).IfNone(Color.Black);
                int width = (int)double.Max(1d, style.Width.Map(held => held.Value(scope)).IfNone(1d) * style.WidthFactor.IfNone(1d) * pipeline.DpiScale * Scale);
                row.Part.Primitives.Iter(primitive => Drawn(pipeline, moved, primitive, style, stroke, width, scope));
            }));

    private bool Revealed(WidgetPart part, WidgetStyle style, ScalarScope scope)
        => style.Reveal.ForAll(reveal => reveal.Lowered switch {
            rhino_reveal.always => true,
            rhino_reveal.engaged => scope.In(part, WidgetStyleState.Hover) || scope.In(part, WidgetStyleState.Pressed),
            rhino_reveal.held => scope.In(part, WidgetStyleState.Pressed),
            rhino_reveal.near => scope.In(part, WidgetStyleState.Hover) || scope.In(part, WidgetStyleState.Pressed) || scope.Proximity(part) < reveal.Approach.T1,
        });

    private WidgetStyle Stated(WidgetPart part, WidgetStyle style, ScalarScope scope) {
        WidgetStyle stated = toSeq(WidgetStyleState.Items).Filter(state => scope.In(part, state))
            .Fold(style with { States = [] }, (held, state) => held.Combine(style.States.Find(state).IfNone(WidgetStyle.Empty)));
        return stated with {
            Fill = Shifted(stated.Fill, style.Fill),
            Stroke = Shifted(stated.Stroke, style.Stroke),
            Ink = Shifted(stated.Ink, style.Ink),
            Halo = Shifted(stated.Halo, style.Halo),
        };

        Option<WidgetPaint> Shifted(Option<WidgetPaint> paint, Option<WidgetPaint> beneath)
            => paint.Bind(held => held is WidgetPaint.Shifted ? Sampled(held, scope, beneath).Map(static color => (WidgetPaint)color) : Some(held));
    }

    private Option<Color> Colored(Option<WidgetPaint> paint, ScalarScope scope)
        => paint.Bind(held => Sampled(held, scope)).Map(RhinoTheme.ToColor);

    private Option<Unicolour> Sampled(WidgetPaint paint, ScalarScope scope, Option<WidgetPaint> beneath = default)
        => paint.Sampled(scope, binding => palette(RhinoTheme.ViewportBackground).Bind(ground => RhinoTheme.Resolved(binding, palette, ground, 0d)), beneath);

    private Unit Drawn(DisplayPipeline pipeline, Transform moved, Primitive primitive, WidgetStyle style, Color stroke, int width, ScalarScope scope)
        => primitive switch {
            Primitive.Geometry { Value: Rhino.Geometry.Point point } => Mark(pipeline, moved * point.Location, style, stroke, scope),
            Primitive.Grip grip => Mark(pipeline, moved * grip.At.Value(scope), style, stroke, scope, Some(grip)),
            Primitive.Path { Through: [var at] } => Mark(pipeline, moved * at.Value(scope), style, stroke, scope),
            Primitive.Ruler ruler => Ruled(pipeline, moved, ruler, style, stroke, width, scope),
            Primitive.Label { Places: [var place, ..] } label => Lettered(pipeline, label.Readout.Written(Format, scope),
                moved * label.At.Value(scope), place.Offset, place.Horizontal, place.Vertical, style, stroke, scope),
            Primitive.Label => unit,
            Primitive.Image image => Imaged(pipeline, pipeline.ModelTransform * moved * image.At.Value(scope), image, scope),
            Primitive.Built or Primitive.Painting or Primitive.Burst or Primitive.Field or Primitive.Inset or CameraPicture => unit,
            Primitive.Geometry { Display: rhino_geometry_display.faces } geometry => Colored(style.Fill, scope)
                .Filter(static color => color.A > 0).Iter(color => DrawFaces(pipeline, moved, geometry, color, style, scope)),
            Primitive.Geometry { Display: rhino_geometry_display.silhouette } => unit,
            Primitive.Geometry { Value: Curve curve } => Modeled(pipeline, moved, display => Stroke(display, curve, style, stroke, width)),
            Primitive.Geometry { Value: Brep brep } => Modeled(pipeline, moved, display => fun(() => display.DrawBrepWires(brep, stroke))()),
            Primitive.Geometry { Value: Mesh mesh } => Modeled(pipeline, moved, display => fun(() => display.DrawMeshWires(mesh, stroke))()),
            Primitive.Geometry { Value: SubD subd } => Modeled(pipeline, moved, display => fun(() => display.DrawSubDWires(subd, stroke, width))()),
            Primitive.Geometry { Value: Extrusion extrusion } => Modeled(pipeline, moved, display => fun(() => display.DrawExtrusionWires(extrusion, stroke, width))()),
            Primitive.Geometry { Value: Surface surface } => Modeled(pipeline, moved, display => fun(() => display.DrawSurface(surface, stroke, width))()),
            Primitive.Geometry { Value: PointCloud cloud } => Modeled(pipeline, moved,
                display => fun(() => display.DrawPointCloud(cloud, (float)style.Extent.Map(extent => extent.Value(scope)).IfNone(width), stroke))()),
            Primitive.Geometry { Value: Hatch hatch } => Modeled(pipeline, moved, display => fun(() => display.DrawHatch(hatch, Colored(style.Fill, scope).IfNone(stroke), stroke))()),
            Primitive.Geometry { Value: TextDot dot } => Modeled(pipeline, moved, display => fun(() => display.DrawDot(dot,
                Colored(style.Fill, scope).IfNone(stroke), Colored(style.Ink, scope).IfNone(Color.White), stroke))()),
            Primitive.Geometry { Value: AnnotationBase annotation } => Modeled(pipeline, moved, display => fun(() => display.DrawAnnotation(annotation, stroke))()),
            Primitive.Geometry { Value: Light light } => Modeled(pipeline, moved, display => fun(() => display.DrawLight(light, stroke))()),
            Primitive.Geometry { Value: InstanceReferenceGeometry placed } => Modeled(pipeline, moved * placed.Xform,
                display => Optional(_document.InstanceDefinitions.FindId(placed.ParentIdefId)).Iter(display.DrawInstanceDefinition)),
            Primitive.Geometry => unit,
            Primitive.Object { Id: var id } => Modeled(pipeline, moved, display => Optional(_document.Objects.FindId(id)).Iter(display.DrawObject)),
            Primitive.Shape shape => Modeled(pipeline, moved * shape.Unit, display => Shaped(display, shape.Form, shape.Sweep, stroke, width)),
            Primitive.Path { ScreenRectangle: true } plate => Plated(pipeline, moved, plate, style, scope),
            Primitive.Path path => Modeled(pipeline, moved, display => Pathed(display, path, path.Through.Map(place => place.Value(scope)).Strict(), style, stroke, width)),
            Primitive.Sector sector => Modeled(pipeline, moved, display => {
                using ArcCurve arc = new(sector.Swept(scope));
                return Stroke(display, arc, style, stroke, width);
            }),
            Primitive.Samples { Values: var values, Across: var across, Along: var along } => Modeled(pipeline, moved,
                display => Stroke(display, values.Map((value, index) => new Point3d(
                    across.From.Value(scope) + (across.To.Value(scope) - across.From.Value(scope)) * index / double.Max(1d, values.Count - 1d),
                    along.From.Value(scope) + (along.To.Value(scope) - along.From.Value(scope)) * value, 0d)), style, stroke, width)),
        };

    private static Unit DrawFaces(DisplayPipeline pipeline, Transform moved, Primitive.Geometry shape, Color color, WidgetStyle style, ScalarScope scope) {
        double opacity = color.A / (double)byte.MaxValue * double.Clamp(style.Opacity.Map(held => held.Value(scope)).IfNone(1d), 0d, 1d);
        bool tested = !style.Depth.Exists(static depth => depth == WidgetDepth.Overlay);
        using Rhino.DocObjects.Material material = new() {
            DiffuseColor = shape.Texture.IsSome ? Color.White : Color.FromArgb(color.R, color.G, color.B),
            Transparency = 1d - opacity,
            Shine = shape.Material.Map(static finish => (float)finish.Gloss * Rhino.DocObjects.Material.MaxShine).IfNone(0d),
            DisableLighting = shape.Material.Match(Some: static finish => !finish.Lit, None: () => shape.Texture.IsSome),
        };
        _ = shape.Texture.Exists(material.SetBitmapTexture);
        using DisplayMaterial display = new(material);
        using Brep? converted = shape.Value switch {
            Extrusion extrusion => extrusion.ToBrep(splitKinkyFaces: true),
            Surface surface => surface.ToBrep(),
            _ => null,
        };
        return DrawState.Within([new DrawState.Testing(tested), new DrawState.Writing(tested && opacity >= 1d), new DrawState.Model(moved)], active => shape.Value switch {
            Mesh mesh => fun(() => active.DrawMeshShaded(mesh, display))(),
            SubD subd => fun(() => active.DrawSubDShaded(subd, display))(),
            Brep brep => fun(() => active.DrawBrepShaded(brep, display))(),
            _ when converted is not null => fun(() => active.DrawBrepShaded(converted, display))(),
            _ => unit,
        })(pipeline).ThrowIfFail();
    }

    private static Unit Modeled(DisplayPipeline pipeline, Transform model, Func<DisplayPipeline, Fin<Unit>> draw) => DrawState.Within([new DrawState.Model(model)], draw)(pipeline).ThrowIfFail();

    private Unit Plated(DisplayPipeline pipeline, Transform moved, Primitive.Path plate, WidgetStyle style, ScalarScope scope) {
        Transform placed = pipeline.ModelTransform * moved;
        Seq<Point2d> through = plate.Through.Map(point => pipeline.Viewport.WorldToClient(placed * point.Value(scope))).Strict();
        Point2d low = new(through.Min(static point => point.X), through.Min(static point => point.Y));
        Point2d high = new(through.Max(static point => point.X), through.Max(static point => point.Y));
        Corners corners = style.Corners.IfNone(default(Corners));
        float dpi = pipeline.DpiScale;
        float width = (float)(style.Width.Map(value => value.Value(scope)).IfNone(0d) * style.WidthFactor.IfNone(1d) * dpi);
        return fun(() => pipeline.DrawRoundedRectangle(new PointF((float)(low.X + high.X) / 2f, (float)(low.Y + high.Y) / 2f), (float)(high.X - low.X), (float)(high.Y - low.Y),
            corners.TopLeft * dpi, corners.TopRight * dpi, corners.BottomRight * dpi, corners.BottomLeft * dpi, Colored(style.Stroke, scope).IfNone(Color.Transparent), width,
            Colored(style.Fill, scope).IfNone(Color.Transparent)))();
    }

    private Unit Mark(DisplayPipeline pipeline, Point3d at, WidgetStyle style, Color stroke, ScalarScope scope, Option<Primitive.Grip> grip = default)
        => fun(() => pipeline.DrawPoint(
            at,
            (grip.Bind(static spec => spec.Point) | style.Point).IfNone(PointStyle.RoundControlPoint),
            stroke,
            Colored(style.Fill, scope).IfNone(grip.IsSome ? Color.White : Color.Transparent),
            (grip.Bind(static spec => spec.Radius).Map(static radius => 2d * radius) | style.Extent.Map(held => held.Value(scope))).Map(static extent => (float)extent).IfNone(3f),
            grip.Match(Some: static spec => spec.Stroke.IfNone(1f), None: () => (float)style.Width.Map(held => held.Value(scope)).IfNone(1d)),
            grip.IsSome ? 0f : (float)style.Inner.Map(held => held.Value(scope)).IfNone(0d),
            (grip.Filter(static spec => spec.Rotation is not 0d).Map(static spec => (float)spec.Rotation) | style.PointRotation).IfNone(0f),
            diameterIsInPixels: true,
            autoScaleForDpi: true))()
            .Return(grip.Bind(static spec => spec.Direction).Iter(mark => pipeline.DrawArrow(new Line(at, mark.Along * mark.Length.IfNone(1f)), stroke)))
            .Return(grip.Bind(static spec => spec.Dot).Iter(text => pipeline.DrawDot(at, text, stroke, Colored(style.Ink, scope).IfNone(Color.White))));

    private static Unit Pathed(DisplayPipeline pipeline, Primitive.Path path, Seq<Point3d> through, WidgetStyle style, Color stroke, int width) {
        using Curve? curve = path.CurveThrough(through);
        return curve switch {
            null when through is [var point] => fun(() => pipeline.DrawPoint(point, stroke))(),
            null => unit,
            var held => Stroke(pipeline, held, style, stroke, width).Return(held.IsClosed ? unit
                : Arrowed(pipeline, path.Start, through.Tail.Head, through.Head, stroke)
                    .Return(Arrowed(pipeline, path.End, through.Init.Last, through.Last, stroke))),
        };
    }

    private static Unit Stroke(DisplayPipeline pipeline, Seq<Point3d> points, WidgetStyle style, Color stroke, int width) {
        using PolylineCurve curve = new(points);
        return Stroke(pipeline, curve, style, stroke, width);
    }

    private static Unit Stroke(DisplayPipeline pipeline, Curve curve, WidgetStyle style, Color stroke, int width) {
        Unit Draw(DisplayPipeline display, Color color, Option<DashPattern> pattern)
            => pattern.Filter(static dash => !dash.Lengths.IsEmpty).Match(Some: dash => {
                DisplayPen pen = new() { Color = color, Thickness = width, PatternScale = display.DpiScale, PatternAutoscale = false };
                pen.SetPattern(dash.Cycle.Map(static length => (float)length));
                display.DrawCurve(curve, pen);
                return unit;
            }, None: () => fun(() => display.DrawCurve(curve, color, width))());

        return style.OccludedOpacity.IfNone(style.Depth.Exists(static depth => depth == WidgetDepth.XRay) ? 0.30d : 0d) switch {
            > 0d and var opacity => DrawState.Within([new DrawState.Testing(false), new DrawState.Writing(false)], display =>
                Draw(display, Color.FromArgb((int)double.Clamp(stroke.A * opacity, 0d, byte.MaxValue), stroke), style.OccludedDash))(pipeline).ThrowIfFail()
                .Return(Draw(pipeline, stroke, style.Dash)),
            _ => Draw(pipeline, stroke, style.Dash),
        };
    }

    private static Seq<Point3d> Closed(Seq<Point3d> through, bool closed) => closed ? through + through.Head.ToSeq() : through;

    private static Unit Arrowed(DisplayPipeline pipeline, DimensionStyle.ArrowType arrow, Option<Point3d> tail, Option<Point3d> tip, Color stroke)
        => arrow switch {
            DimensionStyle.ArrowType.None => unit,
            _ => tail.Bind(start => tip.Map(end => fun(() => pipeline.DrawArrow(new Line(start, end), stroke))())).IfNone(unit),
        };

    private static Unit Shaped(DisplayPipeline pipeline, WidgetShape form, Option<Sweep> sweep, Color stroke, int width)
        => (form switch {
            WidgetShape.Box => fun(() => pipeline.DrawBox(s_unit, stroke, width))(),
            WidgetShape.Plane { Forward: var forward, Backward: var backward } => fun(() => pipeline.DrawPolyline(
                    Seq(new Point3d(-1d, -1d, 0d), new Point3d(1d, -1d, 0d), new Point3d(1d, 1d, 0d), new Point3d(-1d, 1d, 0d), new Point3d(-1d, -1d, 0d)), stroke, width))()
                .Return(forward ? fun(() => pipeline.DrawArrow(new Line(Point3d.Origin, Vector3d.ZAxis), stroke))() : unit)
                .Return(backward ? fun(() => pipeline.DrawArrow(new Line(Point3d.Origin, -Vector3d.ZAxis), stroke))() : unit),
            WidgetShape.Ellipsoid => fun(() => pipeline.DrawSphere(new Sphere(Point3d.Origin, 1d), stroke, width))(),
            WidgetShape.Cylinder => fun(() => pipeline.DrawCylinder(new Cylinder(new Circle(new Plane(new Point3d(0d, 0d, -1d), Vector3d.ZAxis), 1d), 2d), stroke, width))(),
        })
            .Return(sweep.Map(held => Swept(pipeline, held, stroke, width)).IfNone(unit));

    private static Unit Swept(DisplayPipeline pipeline, Sweep sweep, Color stroke, int width)
        => toSeq(Range(0, sweep.Latitudes)).Iter(index => pipeline.DrawPolyline(
                Shares(Samples).Map(share => Spherical(sweep.Horizontal.ParameterAt(share), sweep.Vertical.ParameterAt(Shares(sweep.Latitudes)[index]))),
                stroke, sweep.LatitudeHighlight.Exists(held => held == index) ? 2 * width : width))
            .Return(toSeq(Range(0, sweep.Longitudes)).Iter(index => pipeline.DrawPolyline(
                Shares(Samples).Map(share => Spherical(sweep.Horizontal.ParameterAt(Shares(sweep.Longitudes)[index]), sweep.Vertical.ParameterAt(share))),
                stroke, sweep.LongitudeHighlight.Exists(held => held == index) ? 2 * width : width)));

    private static Seq<double> Shares(int count) => toSeq(Range(0, count)).Map(index => count > 1 ? index / (count - 1d) : 0.5d).Strict();

    private static Point3d Spherical(double longitude, double latitude) => new(double.Cos(latitude) * double.Cos(longitude), double.Cos(latitude) * double.Sin(longitude), double.Sin(latitude));

    // --- [RULERS]

    private Unit Ruled(DisplayPipeline pipeline, Transform moved, Primitive.Ruler ruler, WidgetStyle style, Color stroke, int width, ScalarScope scope)
        => ruler.Drawn.Map(drawn => (From: drawn.From.Value(scope), To: drawn.To.Value(scope)))
            .IfNone(() => (From: ruler.Rail.From.Value(scope), To: ruler.Rail.To.Value(scope))) switch {
                var (start, end) when double.IsFinite(start) && double.IsFinite(end) => ruler.Rail.OnCurve(scope, curve => Shares(Samples)
                    .Map(share => ruler.Rail.Located(scope, curve, double.Lerp(start, end, share)).Map(frame => moved * frame.Origin))
                    .Traverse(static at => at).As()
                    .Map(rail => Stroke(pipeline, rail, style, stroke, width).Return(Ticked(pipeline, moved, ruler, style, stroke, (start, end), rail, curve, scope))))
                    .IfFail(unit),
                _ => unit,
            };

    private Unit Ticked(DisplayPipeline pipeline, Transform moved, Primitive.Ruler ruler,
        WidgetStyle style, Color stroke, (double From, double To) span, Seq<Point3d> rail, Curve curve, ScalarScope scope) {
        bool scaled = pipeline.Viewport.GetWorldToScreenScale(rail[rail.Count / 2], out double pixels) && pixels > 0d;
        double perValue = double.Abs(span.To - span.From) switch {
            > 0d and var values => rail.Zip(rail.Tail, static (first, second) => first.DistanceTo(second)).Sum(static step => step) / values * pixels,
            _ => double.PositiveInfinity,
        };
        return scaled
            ? Graduated(ruler, perValue, ruler.TickSpacing * pipeline.DpiScale)
                .Map(ticks => Marked(pipeline, moved, ruler, ticks, Graduated(ruler, perValue, ruler.Spacing * pipeline.DpiScale), span, pipeline.DpiScale / pixels,
                    style, stroke, curve, scope))
                .IfNone(unit)
            : unit;
    }

    private static Option<Graduation> Graduated(Primitive.Ruler ruler, double pixelsPerValue, double spacing) => ruler.Graduations.Find(held => held.Step * pixelsPerValue >= spacing);

    private static bool Carries(Graduation graduation, double value, ScalarScope scope)
        => graduation.Marks.IsEmpty
            ? double.Abs(Math.IEEERemainder(value, graduation.Step)) <= graduation.Step * 1e-9
            : graduation.Marks.Exists(mark => double.Abs(mark.Value(scope) - value) <= double.Max(double.Abs(value), 1d) * 1e-9);

    private Unit Marked(
        DisplayPipeline pipeline, Transform moved, Primitive.Ruler ruler, Graduation graduation, Option<Graduation> labels,
            (double From, double To) span, double perPoint, WidgetStyle style, Color stroke, Curve curve, ScalarScope scope)
        => (graduation.Marks.IsEmpty ? Stepped(graduation.Step, span) : graduation.Marks.Map(mark => mark.Value(scope)))
            .Map(value => (Value: value, Major: labels.Exists(label => Carries(label, value, scope))))
            .Iter(mark => ignore(ruler.Rail.Located(scope, curve, mark.Value).Map(frame => (At: moved * frame.Origin, Across: Across(pipeline, moved, frame))).Map(tick =>
                Sided(ruler.Side).Iter(side => fun(() => pipeline.DrawLine(tick.At, tick.At + tick.Across * side * (mark.Major ? ruler.Major : ruler.Minor) * perPoint, stroke))())
                    .Return(mark.Major && ruler.Labeled
                        ? Lettered(pipeline, new Readout(new ReadoutRun.Value(mark.Value, labels.Map(static label => label.Format).IfNone(graduation.Format))).Written(
                            Format, scope), tick.At + tick.Across * Sided(ruler.Side).Head.IfNone(1d) * (ruler.Major + style.Gap.IfNone(4d)) * perPoint,
                            Vector2d.Zero, TextHorizontalAlignment.Center, TextVerticalAlignment.Middle, style, stroke, scope)
                        : unit)).IfFail(unit)));

    private static Seq<double> Stepped(double step, (double From, double To) span)
        => (step, First: double.Ceiling(double.Min(span.From, span.To) / step), Last: double.Floor(double.Max(span.From, span.To) / step)) switch {
            ( > 0d and < double.PositiveInfinity, >= long.MinValue and < long.MaxValue and var first, >= long.MinValue and < long.MaxValue and var last)
                when first <= last => toSeq(Enumerable.Sequence((long)first, (long)last, 1L)).Map(index => index * step),
            _ => [],
        };

    private static Seq<double> Sided(RulerSide side) => Seq((rhino_ruler_flags.left, 1d), (rhino_ruler_flags.right, -1d)).Filter(row => side.Flags.HasFlag(row.Item1)).Map(static row => row.Item2);

    private static Vector3d Across(DisplayPipeline pipeline, Transform moved, Plane frame)
        => Vector3d.CrossProduct(pipeline.Viewport.CameraDirection, moved * frame.XAxis) switch {
            { Length: > 0d } across => across / across.Length,
            _ => Vector3d.Zero,
        };

    // --- [TEXT]

    private Unit Lettered(DisplayPipeline pipeline, string text, Point3d at, Vector2d offset,
        TextHorizontalAlignment horizontal, TextVerticalAlignment vertical, WidgetStyle style, Color stroke, ScalarScope scope)
        => fun(() => pipeline.Draw2dText(
            style.Uppercase.IfNone(noneValue: false) ? text.ToUpper(Format.Culture) : text,
            Colored(style.Ink, scope).IfNone(stroke),
            pipeline.Viewport.WorldToClient(pipeline.ModelTransform * at) + offset * pipeline.DpiScale,
            horizontal,
            vertical,
            (float)(style.FontSize.Map(held => held.Value(scope)).IfNone(12d) * pipeline.DpiScale),
            style.Face.IfNone(AppearanceSettings.DefaultFontFaceName),
            bold: style.Weight.Exists(static weight => weight >= Rhino.DocObjects.Font.FontWeight.Bold),
            italic: style.Slant.Exists(static slant => slant is Rhino.DocObjects.Font.FontStyle.Italic or Rhino.DocObjects.Font.FontStyle.Oblique),
            underline: false,
            strikethrough: false,
            applyKerning: true))();

    // --- [IMAGES]

    private Unit Imaged(DisplayPipeline pipeline, Point3d at, Primitive.Image image, ScalarScope scope)
        => (image.Of, pipeline.Viewport.WorldToClient(at), (int)(image.Width.Value(scope) * pipeline.DpiScale), (int)(image.Height.Value(scope) * pipeline.DpiScale)) switch {
            (DisplayImage.Path { Outline: var outline, Stroke: var pen }, var corner, _, _) => outline.Figures.Iter(figure => pipeline.Draw2dPolyline(
                [.. (Seq(figure.Start) + figure.Segments.Bind(static segment => segment.Points))
                    .Map(point => new Point2f(corner.X + point.X * pipeline.DpiScale, corner.Y + point.Y * pipeline.DpiScale))],
                pen.IfNone(static () => new DisplayPen()), figure.Closed)),
            (DisplayImage.Svg or DisplayImage.Pixels, var corner, > 0 and var wide, > 0 and var high) => bitmap(image.Of)
                .Map(ready => fun(() => pipeline.DrawBitmap(ready, (int)corner.X, (int)corner.Y, wide, high))()).IfNone(unit),
            (DisplayImage.Svg or DisplayImage.Pixels, _, _, _) => unit,
        };

}
