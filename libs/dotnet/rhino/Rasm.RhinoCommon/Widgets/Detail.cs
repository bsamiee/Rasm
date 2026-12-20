using Rasm.RhinoCommon.Display.Conduits;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Viewport;
using Rasm.Presentation.Editing;
using Rasm.Presentation.Editing.Values;
using Rasm.Presentation.Styling;
using Rasm.Presentation.Typography;
using Rhino.Display;
using Rhino.DocObjects;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Widgets;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record DetailScale(double PointsPerUnit) {
    public Option<Graduation> Division { get; init; }
    public Option<Metric> MinimumSpacing { get; init; }

    internal Fin<(Graduation Division, double Length)> Graduated(IO<DocumentUnits> units, double radius, SolvedTheme theme)
        => Division.Match(Some: Fin.Succ, None: () => units.RunSafe().Map(held => Graduation.Linear(held,
            MinimumSpacing.Map(spacing => (double)theme.Points(spacing)).IfNone(() => double.Min(theme.Points(Gap.Group), radius / 4d)) / PointsPerUnit)))
            .Map(division => (division, division.Step * PointsPerUnit));
}

public enum DetailCaption {
    Below,
    Above,
}

public sealed record Detail(Point3d Source, double Radius, Readout Title, params Seq<DetailMark> Marks) {
    private static readonly WidgetStyle s_frame = new() { Reveal = WidgetReveal.Always, HaloWidth = 1d, OccludedOpacity = 1d };

    public Option<DetailScale> Scale { get; init; }
    public Option<DetailDimensionStyle> Dimensions { get; init; }
    public DetailSiting Siting { get; init; } = new();
    public ColorBinding Paper { get; init; } = WidgetStyleSheet.Ground;
    public TextFace Face { get; init; } = TextFace.Empty;
    public Metric CaptionGap { get; init; } = Gap.Float;
    public DetailCaption CaptionPlacement { get; init; }
    public WidgetStyle Style { get; init; } = WidgetStyle.Empty;
    public Option<WidgetStyle> Leader { get; init; }
    public Key Slot { get; init; } = new Key.Named(nameof(Detail));
    public Option<Curve> Clip { get; init; }
    public Option<Primitive.Inset.Model> Model { get; init; }

    private Option<Curve> Mask => Clip || Model.Bind(static model => model.Clip);

    private sealed record Recall(Func<Key, Option<Vector2d>> Prior, Func<Key, Vector2d, Vector2d> Glide) {
        internal static Recall Still { get; } = new(static _ => None, static (_, site) => site);
    }

    private sealed record Caption(Box2d Box, Func<Vector2d, Widget> At);

    // --- [PLACEMENT]

    public Fin<Widget> In(RhinoViewport viewport, SolvedTheme theme, ScalarScope? scope = null)
        => Place(viewport, theme, scope).Map(static placed => placed.Map(static held => held.Widget).IfNone(Widget.Empty));

    public Fin<Widget> In<TState>(WidgetState<TState> widget, RhinoViewport viewport, ScalarScope? scope = null) where TState : notnull
        => Place(widget, viewport, scope).Map(static placed => placed.Map(static held => held.Widget).IfNone(Widget.Empty));

    public Fin<Option<DetailPlacement>> Place(RhinoViewport viewport, SolvedTheme theme, ScalarScope? scope = null)
        => Placed(viewport, theme, scope ?? ScalarScope.Still, Recall.Still);

    public Fin<Option<DetailPlacement>> Place<TState>(WidgetState<TState> widget, RhinoViewport viewport, ScalarScope? scope = null) where TState : notnull
        => widget.Theme.ToFin(Fault.Of(RhinoReason.Missing, typeof(SolvedTheme))).Bind(theme => Placed(viewport, theme, scope ?? ScalarScope.Still,
            new Recall(key => widget.Destination<DetailSite>(key).Map(static site => site.Offset),
                (key, site) => widget.Sampled(key, new DetailSite(site), Siting.Glide).Offset)));

    private Fin<Option<DetailPlacement>> Placed(RhinoViewport viewport, SolvedTheme theme, ScalarScope scope, Recall recall)
        => from view in Optional(viewport.ParentView).ToFin(Fault.Of(RhinoReason.Missing, viewport.Id))
           let dpi = (double)view.DisplayPipeline.DpiScale
           from valid in Fault.Unless(dpi is > 0d and < double.PositiveInfinity && Radius is > 0d and < double.PositiveInfinity && Siting.Placeable,
               RhinoReason.OutOfRange, (Radius, dpi, Siting.Sites.Count))
           from outline in Mask.Traverse(curve => LensOutline.Of(curve, Radius * dpi).ToFin(Fault.Of(RhinoReason.OutOfRange, curve))).As()
           let space = Viewports.SpaceIn(viewport)
           let format = RhinoQuantities.Of(view.Document, space, coordinates: true)
           let written = new Func<Readout, string>(readout => readout.Written(format, scope))
           from division in Scale.Filter(static scale => scale.PointsPerUnit is > 0d and < double.PositiveInfinity)
               .Traverse(scale => scale.Graduated(DocumentUnits.Read(view.Document, space), Radius, theme)).As()
           let caption = Captioned(theme, written, division)
           let footprint = new DetailFootprint(Radius, outline, caption.Box)
           let key = new Key.Ordinal(view.RuntimeSerialNumber).Under(Slot)
           let clearance = (double)theme.Points(Siting.Clearance)
           let origin = viewport.WorldToClient(Source)
           from placed in Sited(viewport, origin, dpi, footprint, clearance, recall.Prior(key), theme.Points(Siting.Hold))
               .Traverse(site => Drawn(viewport, theme, dpi, recall.Glide(key, site), footprint, caption, written, clearance)
                   .Map(widget => new DetailPlacement(widget, footprint.Boxes.Map(box => Client(box.Shifted(site), origin, dpi))))).As()
           select placed;

    private Fin<Widget> Drawn(RhinoViewport viewport, SolvedTheme theme, double dpi, Vector2d site, DetailFootprint footprint, Caption caption,
        Func<Readout, string> written, double clearance)
        => from palette in RhinoTheme.HostPalette.RunSafe()
           let read = (Func<ThemeKey, Fin<Unicolour>>)(key => palette.Find(key).ToFin(Fault.Of(RhinoReason.Missing, key)))
           from ground in read(RhinoTheme.ViewportBackground)
           let sheet = new DetailSheet(Radius, footprint.Outline, theme, Face, binding => RhinoTheme.Resolved(binding, read, ground, 0d), written)
           from drawn in sheet.Drawn(Paper, Marks.Bind(mark => mark.Drafted(Radius, dpi, Dimensions)), Model.IsNone)
           from pixels in ModelStyles.Picture(theme, theme.Host.Shaping, drawn, new SKSize((float)(2d * Radius), (float)(2d * Radius)), Some((float)dpi)).RunSafe()
           select (Led(site, footprint, clearance) + new Widget(Framed(pixels, site)) + caption.At(site)).In(viewport);

    private Widget Led(Vector2d shift, DetailFootprint footprint, double clearance)
        => (from style in Leader
            where shift.Length > clearance
            let axis = shift / shift.Length
            let reach = footprint.Reach(-axis)
            where reach > 0d && shift.Length > reach + clearance
            select new Widget(new WidgetPart(new Primitive.Path(
                new Point3d(axis.X * clearance, axis.Y * clearance, 0d),
                new Point3d(shift.X - axis.X * reach, shift.Y - axis.Y * reach, 0d))) {
                Role = WidgetRole.Trace,
                Frame = new PartFrame.Facing(Source),
                Style = new WidgetStyle { Reveal = WidgetReveal.Always }.Combine(style),
            })).IfNone(Widget.Empty);

    private WidgetPart Framed(DisplayImage.Pixels pixels, Vector2d shift) {
        Seq<LabelPlace> place = [new LabelPlace(shift)];
        return new WidgetPart(Model.Match<Primitive>(
            Some: model => model with { Anchor = Some<ScalarPoint>(Source), Radius = Radius, Places = place, Annotations = Some(pixels), Clip = Mask },
            None: () => new Primitive.Inset.Pixels(Source, 1d, Radius, pixels, UnitPoint.Center) { Places = place, Clip = Clip })) {
            Style = s_frame.Combine(Style),
        };
    }

    // --- [CAPTION]

    private Caption Captioned(SolvedTheme theme, Func<Readout, string> written, Option<(Graduation Division, double Length)> division) {
        SolvedType type = theme.Typed(TypeRole.Note);
        TextFace face = type.Face.Combine(Face);
        float size = face.Size.IfNone(type.Size);
        float gap = theme.Points(Gap.Row);
        double Width(string text) => string.IsNullOrWhiteSpace(text) ? 0d : theme.Host.Shaping.Width(text, face, size, theme.Host.Format.Culture);
        string name = written(Title);
        double title = Width(name);
        Option<(Readout Text, double Width, double Length)> ruler =
            from scale in division
            where scale.Length > 0d && scale.Length < 2d * Radius
            let text = Readout.Of(scale.Division.Step, scale.Division.Format)
            let measured = Width(written(text))
            where measured + scale.Length + gap <= 2d * Radius
            select (Text: text, Width: measured, scale.Length);
        double width = title + ruler.Map(scale => (title > 0d ? 2d * gap : gap) + scale.Width + scale.Length).IfNone(0d);
        double half = width / 2d;
        double near = Radius + theme.Points(CaptionGap);
        double far = near + size + gap;
        (double low, double high, double baseline) = (width > 0d, CaptionPlacement) switch {
            (true, DetailCaption.Above) => (near, far, near + size / 2d),
            (true, _) => (-far, -near, -near - size / 2d),
            _ => (0d, 0d, 0d),
        };
        PartFrame facing = new PartFrame.Facing(Source);
        WidgetStyle letters = new() {
            Reveal = WidgetReveal.Always, Fill = WidgetStyleSheet.Tint(WidgetStyleSheet.Ink, 0d),
            Face = face.Family, FontSize = Some<Scalar>(size), Weight = face.Weight.Map(static weight => (Font.FontWeight)((int)weight / 100)),
            Gap = 0d, Inset = Vector2d.Zero,
        };
        return new Caption(width > 0d ? new Box2d(new Interval(-half, half), new Interval(low, high)) : default, shift => {
            double y = shift.Y + baseline;
            WidgetPart Label(Readout text, double x)
                => new(new Primitive.Label(text, new Point3d(shift.X + x, y, 0d)) { Priority = int.MaxValue }) { Role = WidgetRole.Measure, Style = letters, Frame = facing };
            return (title > 0d ? new Widget(Label(Title, title / 2d - half)) : Widget.Empty) + ruler.Map(scale => {
                double end = shift.X + half - scale.Width - gap;
                double start = end - scale.Length;
                double tick = double.Min(gap, size / 2d);
                return new Widget(Label(scale.Text, half - scale.Width / 2d),
                    new WidgetPart(new Primitive.Path(new Point3d(start, y + tick / 2d, 0d), new Point3d(start, y - tick / 2d, 0d),
                        new Point3d(end, y - tick / 2d, 0d), new Point3d(end, y + tick / 2d, 0d))) {
                        Role = WidgetRole.Trace, Style = letters, Frame = facing,
                    });
            }).IfNone(Widget.Empty);
        });
    }

    // --- [SITING]

    private Option<Vector2d> Sited(RhinoViewport viewport, Point2d origin, double dpi, DetailFootprint footprint, double clearance, Option<Vector2d> prior, double hold) {
        Option<Transform> projection = DetailProjection.ScreenTransform(viewport);
        Vector2d Offset(Point2d at) => new((at.X - origin.X) / dpi, (origin.Y - at.Y) / dpi);
        Option<Vector2d> Projected(Point3d point)
            => projection.Bind(matrix => DetailProjection.ClientPoint(matrix, point)).Map(Offset);
        Seq<Seq<Option<Vector2d>>> outlines = Siting.Outlines.Map(outline => outline.Map(Projected).Strict()).Strict();
        Seq<Vector2d> kept = Siting.KeepClear.Filter(static point => point.IsValid).Map(Offset).Strict();
        Option<Vector2d> axis = Siting.Axis;
        return origin.IsValid && Projected(Source).IsSome
            ? new DetailField(footprint, Boxed(new SKRect(0f, 0f, viewport.Size.Width, viewport.Size.Height), origin, dpi), clearance) {
                Obstacles = (Siting.Avoid.Choose(Projected).Map(static point => (From: point, To: point))
                    + outlines.Bind(static outline => outline.Zip(outline.Tail).Choose(static pair => from start in pair.First from end in pair.Second select (From: start, To: end)))
                    + outlines.Filter(static outline => outline.Count(static point => point.IsSome) is 1).Bind(static outline => outline.Choose(static point => point))
                        .Map(static point => (From: point, To: point))).Strict(),
                Protected = kept,
                Clear = kept + axis.Map(static _ => Vector2d.Zero).ToSeq(),
                Reserved = Siting.Reserved.Map(rect => Boxed(rect, origin, dpi)).Filter(static box => !box.IsEmpty).Strict(),
                Toward = axis,
            }.Sited(Siting.Seats, prior, hold)
            : None;
    }

    private static Box2d Boxed(SKRect rect, Point2d origin, double dpi)
        => new(new Interval((rect.Left - origin.X) / dpi, (rect.Right - origin.X) / dpi), new Interval((origin.Y - rect.Bottom) / dpi, (origin.Y - rect.Top) / dpi));

    private static SKRect Client(Box2d box, Point2d origin, double dpi)
        => new((float)(origin.X + box.X.T0 * dpi), (float)(origin.Y - box.Y.T1 * dpi), (float)(origin.X + box.X.T1 * dpi), (float)(origin.Y - box.Y.T0 * dpi));
}
