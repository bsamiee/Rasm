using System.Numerics;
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
using Rasm.Skia.Figures;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Motion;
using Rasm.Skia.Styling;
using Rasm.Skia.Text;
using Rasm.Typography;
using Rhino.Display;
using Rhino.DocObjects;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Widgets.Callouts;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record CalloutScale(double PointsPerUnit) {
    public Option<Graduation> Division { get; init; }
    public Option<StyleLength> MinimumSpacing { get; init; }

    internal Fin<(Graduation Division, double Length)> Graduated(Func<Fin<DocumentUnits>> units, double radius, SolvedTheme theme)
        => Division.Match(Some: Fin.Succ, None: () => units().Map(held => Graduation.Linear(held,
            MinimumSpacing.Map(spacing => (double)theme.Points(spacing)).IfNone(() => double.Min(theme.Points(Gap.Group), radius / 4d)) / PointsPerUnit)))
            .Map(division => (division, division.Step * PointsPerUnit));
}

public enum CalloutCaption {
    Below,
    Above,
}

public sealed record Callout(Point3d Source, double Radius, Readout Title, params Seq<CalloutMark> Marks) {
    private sealed record Recall(Func<Key, Option<Vector2d>> Prior, Func<Key, Vector2d, TimingCurve, Func<Vector2d, bool>, Vector2d> Glide) {
        internal static Recall Still { get; } = new(static _ => None, static (_, site, _, _) => site);
    }

    private sealed record Arrangement(RhinoViewport Viewport, CalloutViewport Screen, SolvedTheme Theme, WidgetPresence Presence, ScalarScope Scope,
        QuantityFormat Format, Lazy<Fin<DocumentUnits>> Units, Lazy<Fin<Func<ColorBinding, Fin<Unicolour>>>> Palette);

    private static readonly WidgetStyle s_frame = new() { Reveal = WidgetReveal.Always, HaloWidth = 1d, OccludedOpacity = 1d };
    private static readonly CalloutSiting s_siting = new() { Toward = Some(new Vector2d(0d, 1d)) };
    private static readonly ICache<(View Drawing, SolvedTheme Theme, float Side, float Dpi), DisplayImage.Pixels> s_pictures =
        new ConcurrentLruBuilder<(View, SolvedTheme, float, float), DisplayImage.Pixels>().WithCapacity(32).Build();

    public Option<CalloutScale> Scale { get; init; }
    public Option<CalloutDimensionStyle> Dimensions { get; init; }
    public CalloutSiting Siting { get; init; } = s_siting;
    public ColorBinding Paper { get; init; } = ColorBinding.Ground;
    public TextStyle TextStyle { get; init; } = TextStyle.Empty;
    public TextPaint TextPaint { get; init; } = TextPaint.Empty;
    public StyleLength CaptionGap { get; init; } = Gap.Float;
    public CalloutCaption CaptionPlacement { get; init; } = CalloutCaption.Above;
    public Seq<CalloutCaption> CaptionPlacements { get; init; }
    public WidgetStyle Style { get; init; } = WidgetStyle.Empty;
    public WidgetStyle CaptionStyle { get; init; } = WidgetStyle.Empty;
    public WidgetStyleSheet StyleSheet { get; init; } = WidgetStyleSheet.Empty;
    public Option<WidgetStyle> Leader { get; init; }
    public Key Slot { get; init; } = new Key.Named(nameof(Callout));
    public Option<Curve> Clip { get; init; }
    public Option<Primitive.Inset.Model> Model { get; init; }
    public Func<CalloutPlacement, Widget> Controls { get; init; } = static _ => Widget.Empty;

    private Option<Curve> Mask => Clip || Model.Bind(static model => model.Clip);

    public Fin<Widget> In(RhinoViewport? viewport, SolvedTheme theme, ScalarScope? scope = null)
        => Place(viewport, theme, scope).Map(static placed => placed.Map(static held => held.Widget).IfNone(Widget.Empty));

    public Fin<Widget> In<TState>(WidgetState<TState> widget, RhinoViewport? viewport, ScalarScope? scope = null) where TState : notnull
        => Place(widget, viewport, scope).Map(static placed => placed.Map(static held => held.Widget).IfNone(Widget.Empty));

    public Fin<Option<CalloutPlacement>> Place(RhinoViewport? viewport, SolvedTheme theme, ScalarScope? scope = null)
        => Place([this], viewport, theme, scope).Map(static placed => placed.Head.Flatten());

    public Fin<Option<CalloutPlacement>> Place<TState>(WidgetState<TState> widget, RhinoViewport? viewport, ScalarScope? scope = null) where TState : notnull
        => Place([this], widget, viewport, scope).Map(static placed => placed.Head.Flatten());

    public static Fin<Seq<Option<CalloutPlacement>>> Place(Seq<Callout> callouts, RhinoViewport? viewport, SolvedTheme theme, ScalarScope? scope = null)
        => Arrange(callouts, viewport, theme, scope).Bind(static rows => rows.TraverseM(static row => row).As());

    public static Fin<Seq<Option<CalloutPlacement>>> Place<TState>(Seq<Callout> callouts, WidgetState<TState> widget, RhinoViewport? viewport,
        ScalarScope? scope = null) where TState : notnull
        => Arrange(callouts, widget, viewport, scope).Bind(static rows => rows.TraverseM(static row => row).As());

    public static Fin<Seq<Fin<Option<CalloutPlacement>>>> Arrange(Seq<Callout> callouts, RhinoViewport? viewport, SolvedTheme theme, ScalarScope? scope = null)
        => viewport is { } view ? Arrange(callouts, view, CalloutViewport.Of(view), None, theme, WidgetPresence.Shown, scope ?? ScalarScope.Still, Recall.Still, [])
            : Absent(callouts);

    public static Fin<Seq<Fin<Option<CalloutPlacement>>>> Arrange<TState>(Seq<Callout> callouts, WidgetState<TState> widget, RhinoViewport? viewport,
        ScalarScope? scope = null) where TState : notnull
        => viewport is { } view ? Arrange(callouts, widget, view, CalloutViewport.Of(view), [], scope) : Absent(callouts);

    public static Fin<Seq<Fin<Option<CalloutPlacement>>>> Arrange<TState>(Seq<Callout> callouts, WidgetState<TState> widget, RhinoViewport viewport,
        CalloutViewport screen, Seq<SKRect> occupied = default, ScalarScope? scope = null) where TState : notnull
        => Arrange(callouts, widget, viewport, Some(screen), occupied, scope);

    private static Fin<Seq<Fin<Option<CalloutPlacement>>>> Arrange<TState>(Seq<Callout> callouts, WidgetState<TState> widget, RhinoViewport viewport,
        Option<CalloutViewport> screen, Seq<SKRect> occupied, ScalarScope? scope) where TState : notnull
        => callouts.IsEmpty || !widget.Presence.Visible ? Absent(callouts)
            : widget.Theme.ToFin(Fault.Of(RhinoReason.Missing, typeof(SolvedTheme)))
            .Bind(theme => Arrange(callouts, viewport, screen, Some(widget.Document), theme, widget.Presence, scope ?? ScalarScope.Still,
                new Recall(key => widget.Destination<CalloutSite>(key).Map(static site => site.Offset),
                    (key, site, timing, admits) => widget.Sample(key, new CalloutSite(site), timing, accepts: sample => admits(sample.Offset)).Value.Offset), occupied));

    private static Fin<Seq<Fin<Option<CalloutPlacement>>>> Absent(Seq<Callout> callouts)
        => callouts.Map(static _ => Fin.Succ(Option<CalloutPlacement>.None));

    private static Fin<Seq<Fin<Option<CalloutPlacement>>>> Arrange(Seq<Callout> callouts, RhinoViewport viewport, Option<CalloutViewport> observed,
        Option<Rhino.RhinoDoc> document, SolvedTheme theme, WidgetPresence presence, ScalarScope scope, Recall recall, Seq<SKRect> occupied)
        => callouts.IsEmpty ? Seq<Fin<Option<CalloutPlacement>>>() :
           from doc in (document || Optional(viewport.ParentView?.Document)).ToFin(Fault.Of(RhinoReason.Missing, viewport.Id))
           from screen in observed.Filter(screen => screen.Id == viewport.Id).Map(screen => screen.Scaled(presence.EffectiveScale))
               .ToFin(Fault.Of(RhinoReason.Unavailable, viewport.Id))
           let space = Viewports.SpaceIn(viewport)
           let layout = new Arrangement(viewport, screen, theme, presence, scope, RhinoQuantities.Of(doc, space, coordinates: true),
               new Lazy<Fin<DocumentUnits>>(() => DocumentUnits.Read(doc, space).RunSafe()), new Lazy<Fin<Func<ColorBinding, Fin<Unicolour>>>>(Colors))
           let repeated = toHashSet(callouts.CountBy(static callout => callout.Slot).Where(static row => row.Value > 1).Select(static row => row.Key))
           select callouts.Fold((Callouts: Seq<Fin<Option<CalloutPlacement>>>(), Reserved: occupied, Leaders: Seq<(Point2d From, Point2d To)>()), (held, callout) => {
               Fin<Option<CalloutPlacement>> result = Try.lift(Fin<Option<CalloutPlacement>> () =>
                   callout.Placed(layout, repeated.Contains(callout.Slot) ? Recall.Still : recall, held.Reserved, held.Leaders)).Run();
               return result.ToOption().Flatten().Map(accepted => (held.Callouts.Add(result),
                   held.Reserved + (accepted.Occupied + accepted.Destination).Distinct(), held.Leaders + accepted.Leader))
                   .IfNone((held.Callouts.Add(result), held.Reserved, held.Leaders));
           }).Callouts;

    private Fin<Option<CalloutPlacement>> Placed(Arrangement layout, Recall recall, Seq<SKRect> accepted, Seq<(Point2d From, Point2d To)> leaders)
        => from valid in Fault.Unless(Source.IsValid && Radius is > 0d and < double.PositiveInfinity, RhinoReason.OutOfRange, (Source, Radius))
           let physical = Radius * layout.Screen.Dpi
           let screen = layout.Screen.Port
           from placed in layout.Screen.ProjectVisible(Source).Filter(_ => physical >= 1d && (Mask.IsSome || 2d * physical <= int.Min(screen.Width, screen.Height)))
               .Traverse(origin => At(layout, recall, accepted, leaders, physical, origin)).As()
           select placed.Flatten();

    private Fin<Option<CalloutPlacement>> At(Arrangement layout, Recall recall, Seq<SKRect> accepted, Seq<(Point2d From, Point2d To)> leaders,
        double physical, Point2d origin)
        => from outline in Mask.Traverse(curve => LensOutline.Of(curve, physical).ToFin(Fault.Of(RhinoReason.OutOfRange, curve))).As()
           from division in Scale.Filter(static scale => scale.PointsPerUnit is > 0d and < double.PositiveInfinity)
               .Traverse(scale => scale.Graduated(() => layout.Units.Value, Radius, layout.Theme)).As()
           from paint in layout.Palette.Value
           let footprint = new CalloutFootprint(Radius, outline, default)
           let captioned = Captioned(layout, footprint.Body, division, paint)
           let key = CalloutSiting.MotionKey(layout.Viewport.Id, Slot)
           let prior = recall.Prior(key)
           let field = Siting.Field(layout.Screen, layout.Theme, origin, footprint, accepted, leaders, LeaderRadius(layout, paint))
           let sites = (CaptionPlacements.IsEmpty ? Seq(CaptionPlacement) : CaptionPlacements).Distinct().Map(static (side, index) => (Side: side, Order: index))
               .Bind(choice => {
                   (Box2d box, Widget caption) = captioned(choice.Side);
                   CalloutField measured = field with { Footprint = field.Footprint with { Caption = box } };
                   return measured.Fits(Siting.Seats, prior, Leader.IsSome).Map(seat => (Field: measured, Seat: seat, Caption: caption, choice.Order));
               })
           let site = CalloutField.Best(sites, static row => row.Seat, layout.Theme.Points(Siting.Hold), static row => row.Order)
           from placed in site.Traverse(row => Present(layout, recall, key, row.Field, origin, row.Seat, row.Caption, paint)).As()
           select placed;

    private Fin<CalloutPlacement> Present(Arrangement layout, Recall recall, Key key, CalloutField field, Point2d origin, CalloutField.Fit target, Widget caption,
        Func<ColorBinding, Fin<Unicolour>> paint)
        => from pixels in Pictures(layout, field.Footprint, paint)
           let site = recall.Glide(key, target.At, Siting.Glide, sample => Glides(field, sample, target.At, Radius, !target.Route.IsEmpty))
           let leader = site == target.At || target.Route.IsEmpty ? target.Route : field.Lead(site)
           from pose in CalloutSiting.Placed(layout.Viewport, layout.Screen, Slot, Source, origin, field, site, target.At, leader)
           let controls = Controls(pose)
           select pose with {
               Widget = (Led(leader) + Framed(pixels, pose.Anchor, layout.Presence.EffectiveScale) + pose.Place(caption) + controls)
               .Styled(StyleSheet).In(layout.Viewport)
           };

    private static bool Glides(CalloutField field, Vector2d sample, Vector2d target, double radius, bool linked) {
        Vector2d delta = target - sample;
        int steps = delta.Length is > 0d and < double.PositiveInfinity and var distance
            ? (int)double.Clamp(double.Ceiling(distance / double.Max(1d, radius / 2d)), 1d, 8d) : 1;
        return Enumerable.Sequence(0, steps - 1, 1).All(index => {
            Vector2d at = sample + delta * ((double)index / steps);
            return field.Admits(at) && (!linked || !field.Lead(at).IsEmpty);
        });
    }

    private static Fin<Func<ColorBinding, Fin<Unicolour>>> Colors()
        => RhinoTheme.HostPalette.RunSafe().Map(static palette => new Func<ColorBinding, Fin<Unicolour>>(binding => binding.Resolved(palette)));

    private Fin<DisplayImage.Pixels> Pictures(Arrangement layout, CalloutFootprint footprint, Func<ColorBinding, Fin<Unicolour>> paint)
        => new CalloutSheet(Radius, footprint.Outline, layout.Theme, TextStyle, TextPaint, paint, layout.Format, layout.Scope)
            .Drawn(Paper, Marks.Bind(mark => mark.Drafted(Radius, layout.Screen.Dpi, Dimensions)), Model.IsNone)
            .Bind(drawing => {
                (View Drawing, SolvedTheme Theme, float Side, float Dpi) key = (drawing, layout.Theme, (float)(2d * Radius), (float)layout.Screen.Dpi);
                return s_pictures.TryGet(key, out DisplayImage.Pixels? cached) ? cached
                    : ModelStyles.Picture(layout.Theme, drawing, new SKSize(key.Side, key.Side), Some(key.Dpi)).RunSafe()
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

    private Func<CalloutCaption, (Box2d Box, Widget Widget)> Captioned(Arrangement layout, Box2d body, Option<(Graduation Division, double Length)> division,
        Func<ColorBinding, Fin<Unicolour>> paint) {
        SolvedTheme theme = layout.Theme;
        SolvedType type = theme.Typed(TypeRole.Note);
        TextStyle textStyle = type.TextStyle.Combine(TextStyle);
        float size = textStyle.Size.IfNone(type.Size);
        double gap = theme.Points(Gap.Row);
        WidgetStyle letters = new WidgetStyle {
            Reveal = WidgetReveal.Always, Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0d),
            Face = textStyle.Family, FontSize = Some<Scalar>(size), Weight = textStyle.Weight.Map(static weight => (Font.FontWeight)((int)weight / 100)),
            Slant = textStyle.Italic.Map(static italic => italic ? Font.FontStyle.Italic : Font.FontStyle.Upright),
            Stretch = textStyle.Width.Map(static width => (Font.FontStretch)(int)width), Tracking = textStyle.LetterSpacing.IfNone(0f) + (double)type.Tracking * size,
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

        (Box2d Box, Widget Widget) Placed(CalloutCaption side) {
            double sign = side switch { CalloutCaption.Above => 1d, CalloutCaption.Below => -1d };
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

        Box2d Measured(Readout readout) => readout.Place(theme.Host.Fonts, Some(theme), appearance, layout.Format, Point2d.Origin, LabelPlace.On[0])
            .Map(placed => new Box2d(new Interval(placed.Raster.Left / dpi, placed.Raster.Right / dpi),
                new Interval(-placed.Raster.Bottom / dpi, -placed.Raster.Top / dpi))).IfNone(default(Box2d));
    }
}

internal sealed record CalloutSheet(double Radius, Option<LensOutline> Outline, SolvedTheme Theme, TextStyle TextStyle, TextPaint TextPaint, Func<ColorBinding, Fin<Unicolour>> Color,
    QuantityFormat Format, ScalarScope Scope) {
    private readonly record struct OrientedBox(Point2d Center, Vector2d Along, Vector2d Normal, double HalfWidth, double HalfHeight) {
        internal double Overlap(OrientedBox other) {
            Vector2d delta = other.Center - Center;
            (double aX, double aY) = (AxisOverlap(delta, other, Along), AxisOverlap(delta, other, Normal));
            (double bX, double bY) = (AxisOverlap(delta, other, other.Along), AxisOverlap(delta, other, other.Normal));
            return aX > 0d && aY > 0d && bX > 0d && bY > 0d ? double.Min(aX * aY, bX * bY) : 0d;
        }

        private double AxisOverlap(Vector2d delta, OrientedBox other, Vector2d axis)
            => Extent(axis) + other.Extent(axis) - double.Abs(delta * axis);

        private double Extent(Vector2d axis)
            => HalfWidth * double.Abs(Along * axis) + HalfHeight * double.Abs(Normal * axis);
    }

    private static readonly StyleRole s_paper = new();
    private static readonly StyleRole s_traced = new();
    private static readonly StyleRole s_lettered = new();

    internal static SKSize LetterSize(TextLayout text) {
        (SKSize advance, SKRect painted) = (text.Size, text.Bounds);
        return text.InkBounds.IsEmpty ? SKSize.Empty : new SKSize(advance.Width + 2f * float.Max(-painted.Left, painted.Right - advance.Width),
            advance.Height + 2f * float.Max(-painted.Top, painted.Bottom - advance.Height));
    }

    // --- [DRAWING]

    internal Fin<View> Drawn(ColorBinding paper, Seq<CalloutMark> marks, bool groundShown)
        => from ground in Color(paper)
           from range in AxisRange.Validated(-(float)Radius, (float)Radius)
           from side in StyleLength.Validated((float)(2d * Radius))
           let drafted = marks.Strict()
           from pins in drafted.Filter(static mark => mark is not CalloutMark.Label).Traverse(Pin).As()
           from labels in toSeq(drafted.Choose(static mark => mark is CalloutMark.Label label ? Some(label) : None)
                   .OrderByDescending(static label => label.Priority))
               .FoldM(Seq<(Positioned Pin, OrientedBox Bounds)>(),
                   (held, label) => Color(label.Ink).Map(ink => Lettered(label, ink, ground, held).Fold(held, static (all, placed) => all.Add(placed)))).As()
           select (View)new View.Plotted(new PlotPlane.Cartesian(range, range), pins.Somes() + labels.Map(static label => label.Pin)) {
               Width = new Sizing.Fixed(side), Height = new Sizing.Fixed(side),
               Style = Styled(s_paper, groundShown ? ViewStyle.Unpainted with { Fills = Seq<Paint>(new Paint.Solid(new ColorValue.Fixed(ground))) } : ViewStyle.Unpainted),
           };

    private Fin<Option<Positioned>> Pin(CalloutMark mark)
        => mark switch {
            CalloutMark.Path path when !path.Through.IsEmpty && path.Through.ForAll(static point => point.IsValid)
                && path.Width is >= 0d and < double.PositiveInfinity
                => from stroke in path.Width > 0d ? Color(path.Stroke).Map(Some) : Option<Unicolour>.None
                   from fill in path.Fill.Traverse(Color).As()
                   from hatch in path.Hatch
                       .Filter(held => held.Pitch is > 0d and < double.PositiveInfinity && held.Width is > 0d and < double.PositiveInfinity && double.IsFinite(path.HatchAngle))
                       .Traverse(held => Color(held.Ink).Bind(ink => Paint.Hatch.Lines(
                           new ColorValue.Fixed(ink), (float)double.RadiansToDegrees(path.HatchAngle), (float)(held.Pitch / double.Sqrt(2d)), (float)held.Width))).As()
                   from dash in path.Dash
                       .Filter(held => path.Width > 0d && !held.Lengths.IsEmpty)
                       .Traverse(held => PathEffect.Dash.Validated(held.Cycle.Map(length => (float)(length / path.Width))).Map(static fitted => fitted with { Fits = true })).As()
                   from width in StyleLength.Validated((float)path.Width)
                   let holes = path.Holes.Filter(static hole => !hole.IsEmpty && hole.ForAll(static point => point.IsValid))
                   select stroke.IsSome || fill.IsSome || hatch.IsSome
                       ? Some(Traced(new Rasm.Skia.Figures.Figure.Path(path.Through.Map(At)) {
                           Closed = path.Closed || fill.IsSome || hatch.IsSome || !holes.IsEmpty,
                           Holes = holes.Map(static hole => hole.Map(At)),
                           Interpolation = path.Interpolation,
                       }, ViewStyle.Unpainted with {
                           Strokes = stroke.Map(color => new Stroke(new ColorValue.Fixed(color)) {
                               Cap = path.Cap,
                               Join = path.Join,
                               Patterns = dash.Map(static held => Seq<PathEffect>(held)).ToSeq(),
                           }).ToSeq(),
                           Fills = fill.Map(static color => (Paint)new Paint.Solid(new ColorValue.Fixed(color))).ToSeq()
                               + hatch.Map(static held => (Paint)held).ToSeq(),
                           Lengths = [(LengthProperty.Stroke, width)],
                       }))
                       : None,
            CalloutMark.Dot dot when dot.Center.IsValid && dot.Radius is > 0d and < double.PositiveInfinity
                => from color in Color(dot.Color)
                   from diameter in StyleLength.Validated((float)(2d * dot.Radius))
                   select Some(Traced(new Rasm.Skia.Figures.Figure.Points([At(dot.Center)]), ViewStyle.Unpainted with {
                       Strokes = Seq(new Stroke(new ColorValue.Fixed(color))),
                       Lengths = [(LengthProperty.Stroke, diameter)],
                   })),
            CalloutMark.Path or CalloutMark.Dot or CalloutMark.Label or CalloutMark.Dimension or CalloutMark.Angular or CalloutMark.Graduated or CalloutMark.Grid => Option<Positioned>.None,
        };

    // --- [LETTERING]

    private Option<(Positioned Pin, OrientedBox Bounds)> Lettered(CalloutMark.Label mark, Unicolour ink, Unicolour paper, Seq<(Positioned Pin, OrientedBox Bounds)> occupied) {
        string text = mark.Text.Written(Format, Scope);
        SolvedType type = Theme.Typed(TypeRole.Note);
        TextStyle authored = TextStyle.Tabular.Combine(TextStyle).Combine(mark.TextStyle);
        TextStyle textStyle = type.TextStyle.Combine(authored);
        TextPaint lettering = TextPaint.Combine(mark.TextPaint);
        float size = authored.Size.IfNone((float)mark.Size);
        return mark.Center.IsValid && double.IsFinite(mark.Angle) && size is > 0f and < float.PositiveInfinity && !string.IsNullOrWhiteSpace(text)
            ? Placed()
            : None;

        Option<(Positioned Pin, OrientedBox Bounds)> Placed() {
            float stem = Theme.Stem;
            float halo = float.Max(0f, lettering.Halo.Map(static halo => halo.Width + halo.Blur).IfNone(stem));
            TextStyle measured = textStyle with { Size = size, LetterSpacing = textStyle.LetterSpacing.IfNone(0f) + type.Tracking * size };
            SKSize extent = LetterSize(Theme.Host.Fonts.Layout([text], measured, Format.Culture));
            double width = extent.Width / 2d + halo;
            double height = extent.Height / 2d + halo;
            double corner = double.Hypot(width, height);
            (double sine, double cosine) = double.SinCos(mark.Angle);
            Vector2d along = new(cosine, sine);
            Vector2d normal = new(-sine, cosine);
            Seq<double> sides = [0d, 1d, -1d];
            Seq<Vector2d> offsets = mark.Offsets.IsEmpty
                ? from across in sides from up in sides select along * (across * width) + normal * (up * 2d * height)
                : mark.Offsets;
            return Ranked.First(offsets.Filter(static offset => offset.IsValid).Choose(offset => Fitted(mark.Center + offset)),
                held => (occupied.Sum(other => held.Bounds.Overlap(other.Bounds)), -held.Scale, (held.At - mark.Center).SquareLength))
                .Map(held => (Built(held.At, held.Scale), held.Bounds));

            Option<(Point2d At, float Scale, OrientedBox Bounds)> Fitted(Point2d requested) {
                (Point2d at, float scale) = Outline.Map(outline => FittedOutline(outline, requested)).IfNone(() => FittedDisc(requested));
                return scale > 0f && at.IsValid ? Some((at, scale, new OrientedBox(at, along, normal, scale * width, scale * height))) : None;
            }

            (Point2d At, float Scale) FittedDisc(Point2d requested) {
                double room = double.Max(0d, Radius - stem);
                float scale = (float)double.Min(1d, room / corner);
                Vector2d offset = requested - Point2d.Origin;
                double bias = scale * (width * double.Abs(offset * along) + height * double.Abs(offset * normal));
                double free = double.Max(0d, double.Pow(room, 2d) - double.Pow(scale * width, 2d) - double.Pow(scale * height, 2d));
                double edge = bias + double.Sqrt(bias * bias + offset.SquareLength * free);
                double fit = offset.IsTiny() ? 1d : edge > 0d ? double.Min(1d, free / edge) : 0d;
                return (Point2d.Origin + offset * fit, scale);
            }

            (Point2d At, float Scale) FittedOutline(LensOutline outline, Point2d requested) {
                Vector2d offset = requested - Point2d.Origin;
                Vector2d direction = offset.IsTiny() ? Vector2d.Zero : offset / offset.Length;
                Point2d at = Point2d.Origin + direction * double.Min(offset.Length,
                    double.Max(0d, Radius * outline.Reach(direction) - (width * double.Abs(direction * along) + height * double.Abs(direction * normal)) - stem));
                Vector2d normalized = (at - Point2d.Origin) / Radius;
                return outline.Signed(normalized) > stem / Radius
                    ? (at, Scale(normalized)) : (Point2d.Origin, Scale(Vector2d.Zero));

                float Scale(Vector2d origin) => (float)outline.BoxScale(origin, along * (width / Radius), normal * (height / Radius), stem / Radius);
            }

            Positioned Built(Point2d center, float scale) => new(At(center), new View.Text(new Span(text) { Language = Format.Culture }) {
                Role = TypeRole.Note,
                MaxLines = 1,
                Style = Styled(s_lettered, ViewStyle.Unpainted with {
                    Text = new ColorValue.Fixed(ink),
                    TextStyle = authored with { Size = size },
                    TextPaint = lettering with {
                        Halo = lettering.Halo | Some(new Halo(new ColorValue.Fixed(new Unicolour(paper.Configuration, ColourSpace.Rgb, paper.Rgb.Tuple, 0.75d)), stem, 0f)),
                    },
                }) with { Transform = SKMatrix.CreateRotation((float)(cosine < 0d ? double.Pi - mark.Angle : -mark.Angle)).PostConcat(SKMatrix.CreateScale(scale, scale)) },
            }) { Align = UnitPoint.Center };
        }
    }

    private static Positioned Traced(Rasm.Skia.Figures.Figure figure, ViewStyle style) => new(Vector2.Zero, new View.Mark(figure) { Style = Styled(s_traced, style) });

    private static ElementStyle Styled(StyleRole role, ViewStyle style) => new(role) { Rules = new StyleSheet(HashMap((role, style))) };

    private static Vector2 At(Point2d point) => new((float)point.X, (float)point.Y);
}
