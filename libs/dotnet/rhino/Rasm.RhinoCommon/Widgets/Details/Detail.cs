using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Rasm.Editing;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Viewport;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.Skia;
using Rasm.Skia.Styling;
using Rasm.Skia.Typography;
using Rhino.Display;
using Rhino.DocObjects;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Widgets.Details;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record DetailScale(double PointsPerUnit) {
    public Option<Graduation> Division { get; init; }
    public Option<StyleLength> MinimumSpacing { get; init; }

    internal Fin<(Graduation Division, double Length)> Graduated(Func<Fin<DocumentUnits>> units, double radius, SolvedTheme theme)
        => Division.Match(Some: Fin.Succ, None: () => units().Map(held => Graduation.Linear(held,
            MinimumSpacing.Map(spacing => (double)theme.Points(spacing)).IfNone(() => double.Min(theme.Points(Gap.Group), radius / 4d)) / PointsPerUnit)))
            .Map(division => (division, division.Step * PointsPerUnit));
}

public enum DetailCaption {
    Below,
    Above,
}

public sealed record Detail(Point3d Source, double Radius, Readout Title, params Seq<DetailMark> Marks) {
    private sealed record Recall(Func<Key, Option<Vector2d>> Prior, Func<Key, Vector2d, TimingCurve, Func<Vector2d, bool>, Vector2d> Glide) {
        internal static Recall Still { get; } = new(static _ => None, static (_, site, _, _) => site);
    }

    private sealed record Arrangement(RhinoViewport Viewport, DetailViewport Screen, SolvedTheme Theme, WidgetPresence Presence, ScalarScope Scope,
        QuantityFormat Format, Lazy<Fin<DocumentUnits>> Units, Lazy<Fin<Func<ColorBinding, Fin<Unicolour>>>> Palette);

    private static readonly WidgetStyle s_frame = new() { Reveal = WidgetReveal.Always, HaloWidth = 1d, OccludedOpacity = 1d };
    private static readonly DetailSiting s_siting = new() { Toward = Some(new Vector2d(0d, 1d)) };
    private static readonly ICache<(View Drawing, SolvedTheme Theme, float Side, float Dpi), DisplayImage.Pixels> s_pictures =
        new ConcurrentLruBuilder<(View, SolvedTheme, float, float), DisplayImage.Pixels>().WithCapacity(32).Build();

    public Option<DetailScale> Scale { get; init; }
    public Option<DetailDimensionStyle> Dimensions { get; init; }
    public DetailSiting Siting { get; init; } = s_siting;
    public ColorBinding Paper { get; init; } = WidgetStyleSheet.Ground;
    public TextFace Face { get; init; } = TextFace.Empty;
    public TextPaint TextPaint { get; init; } = TextPaint.Empty;
    public StyleLength CaptionGap { get; init; } = Gap.Float;
    public DetailCaption CaptionPlacement { get; init; } = DetailCaption.Above;
    public Seq<DetailCaption> CaptionPlacements { get; init; }
    public WidgetStyle Style { get; init; } = WidgetStyle.Empty;
    public WidgetStyle CaptionStyle { get; init; } = WidgetStyle.Empty;
    public WidgetStyleSheet StyleSheet { get; init; } = WidgetStyleSheet.Empty;
    public Option<WidgetStyle> Leader { get; init; }
    public Key Slot { get; init; } = new Key.Named(nameof(Detail));
    public Option<Curve> Clip { get; init; }
    public Option<Primitive.Inset.Model> Model { get; init; }
    public Func<DetailPlacement, Widget> Controls { get; init; } = static _ => Widget.Empty;

    private Option<Curve> Mask => Clip || Model.Bind(static model => model.Clip);

    public Fin<Widget> In(RhinoViewport? viewport, SolvedTheme theme, ScalarScope? scope = null)
        => Place(viewport, theme, scope).Map(static placed => placed.Map(static held => held.Widget).IfNone(Widget.Empty));

    public Fin<Widget> In<TState>(WidgetState<TState> widget, RhinoViewport? viewport, ScalarScope? scope = null) where TState : notnull
        => Place(widget, viewport, scope).Map(static placed => placed.Map(static held => held.Widget).IfNone(Widget.Empty));

    public Fin<Option<DetailPlacement>> Place(RhinoViewport? viewport, SolvedTheme theme, ScalarScope? scope = null)
        => Place([this], viewport, theme, scope).Map(static placed => placed.Head.Flatten());

    public Fin<Option<DetailPlacement>> Place<TState>(WidgetState<TState> widget, RhinoViewport? viewport, ScalarScope? scope = null) where TState : notnull
        => Place([this], widget, viewport, scope).Map(static placed => placed.Head.Flatten());

    public static Fin<Seq<Option<DetailPlacement>>> Place(Seq<Detail> details, RhinoViewport? viewport, SolvedTheme theme, ScalarScope? scope = null)
        => Arrange(details, viewport, theme, scope).Bind(static rows => rows.TraverseM(static row => row).As());

    public static Fin<Seq<Option<DetailPlacement>>> Place<TState>(Seq<Detail> details, WidgetState<TState> widget, RhinoViewport? viewport,
        ScalarScope? scope = null) where TState : notnull
        => Arrange(details, widget, viewport, scope).Bind(static rows => rows.TraverseM(static row => row).As());

    public static Fin<Seq<Fin<Option<DetailPlacement>>>> Arrange(Seq<Detail> details, RhinoViewport? viewport, SolvedTheme theme, ScalarScope? scope = null)
        => viewport is { } view ? Arrange(details, view, DetailViewport.Of(view), None, theme, WidgetPresence.Shown, scope ?? ScalarScope.Still, Recall.Still, [])
            : Absent(details);

    public static Fin<Seq<Fin<Option<DetailPlacement>>>> Arrange<TState>(Seq<Detail> details, WidgetState<TState> widget, RhinoViewport? viewport,
        ScalarScope? scope = null) where TState : notnull
        => viewport is { } view ? Arrange(details, widget, view, DetailViewport.Of(view), [], scope) : Absent(details);

    public static Fin<Seq<Fin<Option<DetailPlacement>>>> Arrange<TState>(Seq<Detail> details, WidgetState<TState> widget, RhinoViewport viewport,
        DetailViewport screen, Seq<SKRect> occupied = default, ScalarScope? scope = null) where TState : notnull
        => Arrange(details, widget, viewport, Some(screen), occupied, scope);

    private static Fin<Seq<Fin<Option<DetailPlacement>>>> Arrange<TState>(Seq<Detail> details, WidgetState<TState> widget, RhinoViewport viewport,
        Option<DetailViewport> screen, Seq<SKRect> occupied, ScalarScope? scope) where TState : notnull
        => details.IsEmpty || !widget.Presence.Visible ? Absent(details)
            : widget.Theme.ToFin(Fault.Of(RhinoReason.Missing, typeof(SolvedTheme)))
            .Bind(theme => Arrange(details, viewport, screen, Some(widget.Document), theme, widget.Presence, scope ?? ScalarScope.Still,
                new Recall(key => widget.Destination<DetailSite>(key).Map(static site => site.Offset),
                    (key, site, timing, admits) => widget.Sample(key, new DetailSite(site), timing, accepts: sample => admits(sample.Offset)).Value.Offset), occupied));

    private static Fin<Seq<Fin<Option<DetailPlacement>>>> Absent(Seq<Detail> details)
        => details.Map(static _ => Fin.Succ(Option<DetailPlacement>.None));

    private static Fin<Seq<Fin<Option<DetailPlacement>>>> Arrange(Seq<Detail> details, RhinoViewport viewport, Option<DetailViewport> observed,
        Option<Rhino.RhinoDoc> document, SolvedTheme theme, WidgetPresence presence, ScalarScope scope, Recall recall, Seq<SKRect> occupied)
        => details.IsEmpty ? Seq<Fin<Option<DetailPlacement>>>() :
           from doc in (document || Optional(viewport.ParentView?.Document)).ToFin(Fault.Of(RhinoReason.Missing, viewport.Id))
           from screen in observed.Filter(screen => screen.Id == viewport.Id).Map(screen => screen.Scaled(presence.EffectiveScale))
               .ToFin(Fault.Of(RhinoReason.Unavailable, viewport.Id))
           let space = Viewports.SpaceIn(viewport)
           let layout = new Arrangement(viewport, screen, theme, presence, scope, RhinoQuantities.Of(doc, space, coordinates: true),
               new Lazy<Fin<DocumentUnits>>(() => DocumentUnits.Read(doc, space).RunSafe()), new Lazy<Fin<Func<ColorBinding, Fin<Unicolour>>>>(Colors))
           let repeated = toHashSet(details.CountBy(static detail => detail.Slot).Where(static row => row.Value > 1).Select(static row => row.Key))
           select details.Fold((Details: Seq<Fin<Option<DetailPlacement>>>(), Reserved: occupied, Leaders: Seq<(Point2d From, Point2d To)>()), (held, detail) => {
               Fin<Option<DetailPlacement>> result = Try.lift(Fin<Option<DetailPlacement>> () =>
                   detail.Placed(layout, repeated.Contains(detail.Slot) ? Recall.Still : recall, held.Reserved, held.Leaders)).Run();
               return result.ToOption().Flatten().Map(accepted => (held.Details.Add(result),
                   held.Reserved + (accepted.Occupied + accepted.Destination).Distinct(), held.Leaders + accepted.Leader))
                   .IfNone((held.Details.Add(result), held.Reserved, held.Leaders));
           }).Details;

    private Fin<Option<DetailPlacement>> Placed(Arrangement layout, Recall recall, Seq<SKRect> accepted, Seq<(Point2d From, Point2d To)> leaders)
        => from valid in Fault.Unless(Source.IsValid && Radius is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, (Source, Radius))
           let physical = Radius * layout.Screen.Dpi
           let screen = layout.Screen.Port
           from placed in layout.Screen.ProjectVisible(Source).Filter(_ => physical >= 1d && (Mask.IsSome || 2d * physical <= int.Min(screen.Width, screen.Height)))
               .Traverse(origin => At(layout, recall, accepted, leaders, physical, origin)).As()
           select placed.Flatten();

    private Fin<Option<DetailPlacement>> At(Arrangement layout, Recall recall, Seq<SKRect> accepted, Seq<(Point2d From, Point2d To)> leaders,
        double physical, Point2d origin)
        => from outline in Mask.Traverse(curve => LensOutline.Of(curve, physical).ToFin(Fault.Of(RhinoReason.OutOfRange, curve))).As()
           from division in Scale.Filter(static scale => scale.PointsPerUnit is > 0d and < double.PositiveInfinity)
               .Traverse(scale => scale.Graduated(() => layout.Units.Value, Radius, layout.Theme)).As()
           from paint in layout.Palette.Value
           let footprint = new DetailFootprint(Radius, outline, default)
           let captioned = Captioned(layout, footprint.Body, division, paint)
           let key = DetailSiting.MotionKey(layout.Viewport.Id, Slot)
           let prior = recall.Prior(key)
           let field = Siting.Field(layout.Screen, layout.Theme, origin, footprint, accepted, leaders, LeaderRadius(layout, paint))
           let sites = (CaptionPlacements.IsEmpty ? Seq(CaptionPlacement) : CaptionPlacements).Distinct().Map(static (side, index) => (Side: side, Order: index))
               .Bind(choice => {
                   (Box2d box, Widget caption) = captioned(choice.Side);
                   DetailField measured = field with { Footprint = field.Footprint with { Caption = box } };
                   return measured.Fits(Siting.Seats, prior, Leader.IsSome).Map(seat => (Field: measured, Seat: seat, Caption: caption, choice.Order));
               })
           let site = DetailField.Best(sites, static row => row.Seat, layout.Theme.Points(Siting.Hold), static row => row.Order)
           from placed in site.Traverse(row => Present(layout, recall, key, row.Field, origin, row.Seat, row.Caption, paint)).As()
           select placed;

    private Fin<DetailPlacement> Present(Arrangement layout, Recall recall, Key key, DetailField field, Point2d origin, DetailField.Fit target, Widget caption,
        Func<ColorBinding, Fin<Unicolour>> paint)
        => from pixels in Pictures(layout, field.Footprint, paint)
           let site = recall.Glide(key, target.At, Siting.Glide, sample => Glides(field, sample, target.At, Radius, !target.Route.IsEmpty))
           let leader = site == target.At || target.Route.IsEmpty ? target.Route : field.Lead(site)
           from pose in DetailSiting.Placed(layout.Viewport, layout.Screen, Slot, Source, origin, field, site, target.At, leader)
           let controls = Controls(pose)
           select pose with {
               Widget = (Led(leader) + Framed(pixels, pose.Anchor, layout.Presence.EffectiveScale) + pose.Place(caption) + controls)
               .Styled(StyleSheet).In(layout.Viewport)
           };

    private static bool Glides(DetailField field, Vector2d sample, Vector2d target, double radius, bool linked) {
        Vector2d delta = target - sample;
        int steps = delta.Length is > 0d and < double.PositiveInfinity and var distance
            ? (int)double.Clamp(double.Ceiling(distance / double.Max(1d, radius / 2d)), 1d, 8d) : 1;
        return Enumerable.Sequence(0, steps - 1, 1).All(index => {
            Vector2d at = sample + delta * ((double)index / steps);
            return field.Admits(at) && (!linked || !field.Lead(at).IsEmpty);
        });
    }

    private static Fin<Func<ColorBinding, Fin<Unicolour>>> Colors()
        => from palette in RhinoTheme.HostPalette.RunSafe()
           let read = new Func<ThemeKey, Fin<Unicolour>>(key => palette.Find(key).ToFin(Fault.Of(RhinoReason.Missing, key)))
           from ground in read(RhinoTheme.ViewportBackground)
           select new Func<ColorBinding, Fin<Unicolour>>(binding => RhinoTheme.Resolved(binding, read, ground, 0d));

    private Fin<DisplayImage.Pixels> Pictures(Arrangement layout, DetailFootprint footprint, Func<ColorBinding, Fin<Unicolour>> paint)
        => new DetailSheet(Radius, footprint.Outline, layout.Theme, Face, TextPaint, paint, layout.Format, layout.Scope)
            .Drawn(Paper, Marks.Bind(mark => mark.Drafted(Radius, layout.Screen.Dpi, Dimensions)), Model.IsNone)
            .Bind(drawing => {
                (View Drawing, SolvedTheme Theme, float Side, float Dpi) key = (drawing, layout.Theme, (float)(2d * Radius), (float)layout.Screen.Dpi);
                return s_pictures.TryGet(key, out DisplayImage.Pixels? cached) ? cached
                    : ModelStyles.Picture(layout.Theme, layout.Theme.Host.Shaping, drawing, new SKSize(key.Side, key.Side), Some(key.Dpi)).RunSafe()
                        .Map(pixels => {
                            s_pictures.AddOrUpdate(key, pixels);
                            return pixels;
                        });
            });

    private WidgetStyle ResolvedStyle(Arrangement layout, WidgetRole role, WidgetStyle style)
        => WidgetStyleSheet.Base.Combine(StyleSheet).Combine(layout.Presence.StyleSheet)[role, None].Combine(style);

    private static WidgetStyle LeaderStyle(WidgetStyle style) => new WidgetStyle { Reveal = WidgetReveal.Always }.Combine(style);

    private double LeaderRadius(Arrangement layout, Func<ColorBinding, Fin<Unicolour>> paint)
        => Leader.Bind(style => ResolvedStyle(layout, WidgetRole.Trace, LeaderStyle(style)).Painted(layout.Scope, paint, layout.Screen.Dpi).Pen)
            .Map(pen => (pen.Thickness / 2d + pen.HaloThickness) / layout.Screen.Dpi)
            .Filter(double.IsFinite)
            .IfNone(0d);

    private Widget Led(Seq<Vector2d> path)
        => (from style in Leader
            where !path.IsEmpty
            select new Widget(new WidgetPart(new Primitive.Path(path.Map(static at => (ScalarPoint)new Point3d(at.X, at.Y, 0d)))) {
                Role = WidgetRole.Trace,
                Frame = new PartFrame.Facing(Source),
                Style = LeaderStyle(style),
            })).IfNone(Widget.Empty);

    private WidgetPart Framed(DisplayImage.Pixels pixels, Point3d at, double scale)
        => new(Model.Match<Primitive>(
            Some: model => model with {
                Anchor = Some<ScalarPoint>(at),
                Radius = Radius,
                Places = LabelPlace.On,
                Annotations = Some(pixels),
                Clip = Mask,
                Zoom = model.Camera is InsetCamera.Planar ? model.Zoom : model.Zoom * scale,
                Camera = model.Camera is InsetCamera.Fitted fit ? fit with { Minimum = fit.Minimum * scale } : model.Camera,
            },
            None: () => new Primitive.Inset.Pixels(at, 1d, Radius, pixels, UnitPoint.Center) { Places = LabelPlace.On, Clip = Clip })) {
            HoverInstance = Some(Slot), Style = s_frame.Combine(Style),
        };

    private Func<DetailCaption, (Box2d Box, Widget Widget)> Captioned(Arrangement layout, Box2d body, Option<(Graduation Division, double Length)> division,
        Func<ColorBinding, Fin<Unicolour>> paint) {
        SolvedTheme theme = layout.Theme;
        SolvedType type = theme.Typed(TypeRole.Note);
        TextFace face = type.Face.Combine(Face);
        float size = face.Size.IfNone(type.Size);
        double gap = theme.Points(Gap.Row);
        WidgetStyle letters = new WidgetStyle {
            Reveal = WidgetReveal.Always, Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0d),
            Face = face.Family, FontSize = Some<Scalar>(size), Weight = face.Weight.Map(static weight => (Font.FontWeight)((int)weight / 100)),
            Slant = face.Italic.Map(static italic => italic ? Font.FontStyle.Italic : Font.FontStyle.Upright),
            Stretch = face.Width.Map(static width => (Font.FontStretch)(int)width), Tracking = face.LetterSpacing.IfNone(0f) + (double)type.Tracking * size,
            Gap = 0d, Inset = Vector2d.Zero,
        }.Combine(CaptionStyle);
        WidgetStyle measuredStyle = ResolvedStyle(layout, WidgetRole.Measure, letters);
        double dpi = layout.Screen.Dpi;
        WidgetAppearance appearance = measuredStyle.Painted(layout.Scope, paint, dpi);
        double clearance = 2d * theme.Points(Siting.Clearance);
        double room = layout.Screen.Port.Width / dpi - clearance;
        double vertical = layout.Screen.Port.Height / dpi - clearance - body.Y.Length - theme.Points(CaptionGap);
        Box2d title = Measured(Title);
        double tick = double.Min(gap, measuredStyle.FontSize.Map(font => font.Value(layout.Scope)).IfNone(size) / 2d);
        Option<(Readout Text, Box2d Ink, double Width, double Length)> ruler =
            from scale in division
            where scale.Length is > 0d and < double.PositiveInfinity
            let text = Readout.Of(scale.Division.Step, scale.Division.Format)
            let measured = Measured(text)
            let span = measured.X.Length + scale.Length + gap
            where !measured.IsEmpty && span <= double.Min(2d * Radius, room)
            let stacked = !title.IsEmpty && title.X.Length + gap + span > room
            where !stacked || title.Y.Length + gap + double.Max(measured.Y.Length, tick) <= vertical
            select (Text: text, Ink: measured, Width: span, scale.Length);
        double rulerWidth = ruler.Map(static scale => scale.Width).IfNone(0d);
        double rulerHeight = ruler.Map(scale => double.Max(scale.Ink.Y.Length, tick)).IfNone(0d);
        double separation = !title.IsEmpty && ruler.IsSome ? gap : 0d;
        double across = title.X.Length + separation + rulerWidth;
        bool stack = across > room && separation > 0d;
        double width = stack ? double.Max(title.X.Length, rulerWidth) : across;
        double height = stack ? title.Y.Length + separation + rulerHeight : double.Max(title.Y.Length, rulerHeight);
        return Placed;

        (Box2d Box, Widget Widget) Placed(DetailCaption side) {
            double sign = side switch { DetailCaption.Above => 1d, DetailCaption.Below => -1d };
            double near = (sign > 0d ? body.Y.T1 : -body.Y.T0) + theme.Points(CaptionGap);
            double center = near + height / 2d;
            double titleY = sign * (stack ? near + title.Y.Length / 2d : center);
            double rulerY = sign * (stack ? near + height - rulerHeight / 2d : center);
            double titleX = stack ? 0d : (title.X.Length - width) / 2d;
            double rulerRight = (stack ? rulerWidth : width) / 2d;
            Widget titlePart = title.IsEmpty ? Widget.Empty : Label(Title, title, titleX, titleY);
            Widget rulerPart = ruler.Map(scale => {
                double end = rulerRight - scale.Ink.X.Length - gap;
                double start = end - scale.Length;
                return new Widget(Label(scale.Text, scale.Ink, rulerRight - scale.Ink.X.Length / 2d, rulerY),
                    new WidgetPart(new Primitive.Path(new Point3d(start, rulerY + tick / 2d, 0d), new Point3d(start, rulerY - tick / 2d, 0d),
                        new Point3d(end, rulerY - tick / 2d, 0d), new Point3d(end, rulerY + tick / 2d, 0d))) {
                        Role = WidgetRole.Trace,
                        Style = letters with { Stroke = letters.Stroke | letters.Ink, OccludedOpacity = 1d },
                    });
            }).IfNone(Widget.Empty);
            Interval up = sign > 0d ? new Interval(near, near + height) : new Interval(-near - height, -near);
            return (width > 0d && height > 0d ? new Box2d(new Interval(-width / 2d, width / 2d), up) : default, titlePart + rulerPart);
        }

        WidgetPart Label(Readout text, Box2d ink, double x, double y)
            => new(new Primitive.Label(text, new Point3d(x - ink.X.Mid, y - ink.Y.Mid, 0d)) { Priority = int.MaxValue }) { Role = WidgetRole.Measure, Style = letters };

        Box2d Measured(Readout readout) => readout.Place(theme.Host.Shaping, Some(theme), appearance, layout.Format, Point2d.Origin, LabelPlace.On[0])
            .Map(placed => new Box2d(new Interval(placed.Raster.Left / dpi, placed.Raster.Right / dpi),
                new Interval(-placed.Raster.Bottom / dpi, -placed.Raster.Top / dpi))).IfNone(default(Box2d));
    }
}
