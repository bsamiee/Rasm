using System.ComponentModel;
using System.Drawing;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.RhinoCommon.Units;
using Rasm.RhinoCommon.Widgets.Callouts;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interactions;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rasm.RhinoCommon.Widgets.Styling;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using Rasm.Typography;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Geometry.Intersect;
using Rhino.Input.Custom;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Widgets.Hosts;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class ViewportFrame(RhinoDoc document, Widget widget, WidgetPresence presence, HashMap<ThemeKey, Unicolour> palette,
    ScalarScope scope, Atom<Option<(Guid Viewport, Point2d Client)>> pointer, Func<Guid, WidgetPart, WidgetStyleState, bool> stated,
    Option<SolvedTheme> theme, FontCatalog fonts,
    Func<Paintings.Asset, DisplayPipeline, Rectangle, Unit> present, object request) {
    private readonly record struct Caption(Primitive Source, Readout Text, Point3d At, Option<Vector3d> Along, WidgetAppearance Appearance);
    private readonly record struct Lettering(Primitive Source, LabelPlace Place, PlacedReadout Placed);
    private readonly record struct Ruling(Primitive.Ruler Ruler, Seq<Point3d> Rail, Seq<Line> Ticks, Seq<Caption> Numbers);

    private readonly record struct Placement(WidgetPart Part, WidgetAppearance Appearance, Option<WidgetAppearance> Focused, double Reveal, Transform Model) {
        internal Option<Seq<Lettering>> Spaced { get; init; }
        internal Seq<Ruling> Rulers { get; init; }
        internal int Order { get; init; }
        internal Option<WidgetPart> Menu { get; init; }

        internal Seq<LabelPlace> Places(Primitive.Label label)
            => Spaced.Map(held => held.Filter(row => ReferenceEquals(row.Source, label)).Map(static row => row.Place)).IfNone(label.Places);
    }

    private readonly record struct Plate(RectangleF Box, Plane Plane, Point3d Farthest, Corners Corners) {
        internal bool Meets(RectangleF other) {
            RectangleF met = RectangleF.Intersect(Box, other);
            bool left = met.Left + met.Right < Box.Left + Box.Right;
            bool top = met.Top + met.Bottom < Box.Top + Box.Bottom;
            float radius = float.Min(float.Min(Box.Width, Box.Height) / 2f, top
                ? left ? Corners.TopLeft : Corners.TopRight
                : left ? Corners.BottomLeft : Corners.BottomRight);
            float x = left ? met.Right - Box.Left : Box.Right - met.Left;
            float y = top ? met.Bottom - Box.Top : Box.Bottom - met.Top;
            return met is { Width: > 0f, Height: > 0f } && (x >= radius || y >= radius || float.Hypot(radius - x, radius - y) <= radius);
        }

        internal bool Supports(RhinoViewport viewport, ViewportScreen screen, Point2d root, Point3d at) {
            Plane plane = Plane;
            Point3d on = Viewports.Sight(viewport, Viewports.ToParent(screen.Port, root))
                .Bind(sight => plane.IsValid && Intersection.LinePlane(sight, plane, out double t) ? Some(sight.PointAt(t)) : None).IfNone(Farthest);
            double pixel = viewport.GetWorldToScreenScale(on, out double pixels) && pixels > 0d ? 1d / pixels : 0d;
            return Box.Contains((float)root.X, (float)root.Y) && (at - on) * viewport.CameraDirection <= pixel;
        }
    }

    private static readonly BoundingBox s_unit = new(-1d, -1d, -1d, 1d, 1d, 1d);
    private const int Samples = 64;
    private readonly RhinoDoc _document = document;
    private readonly ILookup<object, WidgetPart> _sites = widget.Parts.Bind(static part => part.Group.ToSeq().Add(part))
        .DistinctBy(static part => (part.Identity, DisplayIdentity.Site.Of(part)))
        .ToLookup(static part => part.Identity, System.Collections.Generic.ReferenceEqualityComparer.Instance);
    private readonly AtomHashMap<Guid, ILookup<WidgetPart, Lettering>> _spaced =
        AtomHashMap<Guid, ILookup<WidgetPart, Lettering>>();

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
        ScalarScope standing = Scope with {
            Viewport = at => new Point2d((float)at.X * size.Width / dpi, (float)at.Y * size.Height / dpi),
            Place = at => (from projection in screen.Filter(_ => at.IsValid)
                           from sight in Viewports.Sight(viewport, Viewports.ToParent(projection.Port, dpi * at))
                           select sight.PointAt(0.5d)).IfNone(() => Scope.Place(at)),
        };
        Option<Point3d> Origin(WidgetPart part) => part.Placed(standing).ToOption().Map(static moved => moved * Point3d.Origin);
        Option<Point2d> Client(Point3d place) => screen.Bind(projection => projection.Project(place));
        double Distance(WidgetPart part, Point3d at)
            => (from pointing in contact
                from model in Placed(part, standing, viewport, dpi).ToOption()
                from place in Client(model * at)
                select place.DistanceTo(pointing) / dpi).IfNone(double.MaxValue);
        bool Fits(WidgetPart part) => Origin(part).Exists(viewport.IsVisible);
        return standing with {
            PointSize = pointSize,
            In = (part, state) => (!complete || state == WidgetStyleState.Disabled || state == WidgetStyleState.Selected) && stated(viewport.Id, part, state),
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
                   from inverse in model.TryGetInverse(out Transform back) ? Some(back) : Option<Transform>.None
                   let within = evaluated with {
                       Placed = (_, other, axis) => (inverse * new Point3d(evaluated.Placed(evaluated, other, 0), evaluated.Placed(evaluated, other, 1), evaluated.Placed(evaluated, other, 2)))[axis],
                       Place = at => inverse * evaluated.Place(at),
                   }
                   let idle = Shown.SheetFor(part, Presence.StyleSheet).For(part)
                   let style = idle.ForState(evaluated.Resolved(part))
                   let reveal = style.Revealed(part, evaluated)
                   where reveal > 0d
                   let focused = part.Group.IsNone && evaluated.In(part, WidgetStyleState.Focused)
                       ? Some(idle.ForState(Some(WidgetStyleState.Focused)).Painted(within, Resolved, dpi * Presence.EffectiveScale, Some(idle), reveal))
                       : None
                   select new Placement(part, style.Painted(within, Resolved, dpi * Presence.EffectiveScale, Some(idle), reveal), focused, reveal, model))
                : None;
        });

    private static bool Visible(WidgetPart part, ScalarScope scope) => part.Shown.ForAll(shown => shown.Value(scope) > 0d);

    private BoundingBox BoundsOf(WidgetPart part, Transform model, ScalarScope scope)
        => part.Frame is PartFrame.Model ? new BoundingBox(part.Primitives.Bind(primitive => primitive switch {
            Primitive.Object { Id: var id } => Optional(_document.Objects.FindId(id)?.Geometry).Map(static value => toSeq(value.GetBoundingBox(accurate: false).GetCorners())).IfNone([]),
            Primitive.Shape shape => toSeq(s_unit.GetCorners()).Map(at => shape.Unit * at),
            CameraPicture picture => picture.OutlineIn(_document.ModelUnits),
            Primitive.Geometry or Primitive.Built or Primitive.Sector or Primitive.Path or Primitive.Ruler or Primitive.Label or Primitive.Field
                or Primitive.Burst or Primitive.Inset or Primitive.Painting or Primitive.Image or Primitive.Grip => primitive.Positions(scope),
        }).Map(place => model * place)) : new BoundingBox(model * Point3d.Origin, model * Point3d.Origin);

    internal BoundingBox Bounds
        => !Presence.Visible ? BoundingBox.Empty : Shown.Parts.Filter(part => Visible(part, Scope))
            .Choose(part => part.Placed(Scope).ToOption().Map(model => BoundsOf(part, model, Scope))).Filter(static box => box.IsValid)
            .Fold(BoundingBox.Empty, BoundingBox.Union);

    internal Option<BoundingBox> BoundsIn(RhinoViewport viewport)
        => from pipeline in Optional(viewport.ParentView?.DisplayPipeline)
           where Presence.Visible && pipeline.DpiScale > 0f
           let dpi = pipeline.DpiScale
           let evaluated = In(viewport, dpi, Pointing(viewport), pipeline.DisplayPipelineAttributes.PointRadius, pipeline: null)
           let bounds = Placed(viewport, dpi, evaluated, part => part.Placed(Scope).Exists(static model => (model * Point3d.Origin).IsValid)).Map(row => BoundsOf(row.Part, row.Model, row.Appearance.Scope))
               .Filter(box => box.IsValid && viewport.IsVisible(box)).Fold(BoundingBox.Empty, BoundingBox.Union)
           where bounds.IsValid
           select bounds;

    private Option<Point2d> Pointing(RhinoViewport viewport)
        => pointer.Value.Filter(held => held.Viewport == viewport.Id).Map(static held => held.Client);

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
            return toSeq(Spaced(_spaced.Find(viewport.Id), Placed(viewport, dpi, evaluated, part => (accepts?.Invoke(part) ?? true)
                    && (Live(part) || (observe && part is { Input: not PartInput.Passive } or { Click.IsSome: true } or { Secondary.IsSome: true }
                        or { Step.IsSome: true } or { Scroll.IsSome: true } or { Tooltip.IsSome: true } or { Fields.IsEmpty: false }))))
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
            Viewport = live.Viewport,
            Place = live.Place,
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
        _ = part.Primitives.Exists(static primitive => primitive is Primitive.Path or Primitive.Sector or Primitive.Geometry)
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
            => !ring && row.Spaced.IsSome
                ? row.Spaced.Exists(held => held.Exists(entry => ReferenceEquals(entry.Source, label) && entry.Placed.Contains(pointer, (float)radius)))
                : Options(viewport, screen, label.Readout, model * label.At.Value(evaluated), row.Places(label), label.Along.Map(direction => model * direction), look, ring)
                    .Head.Exists(option => option.Placed.Contains(pointer, (float)radius));

        double LabelGap(Primitive.Label label)
            => LabelHit(label, appearance, ring: false) || focused.Exists(look => LabelHit(label, look, ring: true)) ? 0d : double.PositiveInfinity;

        double MarkGap(Point3d point, Primitive primitive, Option<Primitive.Grip> grip = default)
            => double.Max(0d, Distance(model * point, primitive)
                - float.Max(appearance.Marker(grip).Diameter.GetValueOrDefault(), focused.Map(look => look.Marker(grip).Diameter.GetValueOrDefault()).IfNone(0f)) / 2d);

        double Gap(Primitive primitive) => primitive switch {
            Primitive.Path { Through: [var point] } => MarkGap(point.Value(evaluated), primitive),
            Primitive.Geometry { Value: Rhino.Geometry.Point point } => MarkGap(point.Location, primitive),
            Primitive.Geometry { Display: rhino_geometry_display.edges or rhino_geometry_display.boundary or rhino_geometry_display.features or rhino_geometry_display.silhouette } geometry
                => Tolerance(viewport).Map(tolerances => EdgeGap(WireframePreview.EdgesAt(geometry, viewport, model, tolerances), primitive)).IfFail(double.PositiveInfinity),
            Primitive.Geometry { Value: Curve curve } => Along(curve, model, primitive),
            Primitive.Grip grip => MarkGap(grip.At.Value(evaluated), primitive, Some(grip)),
            Primitive.Path or Primitive.Sector => primitive.WithOutline(evaluated, tolerance, outlines =>
                outlines.Fold(double.PositiveInfinity, (gap, curve) => double.Min(gap, Along(curve, model, primitive))), double.PositiveInfinity),
            Primitive.Label label => LabelGap(label),
            Primitive.Geometry or Primitive.Built or Primitive.Ruler or Primitive.Shape or Primitive.Field or Primitive.Burst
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
        Option<Point3d> image = toSeq(part.Primitives.OfType<Primitive.Image>()).Choose(ImageAt).Head;
        Option<Point3d> surface = part.Primitives.Filter(primitive => primitive switch {
            Primitive.Path { Closed: true } path => path.ScreenRectangle || fills || path.Fill.IsSome || clear,
            Primitive.Sector sector => fills || sector.Fill.IsSome,
            Primitive.Geometry or Primitive.Built or Primitive.Path or Primitive.Ruler or Primitive.Shape or Primitive.Label
                or Primitive.Field or Primitive.Burst or Primitive.Inset or Primitive.Painting or Primitive.Image or Primitive.Object or Primitive.Grip
                or CameraPicture => false,
        }).Choose(primitive => primitive.WithOutline(evaluated, tolerance, outline => Interior(outline, primitive), Option<Point3d>.None)).Head;
        double nearest = part.Primitives.Fold(part.Primitives.IsEmpty && viewport.IsVisible(anchor)
                ? screen.Project(anchor).Map(point => point.DistanceTo(pointer)).IfNone(double.PositiveInfinity) : double.PositiveInfinity,
            (best, primitive) => double.Min(best, Gap(primitive)));
        double distance = surface.IsSome || image.IsSome ? 0d : nearest;
        bool background = Backdrop(part) || (clear && image.IsNone && surface.IsSome);
        return Conversions.Present(distance <= radius, (part, anchor, distance,
            (surface.IfNone(anchor) - viewport.CameraLocation) * viewport.CameraDirection, surface, image, background));
    }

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
                return WidgetNative.rhino_visible_points_read((CRhinoDisplayPipeline*)Rhino.Runtime.Interop.NativeNonConstPointer(pipeline), &at, seen, 1);
            }, pipeline)
                .IfFail(_ => pipeline.IsVisible(place))
            : pipeline.IsVisible(place);

    private Unit Painted(DisplayPipeline pipeline, RhinoViewport viewport, Option<DrawFrameStages> stage, bool complete) {
        bool overlay = stage.ForAll(static pass => pass == DrawFrameStages.DrawOverlay);
        Seq<Placement> rows = Placed(viewport, pipeline.DpiScale, In(viewport, pipeline.DpiScale,
            complete ? None : Pointing(viewport), pipeline.DisplayPipelineAttributes.PointRadius, pipeline, complete: complete),
            part => !complete || Shown.Output || part.Output)
            .Scan(default(Placement), (previous, row) => row with {
                Order = previous.Order + 1,
                Menu = row.Part.IsMenu ? Backdrop(row.Part) ? Some(row.Part) : previous.Menu : None,
                Rulers = row.Part.Primitives.Choose(primitive => primitive is Primitive.Ruler ruler && (overlay && ruler.Labeled || stage.ForAll(pass => pass == Layer(row, ruler)))
                    ? Ruled(pipeline, row, ruler, overlay) : None).Strict(),
            }).Tail.Strict();
        Option<ILookup<WidgetPart, Lettering>> spaced = overlay ? Viewports.Screen(viewport).Map(screen => Spaced(pipeline, viewport, screen, rows)) : None;
        spaced.Filter(_ => !complete).Iter(held => _spaced.AddOrUpdate(viewport.Id, held));
        return Spaced(spaced, rows).Iter(row => row.Part.Primitives.Iter(primitive => {
            _ = stage.ForAll(pass => pass == Layer(row, primitive))
                ? row.Focused.Iter(focus => Drawn(pipeline, row, focus, primitive, focused: true))
                    .Return(Drawn(pipeline, row, row.Appearance, primitive, focused: false)) : unit;
            row.Spaced.IfNone([]).Filter(held => ReferenceEquals(held.Source, primitive)).Iter(held => Lettered(pipeline, held.Placed));
        }));
    }

    private static bool Backdrop(WidgetPart part) => part is { IsMenu: true, Input: PartInput.Passive, Click.IsSome: true };

    private static DrawFrameStages Layer(Placement row, Primitive primitive)
        => primitive is Primitive.Label or Primitive.Image or Primitive.Inset or Primitive.Path { ScreenRectangle: true }
            || row.Appearance.Style.Depth == Some(WidgetDepth.Overlay) || (row.Appearance.Style.Depth.IsNone
                && (row.Part.Frame is not PartFrame.Model || row.Appearance.Style.OccludedOpacity.Exists(static opacity => opacity >= 1d)))
            ? DrawFrameStages.DrawOverlay : DrawFrameStages.PostDrawObjects;

    private Fin<Unicolour> Resolved(ColorBinding binding)
        => binding.Resolved(palette);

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
            Primitive.Ruler ruler => row.Rulers.Filter(held => ReferenceEquals(held.Ruler, ruler)).Iter(held =>
                Stroke(pipeline, held.Rail, appearance).Iter(_ => appearance.Stroke.Filter(static ink => ink.A > 0)
                    .Iter(ink => held.Ticks.Iter(tick => pipeline.DrawLine(tick.From, tick.To, ink))))),
            Primitive.Label label when focused => Lettered(pipeline, label.Readout, moved * label.At.Value(evaluated), row.Places(label),
                label.Along.Map(direction => moved * direction), appearance, focused),
            Primitive.Label => unit,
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
            Primitive.Shape shape => Modeled(pipeline, moved * shape.Unit, display => Shaped(display, shape, stroke, width)),
            Primitive.Path { ScreenRectangle: true } plate => Plated(pipeline, moved, plate, appearance, focused),
            Primitive.Path or Primitive.Sector => Modeled(pipeline, moved, display => Outlined(display, primitive, appearance, evaluated)),
        };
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

    private static Option<Plate> Projected(ViewportScreen screen, RhinoViewport viewport, Transform moved, Primitive.Path path, WidgetAppearance appearance, float outset) {
        Seq<Point3d> points = path.Through.Map(point => moved * point.Value(appearance.Scope)).Strict();
        Seq<Point2d> through = points.Choose(screen.Project).Strict();
        Corners corners = appearance.Style.Corners.IfNone(Corners.Square);
        return through.Head.Bind(_ => Corners.Validated(appearance.Pixels(corners.TopLeft) + outset, appearance.Pixels(corners.TopRight) + outset,
                appearance.Pixels(corners.BottomRight) + outset, appearance.Pixels(corners.BottomLeft) + outset).ToOption())
            .Map(radii => new Plate(RectangleF.FromLTRB((float)through.Min(static point => point.X) - outset, (float)through.Min(static point => point.Y) - outset,
                    (float)through.Max(static point => point.X) + outset, (float)through.Max(static point => point.Y) + outset),
                points is [var first, var second, var third, ..] ? new Plane(first, second, third) : Plane.Unset,
                points.AsEnumerable().MaxBy(point => (point - viewport.CameraLocation) * viewport.CameraDirection), radii));
    }

    private static Unit Plated(DisplayPipeline pipeline, Transform moved, Primitive.Path plate, WidgetAppearance appearance, bool focused) {
        float outset = focused && appearance.Width > 0f ? appearance.Pixels(appearance.Style.Inner.Map(value => value.Value(appearance.Scope)).IfNone(0d)) : 0f;
        return Viewports.Screen(pipeline.Viewport).Iter(screen => Projected(screen, pipeline.Viewport, pipeline.ModelTransform * moved, plate, appearance, outset).Iter(held => {
            RectangleF box = held.Box;
            Point2d center = Viewports.ToParent(screen.Port, new Point2d(box.X + box.Width / 2d, box.Y + box.Height / 2d));
            pipeline.DrawRoundedRectangle(new PointF((float)center.X, (float)center.Y), box.Width, box.Height,
                held.Corners.TopLeft, held.Corners.TopRight, held.Corners.BottomRight, held.Corners.BottomLeft,
                appearance.Stroke.IfNone(Color.Transparent), appearance.Width, focused && outset > 0f ? Color.Transparent : appearance.Fill.IfNone(Color.Transparent));
        }));
    }

    private static Unit Mark(DisplayPipeline pipeline, Transform moved, Point3d local, Primitive.Grip grip, WidgetAppearance appearance) {
        Point3d at = moved * local;
        return appearance.DrawMarker(pipeline, at, Some(grip)).ThrowIfFail()
            .Return(appearance.Stroke.Filter(static stroke => stroke.A > 0).Iter(stroke => grip.Dot.Iter(text => pipeline.DrawDot(at, text, stroke, appearance.Ink.IfNone(Color.White)))));
    }

    private Fin<Unit> Outlined(DisplayPipeline pipeline, Primitive primitive, WidgetAppearance appearance, ScalarScope scope)
        => Tolerance(pipeline.Viewport).Bind(tolerances => primitive.WithOutline(scope, tolerances.Absolute, loops => primitive switch {
            Primitive.Path path => appearance.DrawOutline(pipeline, loops, tolerances.Absolute, path.Fill, path.Hatch,
                path.Closed ? default : (path.Start, path.End)),
            Primitive.Sector sector => appearance.DrawOutline(pipeline, loops, tolerances.Absolute, sector.Fill, sector.Hatch,
                loops is [ArcCurve { IsClosed: false }] ? (sector.Start, sector.End) : default),
            Primitive.Geometry or Primitive.Built or Primitive.Ruler or Primitive.Shape or Primitive.Label or Primitive.Field
                or Primitive.Burst or Primitive.Inset or Primitive.Painting or Primitive.Image or Primitive.Object or Primitive.Grip or CameraPicture => unit,
        }, unit));

    private static Fin<Unit> Stroke(DisplayPipeline pipeline, Seq<Point3d> points, WidgetAppearance appearance) {
        using PolylineCurve curve = new(points);
        return appearance.StrokeCurve(pipeline, curve);
    }

    private static Unit Shaped(DisplayPipeline pipeline, Primitive.Shape shape, Color stroke, int width)
        => (shape.Kind switch {
            rhino_shape_kind.box => fun(() => pipeline.DrawBox(s_unit, stroke, width))(),
            rhino_shape_kind.plane => fun(() => pipeline.DrawPolyline(
                    Seq(new Point3d(-1d, -1d, 0d), new Point3d(1d, -1d, 0d), new Point3d(1d, 1d, 0d), new Point3d(-1d, 1d, 0d), new Point3d(-1d, -1d, 0d)), stroke, width))()
                .Return(shape.Flags.HasFlag(rhino_shape_flags.normal_forward) ? fun(() => pipeline.DrawArrow(new Line(Point3d.Origin, Vector3d.ZAxis), stroke))() : unit)
                .Return(shape.Flags.HasFlag(rhino_shape_flags.normal_backward) ? fun(() => pipeline.DrawArrow(new Line(Point3d.Origin, -Vector3d.ZAxis), stroke))() : unit),
            rhino_shape_kind.ellipsoid => fun(() => pipeline.DrawSphere(new Sphere(Point3d.Origin, 1d), stroke, width))(),
            rhino_shape_kind.cylinder => fun(() => pipeline.DrawCylinder(new Cylinder(new Circle(new Plane(new Point3d(0d, 0d, -1d), Vector3d.ZAxis), 1d), 2d), stroke, width))(),
        })
            .Return(shape.Sweep.Map(sweep => Swept(pipeline, shape, sweep, stroke, width)).IfNone(unit));

    private static Unit Swept(DisplayPipeline pipeline, Primitive.Shape shape, (Interval Around, Interval Up) sweep, Color stroke, int width) {
        return Lined(shape.Lines.Latitudes, shape.Stronger.Latitudes, static (line, along) => (Around: along, Up: line))
            .Return(Lined(shape.Lines.Longitudes, shape.Stronger.Longitudes, static (line, along) => (Around: line, Up: along)));

        Unit Lined(int count, int stronger, Func<double, double, (double Around, double Up)> at) => Shares(count).Map(static (line, index) => (line, index)).Iter(row => pipeline.DrawPolyline(
            Shares(Samples).Map(along => at(row.line, along)).Map(share => Spherical(sweep.Around.ParameterAt(share.Around), sweep.Up.ParameterAt(share.Up))),
            stroke, stronger > 0 && row.index % stronger is 0 ? 2 * width : width));
    }

    private static Seq<double> Shares(int count) => toSeq(Range(0, count)).Map(index => count > 1 ? index / (count - 1d) : 0.5d).Strict();

    private static Point3d Spherical(double longitude, double latitude) => new(double.Cos(latitude) * double.Cos(longitude), double.Cos(latitude) * double.Sin(longitude), double.Sin(latitude));

    // --- [RULERS]

    private Option<Ruling> Ruled(DisplayPipeline pipeline, Placement row, Primitive.Ruler ruler, bool labeled) {
        ScalarScope evaluated = row.Appearance.Scope;
        (Scalar from, Scalar to) = ruler.Drawn.IfNone(() => ruler.Track.Domain);
        (double start, double end) = (from.Value(evaluated), to.Value(evaluated));
        return double.IsFinite(start) && double.IsFinite(end) ? ruler.Track.OnCurve(evaluated, curve =>
                from frames in ruler.Track.Located(evaluated, curve, Shares(Samples).Map(share => double.Lerp(start, end, share)).Strict())
                let rail = frames.Map(frame => row.Model * frame.Origin).Strict()
                select Ticked(pipeline, row, ruler, (start, end), rail, curve, labeled)).ToOption()
            : None;
    }

    private Ruling Ticked(DisplayPipeline pipeline, Placement row, Primitive.Ruler ruler, (double From, double To) span, Seq<Point3d> rail, Curve curve, bool labeled) {
        bool scaled = pipeline.Viewport.GetWorldToScreenScale(rail[rail.Count / 2], out double pixels) && pixels > 0d;
        double scale = row.Appearance.Pixels(1d);
        double perValue = double.Abs(span.To - span.From) switch {
            > 0d and var values => rail.Zip(rail.Tail, static (first, second) => first.DistanceTo(second)).Sum(static step => step) / values * pixels,
            _ => double.PositiveInfinity,
        };
        Ruling drawn = new(ruler, rail, [], []);
        return scaled && scale > 0d
            ? Graduated(ruler, perValue, ruler.TickSpacing * scale)
                .Map(ticks => Marked(pipeline, row, drawn, ticks, Graduated(ruler, perValue, ruler.Spacing * scale, ticks), span, scale / pixels, curve, labeled))
                .IfNone(drawn)
            : drawn;
    }

    private static Option<int> Graduated(Primitive.Ruler ruler, double pixelsPerValue, double spacing, int from = 0)
        => ruler.Graduations.Skip(from).Map((held, offset) => (Held: held, Index: from + offset))
            .Find(row => row.Held.Step * pixelsPerValue >= spacing).Map(static row => row.Index);

    private static bool Carries(Graduation graduation, double value, ScalarScope scope)
        => graduation.Marks.IsEmpty
            ? double.Abs(Math.IEEERemainder(value, graduation.Step)) <= graduation.Step * 1e-9
            : graduation.Marks.Exists(mark => double.Abs(mark.Value(scope) - value) <= double.Max(double.Abs(value), 1d) * 1e-9);

    private Ruling Marked(DisplayPipeline pipeline, Placement row, Ruling drawn, int ticksIndex, Option<int> labelsIndex,
        (double From, double To) span, double perPoint, Curve curve, bool labeled) {
        Primitive.Ruler ruler = drawn.Ruler;
        WidgetAppearance appearance = row.Appearance;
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
            : graduation.Marks.Map(mark => mark.Value(evaluated)).Filter(value => value >= low && value <= high).Strict();
        return ruler.Track.Located(evaluated, curve, marks).Map(frames => {
            Seq<(double Value, Plane Frame, Point3d At, Vector3d Across, bool Major)> placed = marks.Zip(frames, (value, frame) => (value, frame,
                moved * frame.Origin, Across(pipeline, moved, frame, ruler.Facing), labelsIndex.Exists(index => index == ticksIndex || Carries(ruler.Graduations[index], value, evaluated)))).Strict();
            Seq<double> sides = Sided(ruler.Side);
            return drawn with {
                Ticks = placed.Bind(mark => {
                    double length = mark.Major ? ruler.Major : between.Exists(rung => Carries(rung, mark.Value, evaluated)) ? ruler.Medium : ruler.Minor;
                    return sides.Map(side => new Line(mark.At, mark.At + mark.Across * side * length * perPoint));
                }).Strict(),
                Numbers = tickLabel.ToSeq().Bind(look => placed.Filter(static mark => mark.Major).Map(mark => new Caption(ruler,
                    new Readout(new ReadoutRun.Value(mark.Value, labels.Map(static label => label.Format).IfNone(graduation.Format))),
                    mark.At + mark.Across * sides.Head.IfNone(1d) * (ruler.Major + look.Style.Gap.IfNone(4d)) * perPoint,
                    ruler.AlignedLabels ? Some(moved * mark.Frame.XAxis) : None, look))).Strict(),
            };
        }).IfFail(drawn);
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
            { Flags: rhino_ruler_flags.faces_plane, Plane.ZAxis: var axis } => Vector3d.CrossProduct(moved * axis, moved * frame.XAxis),
            { Flags: rhino_ruler_flags.faces_normal } => moved * frame.YAxis,
            _ => Vector3d.CrossProduct(pipeline.Viewport.CameraDirection, moved * frame.XAxis),
        } switch {
            { Length: > 0d } across => across / across.Length,
            _ => Vector3d.Zero,
        };

    // --- [TEXT]

    private static Seq<Placement> Spaced(Option<ILookup<WidgetPart, Lettering>> spaced, Seq<Placement> rows)
        => spaced.Match(Some: held => rows.Map(row => row with { Spaced = Some(toSeq(held[row.Part]).Strict()) }), None: () => rows);

    [Description("Labels and ruler numbers share places by priority, then nearness. A plate reserves its area for its own words and those standing on it. A label moves when another free place saves more than its height")]
    private ILookup<WidgetPart, Lettering> Spaced(DisplayPipeline pipeline, RhinoViewport viewport, ViewportScreen screen, Seq<Placement> rows) {
        Option<ILookup<WidgetPart, Lettering>> before = pipeline.IsCapturing ? None : _spaced.Find(viewport.Id);
        (Point3d camera, Vector3d gaze) = (viewport.CameraLocation, viewport.CameraDirection);
        double dpi = pipeline.DpiScale * Presence.EffectiveScale;
        RectangleF room = new(PointF.Empty, screen.Port.Size);
        Transform model = pipeline.ModelTransform;
        Seq<(Line Line, RectangleF Box, double Weight)> lines = rows.Bind(row => Covers(screen, model * row.Model, row)).Strict();
        Seq<(Placement Row, Plate Plate)> plates = rows.Bind(row => row.Part.Primitives.Choose(primitive =>
            primitive is Primitive.Path { ScreenRectangle: true } path && (row.Appearance.Fill.Exists(static color => color.A > 0)
                || row.Appearance.Width > 0f && row.Appearance.Stroke.Exists(static color => color.A > 0))
                ? Projected(screen, viewport, model * row.Model, path, row.Appearance, 0f).Map(plate => (row, plate)) : None)).Strict();
        return toSeq(rows.Bind(row => row.Part.Primitives.Bind(primitive => primitive switch {
            Primitive.Label label => Seq(new Caption(label, label.Readout, row.Model * label.At.Value(row.Appearance.Scope),
                label.Along.Map(direction => row.Model * direction), row.Appearance)),
            Primitive.Ruler ruler => row.Rulers.Filter(held => ReferenceEquals(held.Ruler, ruler)).Bind(static held => held.Numbers),
            Primitive.Geometry or Primitive.Built or Primitive.Sector or Primitive.Path or Primitive.Shape or Primitive.Field or Primitive.Burst
                or Primitive.Inset or Primitive.Painting or Primitive.Image or Primitive.Object or Primitive.Grip or CameraPicture => [],
        }).Map(text => (Row: row, Text: text, At: model * text.At, Priority: text.Source is Primitive.Label label ? label.Priority : 0)))
                .OrderBy(held => (-(long)held.Priority, (held.At - camera) * gaze)))
            .Fold(Seq<(WidgetPart Part, Lettering Text)>(), (kept, next) => screen.Project(next.At)
                .Bind(root => Best(next.Row, next.Text, next.At, root, kept))
                .Map(best => kept.Add((next.Row.Part, best))).IfNone(kept))
            .ToLookup<(WidgetPart Part, Lettering Text), WidgetPart, Lettering>(static held => held.Part, static held => held.Text, System.Collections.Generic.ReferenceEqualityComparer.Instance);

        Option<Lettering> Best(Placement row, Caption text, Point3d at, Point2d root, Seq<(WidgetPart Part, Lettering Text)> taken) {
            double most = text.Source is Primitive.Ruler ruler ? double.Max(ruler.TickSpacing, text.Appearance.Style.Gap.IfNone(0d))
                : text.Source is Primitive.Label label ? label.Most : double.PositiveInfinity;
            Seq<LabelPlace> places = text.Source is Primitive.Label word ? word.Places.Filter(place => place.Cost <= most) : LabelPlace.On;
            Option<LabelPlace> previous = before.Bind(held => toSeq(held[row.Part]).Find(entry => ReferenceEquals(entry.Source, text.Source))).Map(static entry => entry.Place);
            Seq<Plate> obstacles = plates.Filter(panel => !ReferenceEquals(panel.Row.Part, row.Part)
                    && !row.Menu.Exists(menu => ReferenceEquals(panel.Row.Part, menu) || (panel.Row.Menu.Exists(other => ReferenceEquals(menu, other))
                        && ReferenceEquals(row.Part.Group.IfNone(row.Part), panel.Row.Part.Group.IfNone(panel.Row.Part))))
                    && !(panel.Row.Order < row.Order && panel.Row.Menu.IsNone && (row.Menu.IsSome || panel.Plate.Supports(viewport, screen, root, at))))
                .Map(static panel => panel.Plate);
            return Ranked.First(Options(viewport, screen, text.Text, at, places, text.Along.Map(axis => model * axis), text.Appearance, projected: Some(root))
                .Choose(option => {
                    RectangleF box = option.Placed.Bounds;
                    bool retained = previous.Exists(place => place == option.Place);
                    return Conversions.Present(room.Contains(box) && !taken.Exists(prior => box.IntersectsWith(prior.Text.Placed.Bounds)) && !obstacles.Exists(plate => plate.Meets(box)), option.Place.Cost)
                        .Map(cost => cost + lines.Filter(line => line.Box.IntersectsWith(box)).Sum(line => line.Weight * Within(line.Line, box)) / dpi)
                        .Filter(cost => cost <= most)
                        .Map(cost => (Text: new Lettering(text.Source, option.Place, option.Placed), Rank: (cost - (retained ? box.Height / dpi : 0d), !retained)));
                }), static entry => entry.Rank).Map(static entry => entry.Text);
        }

        static double Within(Line line, RectangleF box)
            => Intersection.LineBox(line, new BoundingBox(box.Left, box.Top, 0d, box.Right, box.Bottom, 0d), RhinoMath.ZeroTolerance, out Interval span)
                ? line.Length * double.Max(0d, double.Min(1d, span.Max) - double.Max(0d, span.Min)) : 0d;
    }

    private Seq<(Line Line, RectangleF Box, double Weight)> Covers(ViewportScreen screen, Transform moved, Placement row) {
        ScalarScope evaluated = row.Appearance.Scope;
        return row.Appearance.Style.Cover.Filter(weight => weight > 0d && row.Appearance.Pen.IsSome).ToSeq().Bind(weight => row.Part.Primitives.Bind(Rails)
            .Bind(static rail => rail.Zip(rail.Tail)).Choose(step =>
                from start in screen.Project(moved * step.First)
                from end in screen.Project(moved * step.Second)
                select (new Line(start.X, start.Y, 0d, end.X, end.Y, 0d), RectangleF.FromLTRB((float)double.Min(start.X, end.X), (float)double.Min(start.Y, end.Y),
                    (float)double.Max(start.X, end.X), (float)double.Max(start.Y, end.Y)), weight)));

        Seq<Seq<Point3d>> Rails(Primitive primitive) => primitive switch {
            Primitive.Path { ScreenRectangle: true } => [],
            Primitive.Path or Primitive.Sector => primitive.WithOutline(evaluated, _document.ModelAbsoluteTolerance, static outlines => outlines.Map(Rail).Strict(), Seq<Seq<Point3d>>()),
            Primitive.Ruler ruler => ruler.Track.OnCurve(evaluated, static curve => Fin.Succ<Seq<Seq<Point3d>>>([Rail(curve)])).IfFail(Seq<Seq<Point3d>>()),
            Primitive.Geometry { Value: Curve curve } => [Rail(curve)],
            Primitive.Geometry or Primitive.Built or Primitive.Shape or Primitive.Label or Primitive.Field or Primitive.Burst or Primitive.Inset or Primitive.Painting
                or Primitive.Image or Primitive.Object or Primitive.Grip or CameraPicture => [],
        };

        static Seq<Point3d> Rail(Curve curve)
            => (curve.TryGetPolyline(out Polyline through) ? toSeq(through) : Shares(Samples).Map(share => curve.PointAt(curve.Domain.ParameterAt(share)))).Strict();
    }

    private Seq<(LabelPlace Place, PlacedReadout Placed)> Options(RhinoViewport viewport, ViewportScreen screen, Readout readout, Point3d at,
        Seq<LabelPlace> places, Option<Vector3d> along, WidgetAppearance appearance, bool focused = false, Option<Point2d> projected = default)
        => places.IsEmpty ? [] : (from anchor in projected.IsSome ? projected : screen.Project(at)
                                  let format = RhinoQuantities.Of(viewport.ParentView?.Document ?? _document, Viewports.SpaceIn(Some(viewport)), coordinates: true)
                                  let angle = along.Bind(direction => screen.Project(at + direction)).Map(end => end - anchor)
                                      .Filter(static axis => !axis.IsTiny()).Map(static axis => (float)double.Ieee754Remainder(double.Atan2(axis.Y, axis.X), double.Pi)).IfNone(0f)
                                  let placeAt = readout.Placer(fonts, theme, appearance, format, anchor, radians: angle, focused: focused)
                                  select toSeq(places.OrderBy(static place => place.Cost)).Choose(place => placeAt(place).Map(placed => (Place: place, Placed: placed)))).IfNone([]);

    private Unit Lettered(DisplayPipeline pipeline, Readout readout, Point3d at, Seq<LabelPlace> places, Option<Vector3d> along,
        WidgetAppearance appearance, bool focused)
        => (from screen in Viewports.Screen(pipeline.Viewport)
            from found in Options(pipeline.Viewport, screen, readout, pipeline.ModelTransform * at, places,
                along.Map(direction => pipeline.ModelTransform * direction), appearance, focused)
                .Find(option => option.Placed.Bounds.IntersectsWith(new RectangleF(PointF.Empty, screen.Port.Size)))
            select found.Placed).Iter(placed => Lettered(pipeline, placed));

    private Unit Lettered(DisplayPipeline pipeline, PlacedReadout placed)
        => present(new Paintings.Asset.Label(placed.Key, placed.Draw), pipeline, Parent(placed.Raster, pipeline.Viewport.Bounds));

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
