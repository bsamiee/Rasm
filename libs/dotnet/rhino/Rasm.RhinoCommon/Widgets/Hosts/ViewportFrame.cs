using System.Drawing;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets.Details;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using Rasm.Typography;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Input.Custom;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Widgets.Hosts;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class ViewportFrame(RhinoDoc document, Widget widget, WidgetPresence presence, Func<ThemeKey, Fin<Unicolour>> palette,
    ScalarScope scope, Atom<Option<(Guid Viewport, Point2d Client)>> pointer, Func<Guid, WidgetPart, WidgetStyleState, bool> stated,
    Option<SolvedTheme> theme, FontCollection fonts,
    Func<Paintings.Asset, DisplayPipeline, Rectangle, Unit> present, object request) {
    private readonly record struct Placement(WidgetPart Part, WidgetAppearance Appearance, Option<WidgetAppearance> Focused, double Reveal, Transform Model);

    private static readonly BoundingBox s_unit = new(-1d, -1d, -1d, 1d, 1d, 1d);
    private const int Samples = 64;
    private readonly RhinoDoc _document = document;
    private readonly Atom<HashMap<(Guid Viewport, DrawFrameStages Stage), (ViewportScreen Screen, float Dpi, Seq<CameraAperture> Apertures)>> _apertures =
        Atom(HashMap<(Guid, DrawFrameStages), (ViewportScreen, float, Seq<CameraAperture>)>());
    private readonly ILookup<object, WidgetPart> _sites = widget.Parts.Bind(static part => part.Group.ToSeq().Add(part))
        .DistinctBy(static part => (part.Identity, DisplayIdentity.Site.Of(part)))
        .ToLookup(static part => part.Identity, System.Collections.Generic.ReferenceEqualityComparer.Instance);

    internal Widget Shown { get; } = widget;
    internal WidgetPresence Presence { get; } = presence;
    internal object Request { get; } = request;

    private ScalarScope Scope { get; } = scope;

    private Fin<Tolerances> Tolerance(RhinoViewport viewport)
        => Viewports.SpaceIn(Some(viewport)).Read(viewport.ParentView?.Document ?? _document).Map(static units => units.Tolerances);

    private Seq<WidgetPart> PartsIn(Guid viewport) => Shown.Parts.Filter(part => part.Viewport.ForAll(viewport.Equals));

    // --- [PLACEMENT]

    internal bool Live(WidgetPart part)
        => Presence is { Visible: true, Enabled: true } && part.Enabled && part.Group.ForAll(static group => group.Enabled)
            && part.Input.Held.ForAll(static bound => bound.Settable)
            && (part is { Input: not PartInput.Passive } or { Click.IsSome: true } or { Secondary.IsSome: true });

    internal bool Accepts(RhinoViewport viewport, Func<WidgetPart, bool> accepts)
        => viewport.ParentView?.DisplayPipeline is { DpiScale: > 0f } pipeline
            && Placed(viewport, pipeline.DpiScale, In(viewport, pipeline.DpiScale, Pointing(viewport),
                pipeline.DisplayPipelineAttributes.PointRadius, pipeline), part => Live(part) && accepts(part)).Take(2).Strict() is [_];

    private ScalarScope In(RhinoViewport viewport, double dpi, Option<Point2d> contact, double pointSize, DisplayPipeline? pipeline, bool complete = false) {
        Option<ViewportScreen> screen = Viewports.Screen(viewport);
        Size size = viewport.Size;
        Option<Point2d> Client(Point3d place) => screen.Bind(projection => projection.Project(place));
        double Distance(WidgetPart part, Point3d at)
            => (from pointing in contact
                from model in Placed(part, Scope, viewport, dpi).ToOption()
                from place in Client(model * at)
                select place.DistanceTo(pointing) / dpi).IfNone(double.MaxValue);
        bool Fits(WidgetPart part) => Origin(part).Exists(viewport.IsVisible);
        return Scope with {
            PointSize = pointSize,
            In = (part, state) => (!complete || state == WidgetStyleState.Disabled || state == WidgetStyleState.Selected) && stated(viewport.Id, part, state),
            Viewport = at => new Point2d((float)at.X * size.Width / dpi, (float)at.Y * size.Height / dpi),
            Projected = (part, axis) => Origin(part).Bind(Client).Map(place => place[axis] / dpi).IfNone(double.NaN),
            Proximity = part => Distance(part, Point3d.Origin),
            ProximityAt = Distance,
            PointAt = part => Origin(part).Map(place => viewport.GetWorldToScreenScale(place, out double pixels) && pixels is > 0d and < double.PositiveInfinity
                ? dpi / pixels : 0d).IfNone(0d),
            Seen = part => Origin(part).Map(place => Seen(viewport, pipeline, place) ? 1d : 0d).IfNone(0d),
            Taken = (first, second) => !Fits(first) && Fits(second) ? 1d : 0d,
        };
    }

    private Option<WidgetPart> Located(WidgetPart part, WidgetPart context, Guid viewport)
        => !_sites.Contains(part.Identity) ? Some(part)
            : DisplayIdentity.Site.Resolve(_sites[part.Identity], DisplayIdentity.Site.Of(part), DisplayIdentity.Site.Of(context) with { Viewport = Some(viewport) },
                DisplayIdentity.Site.Of, row => ReferenceEquals(row, context));

    private ScalarScope In(ScalarScope frame, WidgetPart part, Guid viewport) => frame with {
        Placed = (current, other, axis) => Located(other, part, viewport).Map(found => frame.Placed(current, found, axis)).IfNone(double.NaN),
        In = (other, state) => Located(other, part, viewport).Exists(found => frame.In(found, state)),
        PointAt = other => Located(other, part, viewport).Map(frame.PointAt).IfNone(0d),
        Proximity = other => Located(other, part, viewport).Map(frame.Proximity).IfNone(double.MaxValue),
        ProximityAt = (other, at) => Located(other, part, viewport).Map(found => frame.ProximityAt(found, at)).IfNone(double.MaxValue),
        Projected = (other, axis) => Located(other, part, viewport).Map(found => frame.Projected(found, axis)).IfNone(double.NaN),
        Seen = other => Located(other, part, viewport).Map(frame.Seen).IfNone(0d),
        Taken = (first, second) => Located(first, part, viewport).Bind(a => Located(second, part, viewport).Map(b => frame.Taken(a, b))).IfNone(0d),
    };

    private Seq<Placement> Placed(RhinoViewport viewport, double dpi, ScalarScope frame, Func<WidgetPart, bool>? accepts = null)
        => PartsIn(viewport.Id).Filter(part => accepts?.Invoke(part) ?? true).Choose(part => {
            ScalarScope evaluated = In(frame, part, viewport.Id);
            return Visible(part, evaluated)
                ? (from model in Placed(part, evaluated, viewport, dpi).ToOption()
                   let idle = Shown.SheetFor(part, Presence.StyleSheet).For(part)
                   let style = idle.ForState(evaluated.Resolved(part))
                   let reveal = style.Revealed(part, evaluated)
                   where reveal > 0d
                   let focused = part.Group.IsNone && evaluated.In(part, WidgetStyleState.Focused)
                       ? Some(idle.ForState(Some(WidgetStyleState.Focused)).Painted(evaluated, Resolved, dpi * Presence.EffectiveScale, Some(idle), reveal))
                       : None
                   select new Placement(part, style.Painted(evaluated, Resolved, dpi * Presence.EffectiveScale, Some(idle), reveal), focused, reveal, model))
                : None;
        });

    private static bool Visible(WidgetPart part, ScalarScope scope) => part.Shown.ForAll(shown => shown.Value(scope) > 0d);

    private BoundingBox BoundsOf(WidgetPart part, Transform model, ScalarScope scope)
        => part.Frame is PartFrame.Model ? new BoundingBox(part.Primitives.Bind(primitive => primitive switch {
            Primitive.Object { Id: var id } => Optional(_document.Objects.FindId(id)?.Geometry).Map(static value => toSeq(value.GetBoundingBox(accurate: false).GetCorners())).IfNone([]),
            Primitive.Shape shape => toSeq(s_unit.GetCorners()).Map(at => shape.Unit * at),
            Primitive.Samples samples => Points(samples, scope),
            CameraPicture picture => picture.OutlineIn(_document.ModelUnits),
            Primitive.Geometry or Primitive.Built or Primitive.Sector or Primitive.Path or Primitive.Ruler or Primitive.Label or Primitive.Field
                or Primitive.Burst or Primitive.Inset or Primitive.Painting or Primitive.Image or Primitive.Grip => primitive.Positions(scope),
        }).Map(place => model * place)) : new BoundingBox(model * Point3d.Origin, model * Point3d.Origin);

    internal BoundingBox Bounds
        => !Presence.Visible ? BoundingBox.Empty : Shown.Parts.Filter(part => Visible(part, Scope))
            .Choose(part => part.Placed(Scope).ToOption().Map(model => BoundsOf(part, model, Scope)))
            .Fold(BoundingBox.Empty, BoundingBox.Union);

    internal Option<BoundingBox> BoundsIn(RhinoViewport viewport)
        => from pipeline in Optional(viewport.ParentView?.DisplayPipeline)
           where Presence.Visible && pipeline.DpiScale > 0f
           let dpi = pipeline.DpiScale
           let evaluated = In(viewport, dpi, Pointing(viewport), pipeline.DisplayPipelineAttributes.PointRadius, pipeline: null)
           let bounds = Placed(viewport, dpi, evaluated).Map(row => BoundsOf(row.Part, row.Model, row.Appearance.Scope))
               .Filter(box => box.IsValid && viewport.IsVisible(box)).Fold(BoundingBox.Empty, BoundingBox.Union)
           where bounds.IsValid
           select bounds;

    private Option<Point2d> Pointing(RhinoViewport viewport)
        => pointer.Value.Filter(held => held.Viewport == viewport.Id).Map(static held => held.Client);

    private Option<Point3d> Origin(WidgetPart part) => part.Placed(Scope).ToOption().Map(static moved => moved * Point3d.Origin);

    private Fin<Transform> Placed(WidgetPart part, ScalarScope scope, RhinoViewport viewport, double dpi)
        => part.Placed(scope).Bind(Fin<Transform> (Transform model) => (part.Frame, Origin: model * Point3d.Origin) switch {
            (PartFrame.Model, _) => model,
            (PartFrame.Sized or PartFrame.Facing, var origin) when (!viewport.IsPerspectiveProjection || (origin - viewport.CameraLocation) * viewport.CameraDirection > 0d)
                && viewport.GetWorldToScreenScale(origin, out double pixels) && pixels is > 0d and < double.PositiveInfinity
                => (part.Frame is PartFrame.Facing ? Transform.PlaneToPlane(Plane.WorldXY, new Plane(origin, viewport.CameraX, viewport.CameraY)) : model)
                    * Transform.Scale(Point3d.Origin, Presence.EffectiveScale * dpi / pixels),
            (PartFrame.Sized or PartFrame.Facing, _) => Fault.Of(RhinoReason.Unavailable, viewport.Id),
        });

    // --- [PICKING]

    internal readonly record struct Contact(WidgetPart Part, Point3d Anchor, Option<Point3d> Surface, Option<Point3d> Image, ScalarScope Scope);

    internal IO<Unit> Published(DisplayPipeline pipeline, DrawFrameStages stage, Seq<CameraAperture> apertures)
        => IO.lift(() => Optional(pipeline.Viewport).Filter(_ => !pipeline.IsCapturing)).Bind(port => port.Traverse(viewport => {
            Seq<CameraAperture> editable = apertures.Filter(Paintings.CanEdit).Strict();
            return _apertures.SwapIO(held => Viewports.Screen(viewport).Filter(_ => !editable.IsEmpty)
                .Match(screen => held.AddOrUpdate((viewport.Id, stage), (screen, pipeline.DpiScale, editable)),
                    () => held.Remove((viewport.Id, stage))));
        }).As()).Map(unit);

    internal Option<Contact> Hit(RhinoViewport viewport, Point2d at, double dpi, bool observe, bool capture = false, Func<WidgetPart, bool>? accepts = null) {
        DisplayPipeline? pipeline = viewport.ParentView?.DisplayPipeline;
        ScalarScope evaluated = In(viewport, dpi, Some(at), pipeline?.DisplayPipelineAttributes.PointRadius ?? Scope.PointSize, pipeline);
        return Presence.Visible && dpi is > 0d and < double.PositiveInfinity
            ? (from screen in Viewports.Screen(viewport)
               where Contains(viewport, screen, at)
               from sight in Viewports.Sight(viewport, Viewports.ToParent(screen.Port, at))
               from nearest in Nearest(screen, sight)
               select new Contact(nearest.Part, nearest.Anchor, nearest.Surface, nearest.Image,
                   capture ? Captured(viewport, screen, at, evaluated, dpi, nearest.Part) : Scope))
            : None;

        Option<(WidgetPart Part, Point3d Anchor, double Distance, double Depth, Option<Point3d> Surface, Option<Point3d> Image, bool Background)>
            Nearest(ViewportScreen screen, Line sight) {
            using PickContext pick = new() { View = viewport.ParentView, PickStyle = PickStyle.CrossingPick, PickLine = sight };
            return toSeq(Placed(viewport, dpi, evaluated, part => (accepts?.Invoke(part) ?? true)
                    && (Live(part) || (observe && part is { Input: not PartInput.Passive } or { Click.IsSome: true } or { Secondary.IsSome: true }
                        or { Step.IsSome: true } or { Scroll.IsSome: true } or { Tooltip.IsSome: true } or { Fields.IsEmpty: false })))
                .Choose(row => Pick(row, viewport, screen, at, dpi, pick, pipeline))
                .OrderBy(row => (row.Background, !Live(row.Part), row.Part.Rank.IfNone(int.MaxValue), row.Distance, row.Depth))).Head;
        }
    }

    internal static bool Contains(RhinoViewport viewport, ViewportScreen screen, Point2d device)
        => device.X >= 0d && device.Y >= 0d && device.X < screen.Port.Width && device.Y < screen.Port.Height
            && (viewport.ParentView is not RhinoPageView page || viewport.Id == page.MainViewport.Id
                || DetailContains(page, viewport.Id, Viewports.ToParent(screen.Port, device)));

    private static bool DetailContains(RhinoPageView page, Guid viewport, Point2d parent) {
        RhinoViewport sheet = page.MainViewport;
        DetailViewObject? detail = Conversions.Rows(page.GetDetailViews()).Find(item => item.DetailGeometry.Viewport.Id == viewport).ValueUnsafe();
        using NurbsCurve? boundary = detail?.DetailGeometry.Boundary;
        return boundary is not null && page.Document is { } doc && sheet.Unproject(Viewports.ToLocal(sheet.Bounds, parent), Plane.WorldXY).Exists(point => {
            double millimeters = LengthUnit.Scale(doc.PageUnits, in LengthUnit.Millimeters);
            return boundary.Contains(Transform.Scale(Point3d.Origin, millimeters) * point, Plane.WorldXY, doc.PageAbsoluteTolerance * millimeters)
                is PointContainment.Inside or PointContainment.Coincident;
        });
    }

    internal ScalarScope Captured(RhinoViewport viewport, Point2d at, double dpi, WidgetPart part)
        => Viewports.Screen(viewport).Map(screen => Captured(viewport, screen, at, In(viewport, dpi, Some(at),
            viewport.ParentView?.DisplayPipeline?.DisplayPipelineAttributes.PointRadius ?? Scope.PointSize,
            viewport.ParentView?.DisplayPipeline), dpi, part)).IfNone(Scope);

    private ScalarScope Captured(RhinoViewport viewport, ViewportScreen screen, Point2d at, ScalarScope live, double dpi, WidgetPart part) {
        Guid id = viewport.Id;
        HashMap<(object, DisplayIdentity.Site), (Option<Transform> Model, double Units, double Seen, HashSet<WidgetStyleState> States)> placed =
            toHashMap(PartsIn(id).Add(part).Bind(static held => held.Group.ToSeq().Add(held))
                .DistinctBy(static held => (held.Identity, DisplayIdentity.Site.Of(held)))
                .Select(held => ((held.Identity, DisplayIdentity.Site.Of(held)), (Model: Placed(held, In(live, held, id), viewport, dpi).ToOption(),
                    Units: live.PointAt(held), Seen: live.Seen(held), States: toHashSet(toSeq(WidgetStyleState.Items).Filter(state => live.In(held, state)))))));
        Option<(Option<Transform> Model, double Units, double Seen, HashSet<WidgetStyleState> States)> Measured(WidgetPart target)
            => Located(target, part, id).Bind(found => placed.Find((found.Identity, DisplayIdentity.Site.Of(found))));
        Option<Point2d> Project(WidgetPart held, Point3d local)
            => Measured(held).Bind(projection => projection.Model.Bind(model => screen.Project(model * local)));
        double Distance(WidgetPart held, Point3d local) => Project(held, local).Map(point => point.DistanceTo(at) / dpi).IfNone(double.MaxValue);
        return Scope with {
            PointSize = live.PointSize,
            In = (held, state) => Measured(held).Exists(measured => measured.States.Contains(state)),
            Viewport = point => new Point2d((float)point.X * screen.Port.Width / dpi, (float)point.Y * screen.Port.Height / dpi),
            PointAt = held => Measured(held).Map(static measured => measured.Units).IfNone(0d),
            Proximity = held => Distance(held, Point3d.Origin),
            ProximityAt = Distance,
            Projected = (held, axis) => Project(held, Point3d.Origin).Map(point => point[axis] / dpi).IfNone(double.NaN),
            Seen = held => Measured(held).Map(static measured => measured.Seen).IfNone(0d),
            Taken = (first, second) => Measured(first).Exists(static initial => initial.Seen is 0d)
                && Measured(second).Exists(static next => next.Seen > 0d) ? 1d : 0d,
        };
    }

    private Option<(WidgetPart Part, Point3d Anchor, double Distance, double Depth, Option<Point3d> Surface, Option<Point3d> Image, bool Background)> Pick(
        Placement row, RhinoViewport viewport, ViewportScreen screen, Point2d pointer, double dpi, PickContext pick, DisplayPipeline? pipeline) {
        (WidgetPart part, WidgetAppearance appearance, Option<WidgetAppearance> focused, _, Transform model) = row;
        WidgetStyle style = appearance.Style;
        ScalarScope evaluated = appearance.Scope;
        Point3d anchor = part.Anchor(evaluated, model);
        double tolerance = Tolerance(viewport).Map(static units => units.Absolute).IfFail(_document.ModelAbsoluteTolerance);
        double radius = style.PickboxRadius.Map(radius => radius * Presence.EffectiveScale).IfNone(ModelAidSettings.MousePickboxRadius) * dpi;
        float strokeWidth = float.Max(appearance.Width, focused.Map(static look => look.Width).IfNone(0f));
        double aperture = double.Max(radius + strokeWidth / 2d, 1d);
        Point2d parent = Viewports.ToParent(screen.Port, pointer);
        Rectangle pickBox = Rectangle.Intersect(screen.Port, Rectangle.FromLTRB(
            int.CreateSaturating(double.Floor(parent.X - aperture)), int.CreateSaturating(double.Floor(parent.Y - aperture)),
            int.CreateSaturating(double.Ceiling(parent.X + aperture)), int.CreateSaturating(double.Ceiling(parent.Y + aperture))));
        _ = part.Primitives.Exists(static primitive => primitive is Primitive.Path or Primitive.Sector or Primitive.Geometry or Primitive.Grip { Direction.IsSome: true })
            ? fun(() => {
                pick.SetPickTransform(viewport.GetPickTransform(pickBox));
                pick.UpdateClippingPlanes();
            })() : unit;

        bool Admitted(Point3d point, Primitive primitive)
            => Layer(row, primitive) == DrawFrameStages.DrawOverlay || appearance.Underlay.IsSome
                ? viewport.IsVisible(point) : Seen(viewport, pipeline, point);

        double Distance(Point3d point, Primitive primitive)
            => screen.Project(point).Filter(_ => Admitted(point, primitive)).Map(at => at.DistanceTo(pointer)).IfNone(double.PositiveInfinity);

        double Along(Curve curve, Transform placement, Primitive primitive) {
            using NurbsCurve? outline = curve.ToNurbsCurve();
            return outline is not null && (placement.IsIdentity || outline.Transform(placement))
                && pick.PickFrustumTest(outline, out double parameter, out _, out _)
                ? double.Max(0d, Distance(outline.PointAt(parameter), primitive) - strokeWidth / 2d) : double.PositiveInfinity;
        }

        Option<Point3d> Interior(Seq<Curve> outlines, Primitive primitive) {
            Curve? head = outlines.Head.ValueUnsafe();
            return head is not null && (model.IsIdentity || outlines.ForAll(curve => curve.Transform(model))) && head.TryGetPlane(out Plane plane, tolerance)
                ? viewport.Unproject(pointer, plane).Filter(hit => Admitted(hit, primitive) && Primitive.Contains(outlines, hit, plane, tolerance))
                : None;
        }

        Option<Point3d> ImageAt(Primitive.Image image)
            => from box in ImageArea(screen, model * image.At.Value(evaluated), image, dpi * Presence.EffectiveScale, evaluated)
               where box.Contains((int)double.Floor(pointer.X), (int)double.Floor(pointer.Y))
               select new Point3d((pointer.X - box.Left) / box.Width, (pointer.Y - box.Top) / box.Height, 0d);

        bool LabelHit(Primitive.Label label, WidgetAppearance look, bool ring)
            => Label(viewport, screen, label.Readout, model * label.At.Value(evaluated), label.Places, label.Along.Map(direction => model * direction), look, ring)
                .Exists(placed => placed.Contains(pointer, (float)radius));

        double LabelGap(Primitive.Label label)
            => LabelHit(label, appearance, ring: false) || focused.Exists(look => LabelHit(label, look, ring: true)) ? 0d : double.PositiveInfinity;

        double MarkGap(Point3d point, Primitive primitive, Option<Primitive.Grip> grip = default)
            => double.Max(0d, Distance(model * point, primitive)
                - float.Max(appearance.Marker(grip).Diameter.GetValueOrDefault(), focused.Map(look => look.Marker(grip).Diameter.GetValueOrDefault()).IfNone(0f)) / 2d);

        double GripGap(Primitive.Grip grip, Primitive primitive) {
            Point3d at = grip.At.Value(evaluated);
            double point = grip.Direction.ForAll(static mark => mark.PointShown) ? MarkGap(at, primitive, Some(grip))
                : grip.Dot.IsSome ? Distance(model * at, primitive) : double.PositiveInfinity;
            double arrow = grip.Direction.Map(mark => {
                using LineCurve shaft = new(at, at + mark.Along * mark.Length.IfNone(1f));
                return Along(shaft, model, primitive);
            }).IfNone(double.PositiveInfinity);
            return double.Min(point, arrow);
        }

        double Gap(Primitive primitive) => primitive switch {
            Primitive.Path { Through: [var point] } => MarkGap(point.Value(evaluated), primitive),
            Primitive.Geometry { Value: Rhino.Geometry.Point point } => MarkGap(point.Location, primitive),
            Primitive.Geometry { Display: rhino_geometry_display.edges or rhino_geometry_display.boundary or rhino_geometry_display.features or rhino_geometry_display.silhouette } geometry
                => Tolerance(viewport).Map(tolerances => EdgeGap(WireframePreview.EdgesAt(geometry, viewport, model, tolerances), primitive)).IfFail(double.PositiveInfinity),
            Primitive.Geometry { Value: Curve curve } => Along(curve, model, primitive),
            Primitive.Grip grip => GripGap(grip, primitive),
            Primitive.Path or Primitive.Sector => primitive.WithOutline(evaluated, tolerance, outlines =>
                outlines.Fold(double.PositiveInfinity, (gap, curve) => double.Min(gap, Along(curve, model, primitive))), double.PositiveInfinity),
            Primitive.Label label => LabelGap(label),
            Primitive.Geometry or Primitive.Built or Primitive.Samples or Primitive.Ruler or Primitive.Shape or Primitive.Field or Primitive.Burst
                or Primitive.Inset or Primitive.Painting or Primitive.Image or Primitive.Object or CameraPicture => double.PositiveInfinity,
        };

        double EdgeGap(Seq<Curve> edges, Primitive primitive) {
            try {
                return edges.Fold(double.PositiveInfinity, (gap, curve) => double.Min(gap, Along(curve, model, primitive)));
            } finally {
                edges.Iter(static curve => curve.Dispose());
            }
        }

        bool clear = part.Primitives is [Primitive.Path { ScreenRectangle: false, Degree: 1 }]
            && appearance.Fill.Exists(static fill => fill.A is 0) && appearance.Stroke.Exists(static stroke => stroke.A is 0);
        bool fills = appearance.Fill.Exists(static fill => fill.A > 0) || focused.Exists(static look => look.Fill.Exists(static fill => fill.A > 0));
        Option<(Point3d Image, Option<Point3d> World)> camera = toSeq(toSeq(_apertures.Value.AsIterable())
            .Filter(entry => entry.Key.Viewport == viewport.Id && entry.Value.Screen == screen && entry.Value.Dpi == dpi)
            .OrderByDescending(static entry => entry.Key.Stage == DrawFrameStages.DrawOverlay ? 2 : entry.Key.Stage == DrawFrameStages.DrawForeGround ? 1 : 0))
            .Bind(static entry => entry.Value.Apertures.Rev())
            .Filter(aperture => ReferenceEquals(aperture.Part.Identity, part.Identity) && DisplayIdentity.Site.Of(aperture.Part) == DisplayIdentity.Site.Of(part))
            .Choose(aperture => CameraAt(aperture, pointer).Filter(contact => contact.World.ForAll(world =>
                aperture.Vertices.Exists(static vertex => vertex.Depth.IsNone) || Seen(viewport, pipeline, world)))).Head;
        Option<Point3d> image = camera.Map(static contact => contact.Image) || toSeq(part.Primitives.OfType<Primitive.Image>()).Choose(ImageAt).Head;
        Option<Point3d> surface = camera.Bind(static contact => contact.World) || part.Primitives.Filter(primitive => primitive switch {
            Primitive.Path { Closed: true } path => path.ScreenRectangle || fills || path.Fill.IsSome || clear,
            Primitive.Sector sector => fills || sector.Fill.IsSome,
            Primitive.Geometry or Primitive.Built or Primitive.Path or Primitive.Samples or Primitive.Ruler or Primitive.Shape or Primitive.Label
                or Primitive.Field or Primitive.Burst or Primitive.Inset or Primitive.Painting or Primitive.Image or Primitive.Object or Primitive.Grip
                or CameraPicture => false,
        }).Choose(primitive => primitive.WithOutline(evaluated, tolerance, outline => Interior(outline, primitive), Option<Point3d>.None)).Head;
        double nearest = part.Primitives.Fold(part.Primitives.IsEmpty && viewport.IsVisible(anchor)
                ? screen.Project(anchor).Map(point => point.DistanceTo(pointer)).IfNone(double.PositiveInfinity) : double.PositiveInfinity,
            (best, primitive) => double.Min(best, Gap(primitive)));
        double distance = surface.IsSome || image.IsSome ? 0d : nearest;
        bool background = part is { IsMenu: true, Input: PartInput.Passive, Click.IsSome: true } || (clear && image.IsNone && surface.IsSome);
        return Conversions.Present(distance <= radius, (part, anchor, distance,
            (surface.IfNone(anchor) - viewport.CameraLocation) * viewport.CameraDirection, surface, image, background));
    }

    private static Option<(Point3d Image, Option<Point3d> World)> CameraAt(CameraAperture aperture, Point2d pointer)
        => aperture.Vertices.Head.Bind(first => aperture.Vertices.Tail.Zip(aperture.Vertices.Skip(2)).Choose(pair => {
            Triangle3d triangle = new(new Point3d(first.Device.X, first.Device.Y, 0d),
                new Point3d(pair.First.Device.X, pair.First.Device.Y, 0d), new Point3d(pair.Second.Device.X, pair.Second.Device.Y, 0d));
            Point2d mass = triangle.BarycentricCoordsAt(new Point3d(pointer.X, pointer.Y, 0d), out _);
            double head = (1d - mass.X - mass.Y) / first.W;
            double next = mass.X / pair.First.W;
            double last = mass.Y / pair.Second.W;
            double total = head + next + last;
            double x = (first.Image.X * head + pair.First.Image.X * next + pair.Second.Image.X * last) / total;
            double y = (first.Image.Y * head + pair.First.Image.Y * next + pair.Second.Image.Y * last) / total;
            return Conversions.Present(mass.X >= 0d && mass.Y >= 0d && mass.X + mass.Y <= 1d && double.IsFinite(x) && double.IsFinite(y),
                (new Point3d(x, y, 0d), aperture.Sheet.Map(sheet => sheet.PointAt(UnitPoint.Clamped(new System.Numerics.Vector2((float)x, (float)y))))));
        }).Head);

    // --- [DRAWING]

    private static bool Seen(RhinoViewport viewport, DisplayPipeline? pipeline, Point3d world)
        => pipeline is { Viewport: { } serving } && serving.Id == viewport.Id && !pipeline.IsCapturing
            && pipeline.ModelTransform.TryGetInverse(out Transform model) ? Sighted(pipeline, model * world) : viewport.IsVisible(world);

    internal Unit Paint(DisplayPipeline pipeline, Option<DrawFrameStages> stage = default)
        => Presence.Visible && pipeline is { DpiScale: > 0f, Viewport: { } viewport }
            ? Painted(pipeline, viewport, stage, pipeline.IsCapturing) : unit;

    private static unsafe bool Sighted(DisplayPipeline pipeline, Point3d place)
        => Native.Available
            ? Native.Value<bool>(place, seen => {
                Point3d at = place;
                return HostNative.rhino_visible_points_read((void*)Rhino.Runtime.Interop.NativeNonConstPointer(pipeline), &at, seen, 1);
            }, pipeline)
                .IfFail(_ => pipeline.IsVisible(place))
            : pipeline.IsVisible(place);

    private Unit Painted(DisplayPipeline pipeline, RhinoViewport viewport, Option<DrawFrameStages> stage, bool complete)
        => Placed(viewport, pipeline.DpiScale, In(viewport, pipeline.DpiScale,
            complete ? None : Pointing(viewport), pipeline.DisplayPipelineAttributes.PointRadius, pipeline, complete: complete),
            part => !complete || Shown.Output || part.Output).Iter(row => row.Part.Primitives
            .Filter(primitive => stage.ForAll(pass => pass == Layer(row, primitive)))
            .Iter(primitive => {
                row.Focused.Iter(focus => Drawn(pipeline, row, focus, primitive, focused: true));
                Drawn(pipeline, row, row.Appearance, primitive, focused: false);
            }));

    private static DrawFrameStages Layer(Placement row, Primitive primitive)
        => primitive is Primitive.Label or Primitive.Image or Primitive.Inset or Primitive.Path { ScreenRectangle: true }
            || row.Appearance.Style.Depth == Some(WidgetDepth.Overlay) || (row.Appearance.Style.Depth.IsNone
                && (row.Part.Frame is not PartFrame.Model || row.Appearance.Style.OccludedOpacity.Exists(static opacity => opacity >= 1d)))
            ? DrawFrameStages.DrawOverlay : DrawFrameStages.PostDrawObjects;

    private Fin<Unicolour> Resolved(ColorBinding binding)
        => palette(RhinoTheme.ViewportBackground).Bind(ground => RhinoTheme.Resolved(binding, palette, ground, 0d));

    private Unit Drawn(DisplayPipeline pipeline, Placement row, WidgetAppearance appearance, Primitive primitive, bool focused) {
        WidgetStyle style = appearance.Style;
        ScalarScope evaluated = appearance.Scope;
        Transform moved = row.Model;
        Color stroke = appearance.Stroke.IfNone(Color.Transparent);
        int width = int.CreateSaturating(double.Round(appearance.Width, MidpointRounding.ToEven));
        return primitive switch {
            Primitive.Geometry { Value: Rhino.Geometry.Point point } => appearance.DrawMarker(pipeline, moved * point.Location).ThrowIfFail(),
            Primitive.Grip grip => Mark(pipeline, moved, grip.At.Value(evaluated), grip, appearance),
            Primitive.Path { Through: [var at] } => appearance.DrawMarker(pipeline, moved * at.Value(evaluated)).ThrowIfFail(),
            Primitive.Ruler ruler => Ruled(pipeline, row, ruler, appearance, labeled: !focused),
            Primitive.Label label => Lettered(pipeline, label.Readout, moved * label.At.Value(evaluated), label.Places,
                label.Along.Map(direction => moved * direction), appearance, focused),
            Primitive.Image image => focused ? unit : Imaged(pipeline, pipeline.ModelTransform * moved * image.At.Value(evaluated), image, appearance, evaluated),
            Primitive.Inset.Pixels inset => Inset(pipeline, pipeline.ModelTransform * moved, inset, appearance, evaluated),
            Primitive.Built or Primitive.Painting or Primitive.Burst or Primitive.Field or Primitive.Inset or CameraPicture => unit,
            Primitive.Geometry { Display: rhino_geometry_display.faces, Value: Mesh mesh, Pattern: { IsSome: true } pattern } =>
                focused ? unit : pattern.Iter(material => ignore(new DrawState { DepthTesting = style.Depth != Some(WidgetDepth.Overlay), ModelTransform = moved }.Around(
                    active => active.DrawPattern(Seq(mesh), material, appearance.Fill.IfNone(() => WidgetAppearance.Faded(material.Diffuse, appearance.Opacity))))
                    (pipeline).ThrowIfFail())),
            Primitive.Geometry { Display: rhino_geometry_display.faces } geometry => appearance.Fill
                .Filter(static color => color.A > 0).Iter(color => DrawFaces(pipeline, moved, geometry, color, style)),
            Primitive.Geometry { Display: rhino_geometry_display.edges or rhino_geometry_display.boundary or rhino_geometry_display.features or rhino_geometry_display.silhouette } geometry
                => Modeled(pipeline, moved, display => Tolerance(display.Viewport).Bind(tolerances => appearance.StrokeEdges(display, geometry, tolerances))),
            Primitive.Geometry { Value: Curve curve } => Modeled(pipeline, moved, display => appearance.StrokeCurve(display, curve)),
            Primitive.Geometry { Value: Brep brep } => Modeled(pipeline, moved, display => fun(() => display.DrawBrepWires(brep, stroke))()),
            Primitive.Geometry { Value: Mesh mesh } => Modeled(pipeline, moved, display => fun(() => display.DrawMeshWires(mesh, stroke))()),
            Primitive.Geometry { Value: SubD subd } => Modeled(pipeline, moved, display => fun(() => display.DrawSubDWires(subd, stroke, width))()),
            Primitive.Geometry { Value: Extrusion extrusion } => Modeled(pipeline, moved, display => fun(() => display.DrawExtrusionWires(extrusion, stroke, width))()),
            Primitive.Geometry { Value: Surface surface } => Modeled(pipeline, moved, display => fun(() => display.DrawSurface(surface, stroke, width))()),
            Primitive.Geometry { Value: PointCloud cloud } => Modeled(pipeline, moved,
                display => fun(() => display.DrawPointCloud(cloud, (float)style.Extent.Map(extent => extent.Value(evaluated)).IfNone(width), stroke))()),
            Primitive.Geometry { Value: Hatch hatch } => Modeled(pipeline, moved, display => fun(() => display.DrawHatch(hatch, appearance.Fill.IfNone(stroke), stroke))()),
            Primitive.Geometry { Value: TextDot dot } => Modeled(pipeline, moved, display => fun(() => display.DrawDot(dot,
                appearance.Fill.IfNone(stroke), appearance.Ink.IfNone(Color.White), stroke))()),
            Primitive.Geometry { Value: AnnotationBase annotation } => Modeled(pipeline, moved, display => fun(() => display.DrawAnnotation(annotation, stroke))()),
            Primitive.Geometry { Value: Light light } => Modeled(pipeline, moved, display => fun(() => display.DrawLight(light, stroke))()),
            Primitive.Geometry { Value: InstanceReferenceGeometry placed } => Modeled(pipeline, moved * placed.Xform,
                display => Optional(_document.InstanceDefinitions.FindId(placed.ParentIdefId)).Iter(display.DrawInstanceDefinition)),
            Primitive.Geometry => unit,
            Primitive.Object { Id: var id } => Modeled(pipeline, moved, display => Optional(_document.Objects.FindId(id)).Iter(display.DrawObject)),
            Primitive.Shape shape => Modeled(pipeline, moved * shape.Unit, display => Shaped(display, shape.Form, shape.Sweep, stroke, width)),
            Primitive.Path { ScreenRectangle: true } plate => Plated(pipeline, moved, plate, style, appearance, evaluated, focused),
            Primitive.Path or Primitive.Sector => Modeled(pipeline, moved, display => Outlined(display, primitive, appearance, evaluated)),
            Primitive.Samples samples => Modeled(pipeline, moved, display => Stroke(display, Points(samples, evaluated), appearance)),
        };
    }

    private static Seq<Point3d> Points(Primitive.Samples samples, ScalarScope scope) {
        double start = samples.Across.From.Value(scope);
        double width = samples.Across.To.Value(scope) - start;
        double bottom = samples.Along.From.Value(scope);
        double height = samples.Along.To.Value(scope) - bottom;
        double count = double.Max(1d, samples.Values.Count - 1d);
        return samples.Values.Map((value, index) => new Point3d(start + width * index / count, bottom + height * value, 0d));
    }

    private static Unit DrawFaces(DisplayPipeline pipeline, Transform moved, Primitive.Geometry shape, Color color, WidgetStyle style) {
        double opacity = color.A / (double)byte.MaxValue;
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
        return new DrawState { DepthTesting = tested, DepthWriting = tested && opacity >= 1d, ModelTransform = moved }.Around(active => shape.Value switch {
            Mesh mesh => fun(() => active.DrawMeshShaded(mesh, display))(),
            SubD subd => fun(() => active.DrawSubDShaded(subd, display))(),
            Brep brep => fun(() => active.DrawBrepShaded(brep, display))(),
            _ when converted is not null => fun(() => active.DrawBrepShaded(converted, display))(),
            _ => unit,
        })(pipeline).ThrowIfFail();
    }

    private static Unit Modeled(DisplayPipeline pipeline, Transform model, Func<DisplayPipeline, Fin<Unit>> draw) => new DrawState { ModelTransform = model }.Around(draw)(pipeline).ThrowIfFail();

    private static Unit Plated(DisplayPipeline pipeline, Transform moved, Primitive.Path plate, WidgetStyle style, WidgetAppearance appearance, ScalarScope scope, bool focused) {
        Transform placed = pipeline.ModelTransform * moved;
        return Viewports.Screen(pipeline.Viewport).Iter(screen => {
            Seq<Point2d> through = plate.Through.Choose(point => screen.Project(placed * point.Value(scope))).Strict();
            _ = through.Head.Iter(_ => {
                Point2d low = new(through.Min(static point => point.X), through.Min(static point => point.Y));
                Point2d high = new(through.Max(static point => point.X), through.Max(static point => point.Y));
                Point2d center = Viewports.ToParent(screen.Port, new Point2d((low.X + high.X) / 2d, (low.Y + high.Y) / 2d));
                Corners corners = style.Corners.IfNone(default(Corners));
                float outset = focused && appearance.Width > 0f ? appearance.Pixels(style.Inner.Map(value => value.Value(scope)).IfNone(0d)) : 0f;
                pipeline.DrawRoundedRectangle(new PointF((float)center.X, (float)center.Y), (float)(high.X - low.X) + 2f * outset, (float)(high.Y - low.Y) + 2f * outset,
                    appearance.Pixels(corners.TopLeft) + outset, appearance.Pixels(corners.TopRight) + outset,
                    appearance.Pixels(corners.BottomRight) + outset, appearance.Pixels(corners.BottomLeft) + outset,
                    appearance.Stroke.IfNone(Color.Transparent), appearance.Width,
                    focused && outset > 0f ? Color.Transparent : appearance.Fill.IfNone(Color.Transparent));
            });
        });
    }

    private static Unit Mark(DisplayPipeline pipeline, Transform moved, Point3d local, Primitive.Grip grip, WidgetAppearance appearance) {
        Point3d at = moved * local;
        return (grip.Direction.ForAll(static mark => mark.PointShown) ? appearance.DrawMarker(pipeline, at, Some(grip)).ThrowIfFail() : unit)
            .Return(appearance.Stroke.Filter(static stroke => stroke.A > 0).Iter(stroke => {
                grip.Direction.Iter(mark => {
                    Vector3d span = moved * mark.Along * mark.Length.IfNone(1f);
                    pipeline.DrawArrow(new Line(at, span), stroke);
                    _ = !mark.OneWay ? fun(() => pipeline.DrawArrow(new Line(at + span, -span), stroke))() : unit;
                });
                grip.Dot.Iter(text => pipeline.DrawDot(at, text, stroke, appearance.Ink.IfNone(Color.White)));
            }));
    }

    private Fin<Unit> Outlined(DisplayPipeline pipeline, Primitive primitive, WidgetAppearance appearance, ScalarScope scope)
        => Tolerance(pipeline.Viewport).Bind(tolerances => primitive.WithOutline(scope, tolerances.Absolute, loops => primitive switch {
            Primitive.Path path => appearance.DrawOutline(pipeline, loops, tolerances.Absolute, path.Fill, path.Hatch,
                path.Closed ? default : (path.Start, path.End)),
            Primitive.Sector sector => appearance.DrawOutline(pipeline, loops, tolerances.Absolute, sector.Fill, sector.Hatch,
                loops is [ArcCurve { IsClosed: false }] ? (sector.Start, sector.End) : default),
            Primitive.Geometry or Primitive.Built or Primitive.Samples or Primitive.Ruler or Primitive.Shape or Primitive.Label or Primitive.Field
                or Primitive.Burst or Primitive.Inset or Primitive.Painting or Primitive.Image or Primitive.Object or Primitive.Grip or CameraPicture => unit,
        }, unit));

    private static Fin<Unit> Stroke(DisplayPipeline pipeline, Seq<Point3d> points, WidgetAppearance appearance) {
        using PolylineCurve curve = new(points);
        return appearance.StrokeCurve(pipeline, curve);
    }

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

    private Unit Ruled(DisplayPipeline pipeline, Placement row, Primitive.Ruler ruler, WidgetAppearance appearance, bool labeled) {
        ScalarScope evaluated = appearance.Scope;
        Transform moved = row.Model;
        (Scalar from, Scalar to) = ruler.Drawn.IfNone(() => ruler.Rail.Domain);
        return (from.Value(evaluated), to.Value(evaluated)) switch {
            var (start, end) when double.IsFinite(start) && double.IsFinite(end) => ruler.Rail.OnCurve(evaluated, curve => Shares(Samples)
                .Map(share => ruler.Rail.Located(evaluated, curve, double.Lerp(start, end, share)).Map(frame => moved * frame.Origin))
                .Traverse(static at => at).As()
                .Map(rail => Stroke(pipeline, rail, appearance).Map(_ => Ticked(pipeline, row, ruler, appearance, (start, end), rail, curve, labeled)).IfFail(unit)))
                .IfFail(unit),
            _ => unit,
        };
    }

    private Unit Ticked(DisplayPipeline pipeline, Placement row, Primitive.Ruler ruler, WidgetAppearance appearance,
        (double From, double To) span, Seq<Point3d> rail, Curve curve, bool labeled) {
        bool scaled = pipeline.Viewport.GetWorldToScreenScale(rail[rail.Count / 2], out double pixels) && pixels > 0d;
        double scale = appearance.Pixels(1d);
        double perValue = double.Abs(span.To - span.From) switch {
            > 0d and var values => rail.Zip(rail.Tail, static (first, second) => first.DistanceTo(second)).Sum(static step => step) / values * pixels,
            _ => double.PositiveInfinity,
        };
        return scaled && scale > 0d
            ? Graduated(ruler, perValue, ruler.TickSpacing * scale)
                .Map(ticks => Marked(pipeline, row, ruler, ticks, Graduated(ruler, perValue, ruler.Spacing * scale, ticks), span, scale / pixels, appearance, curve, labeled))
                .IfNone(unit)
            : unit;
    }

    private static Option<int> Graduated(Primitive.Ruler ruler, double pixelsPerValue, double spacing, int from = 0)
        => ruler.Graduations.Skip(from).Map((held, offset) => (Held: held, Index: from + offset))
            .Find(row => row.Held.Step * pixelsPerValue >= spacing).Map(static row => row.Index);

    private static bool Carries(Graduation graduation, double value, ScalarScope scope)
        => graduation.Marks.IsEmpty
            ? double.Abs(Math.IEEERemainder(value, graduation.Step)) <= graduation.Step * 1e-9
            : graduation.Marks.Exists(mark => double.Abs(mark.Value(scope) - value) <= double.Max(double.Abs(value), 1d) * 1e-9);

    private Unit Marked(DisplayPipeline pipeline, Placement row, Primitive.Ruler ruler, int ticksIndex, Option<int> labelsIndex,
        (double From, double To) span, double perPoint, WidgetAppearance appearance, Curve curve, bool labeled) {
        ScalarScope evaluated = appearance.Scope;
        Transform moved = row.Model;
        Graduation graduation = ruler.Graduations[ticksIndex];
        Option<Graduation> labels = labelsIndex.Map(index => ruler.Graduations[index]);
        int end = labelsIndex.IfNone(ruler.Graduations.Count);
        Seq<Graduation> between = end > ticksIndex + 1 ? ruler.Graduations.Skip(ticksIndex + 1).Take(end - ticksIndex - 1).Strict() : [];
        double low = double.Min(span.From, span.To);
        double high = double.Max(span.From, span.To);
        Option<WidgetAppearance> tickLabel = labeled && ruler.Labeled
            ? Some(Shown.SheetFor(row.Part, Presence.StyleSheet)[WidgetRole.TickLabel, row.Part.Series])
                .Map(tickBase => tickBase.ForState(evaluated.Resolved(row.Part)).Painted(evaluated, Resolved, appearance.Pixels(1d), Some(tickBase), row.Reveal))
            : None;
        Seq<double> marks = graduation.Marks.IsEmpty
            ? Stepped(graduation.Step, span)
            : graduation.Marks.Map(mark => mark.Value(evaluated)).Filter(value => value >= low && value <= high);
        return marks.Map(value => (Value: value, Major: labelsIndex.Exists(index => index == ticksIndex || Carries(ruler.Graduations[index], value, evaluated))))
            .Iter(mark => ignore(ruler.Rail.Located(evaluated, curve, mark.Value)
                .Map(frame => (Frame: frame, At: moved * frame.Origin, Across: Across(pipeline, moved, frame, ruler.Facing)))
                .Map(tick => appearance.Stroke.Filter(static stroke => stroke.A > 0).Iter(stroke => {
                    double length = mark.Major ? ruler.Major : between.Exists(rung => Carries(rung, mark.Value, evaluated)) ? ruler.Medium : ruler.Minor;
                    Sided(ruler.Side).Iter(side => pipeline.DrawLine(tick.At, tick.At + tick.Across * side * length * perPoint, stroke));
                })
                    .Return(mark.Major ? tickLabel.Iter(labelAppearance => Lettered(pipeline,
                        new Readout(new ReadoutRun.Value(mark.Value, labels.Map(static label => label.Format).IfNone(graduation.Format))),
                        tick.At + tick.Across * Sided(ruler.Side).Head.IfNone(1d) * (ruler.Major + labelAppearance.Style.Gap.IfNone(4d)) * perPoint,
                        LabelPlace.On, ruler.AlignedLabels ? Some(moved * tick.Frame.XAxis) : None, labelAppearance)) : unit))
                .IfFail(unit)));
    }

    private static Seq<double> Stepped(double step, (double From, double To) span)
        => (step, First: double.Ceiling(double.Min(span.From, span.To) / step), Last: double.Floor(double.Max(span.From, span.To) / step)) switch {
            ( > 0d and < double.PositiveInfinity, >= long.MinValue and < long.MaxValue and var first, >= long.MinValue and < long.MaxValue and var last)
                when first <= last => toSeq(Enumerable.Sequence((long)first, (long)last, 1L)).Map(index => index * step),
            _ => [],
        };

    private static Seq<double> Sided(RulerSide side) => Seq((rhino_ruler_flags.left, 1d), (rhino_ruler_flags.right, -1d)).Filter(row => side.Flags.HasFlag(row.Item1)).Map(static row => row.Item2);

    private static Vector3d Across(DisplayPipeline pipeline, Transform moved, Plane frame, RulerFacing facing)
        => facing switch {
            RulerFacing.In { Plane: var plane } => Vector3d.CrossProduct(moved * plane.ZAxis, moved * frame.XAxis),
            RulerFacing.Normal => moved * frame.YAxis,
            RulerFacing.View => Vector3d.CrossProduct(pipeline.Viewport.CameraDirection, moved * frame.XAxis),
        } switch {
            { Length: > 0d } across => across / across.Length,
            _ => Vector3d.Zero,
        };

    // --- [TEXT]

    private Option<PlacedReadout> Label(RhinoViewport viewport, ViewportScreen screen, Readout readout, Point3d at,
        Seq<LabelPlace> places, Option<Vector3d> along, WidgetAppearance appearance, bool focused = false)
        => from anchor in screen.Project(at)
           let clip = new RectangleF(0f, 0f, screen.Port.Width, screen.Port.Height)
           let format = RhinoQuantities.Of(viewport.ParentView?.Document ?? _document, Viewports.SpaceIn(Some(viewport)), coordinates: true)
           let angle = along.Bind(direction => screen.Project(at + direction)).Map(end => end - anchor)
               .Filter(static axis => !axis.IsTiny()).Map(static axis => (float)double.Ieee754Remainder(double.Atan2(axis.Y, axis.X), double.Pi)).IfNone(0f)
           let placeAt = readout.Placer(fonts, theme, appearance, format, anchor, radians: angle, focused: focused)
           from shown in toSeq(toSeq(places.OrderBy(static place => place.Cost)).Choose(placeAt)
               .Map(placed => (Placed: placed, Visible: RectangleF.Intersect(clip, placed.Bounds)))
               .Filter(static candidate => candidate.Visible is { Width: > 0f, Height: > 0f })
               .OrderBy(static candidate => candidate.Placed.Bounds != candidate.Visible)).Head
           select shown.Placed;

    private Unit Lettered(DisplayPipeline pipeline, Readout readout, Point3d at, Seq<LabelPlace> places, Option<Vector3d> along,
        WidgetAppearance appearance, bool focused = false)
        => (from screen in Viewports.Screen(pipeline.Viewport)
            from placement in Label(pipeline.Viewport, screen, readout, pipeline.ModelTransform * at, places,
                along.Map(direction => pipeline.ModelTransform * direction), appearance, focused)
            select (screen.Port, Placed: placement)).Iter(row => present(new Paintings.Asset.Label(row.Placed.Key, row.Placed.Draw),
                pipeline, Parent(row.Placed.Raster, row.Port)));

    // --- [IMAGES]

    private static Option<Rectangle> ImageArea(ViewportScreen screen, Point3d at, Primitive.Image image, double dpi, ScalarScope scope)
        => from corner in screen.Project(at)
           let size = new Size(int.CreateSaturating(double.Round(image.Width.Value(scope) * dpi, MidpointRounding.ToEven)),
               int.CreateSaturating(double.Round(image.Height.Value(scope) * dpi, MidpointRounding.ToEven)))
           where size is { Width: > 0, Height: > 0 }
           select new Rectangle(System.Drawing.Point.Round(new PointF((float)(corner.X - size.Width / 2d), (float)(corner.Y - size.Height / 2d))), size);

    private Unit Imaged(DisplayPipeline pipeline, Point3d at, Primitive.Image image, WidgetAppearance appearance, ScalarScope scope)
        => (from screen in Viewports.Screen(pipeline.Viewport)
            from area in ImageArea(screen, at, image, appearance.Pixels(1d), scope)
            select (screen.Port, Area: area)).Iter(placed => present(new Paintings.Asset.Image(image.Of, appearance.Pixels(1d)),
                pipeline, Parent(placed.Area, placed.Port)));

    private Unit Inset(DisplayPipeline pipeline, Transform model, Primitive.Inset.Pixels inset, WidgetAppearance appearance, ScalarScope scope)
        => (from screen in Viewports.Screen(pipeline.Viewport)
            from anchor in screen.Project(model * inset.Anchor.IfNone(inset.Center).Value(scope))
            let center = inset.Places.Head.Map(place => anchor + new Vector2d(place.Offset.X, -place.Offset.Y) * appearance.Pixels(1d)).IfNone(anchor)
            let radius = appearance.Pixels(inset.Radius.Value(scope))
            let side = int.CreateSaturating(double.Ceiling(2d * radius))
            let zoom = inset.Zoom.Value(scope)
            where side > 0 && zoom is > 0d and < double.PositiveInfinity && appearance.Opacity > 0d
            from mask in inset.Clip.Traverse(clip => LensOutline.Of(clip, radius)).As()
            let area = new Rectangle(System.Drawing.Point.Round(new PointF((float)(center.X - radius), (float)(center.Y - radius))), new Size(side, side))
            select (screen.Port, Area: area, Asset: new Paintings.Asset.Inset(inset.Picture, side, zoom, inset.Sample,
                inset.Filter.IfNone(zoom > 1d ? SKFilterMode.Nearest : SKFilterMode.Linear), mask, appearance.Fill.IfNone(Color.Transparent),
                appearance.Stroke.IfNone(() => appearance.Ink.IfNone(Color.Transparent)), appearance.Width, appearance.Opacity)))
            .Iter(placed => present(placed.Asset, pipeline, Parent(placed.Area, placed.Port)));

    private static Rectangle Parent(Rectangle local, Rectangle port) => new(local.X + port.X, local.Y + port.Y, local.Width, local.Height);
}
