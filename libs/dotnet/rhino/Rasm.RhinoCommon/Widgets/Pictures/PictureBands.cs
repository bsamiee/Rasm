using System.ComponentModel;
using Rasm.Editing;
using Rasm.Editing.Values;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.Skia.Layout;
using Rasm.Skia.Motion;
using Rasm.Skia.Styling;
using Rhino.Display;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Widgets.Pictures;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("One of several pictures side by side, and what choosing it does. A choice that failed says why in its place")]
public sealed record PictureBand(Key Id, string Label, Fin<IO<Unit>> Pick) {
    public bool Current { get; init; }

    [Description("Without one the model shows through, and the pointer reaches its objects. The label then chooses the band")]
    public Option<CameraPicture> Picture { get; init; }
}

[Description("Pictures from one camera beside each other across a view, each showing its own part of the same frame. The one under the pointer widens")]
public sealed record PictureBands(Key Key, CameraView Camera, Seq<PictureBand> Bands) {
    private static readonly TimingCurve.Eased s_fill = new(NodaTime.Duration.FromMilliseconds(300), Easing.Validated(0.22d, 0.8d, 0.24d, 1d).ThrowIfFail());
    private static readonly TimingCurve s_follow = new TimingCurve.Decay(NodaTime.Duration.FromSeconds(double.Log(0.5d) / (60d * double.Log(0.8d))));

    public (string Loading, string Failed) Unavailable { get; init; } = (LocalText.Of("Loading").Local, LocalText.Of("Unavailable").Local);

    [Description("Band that widens over all others, as after a choice. Filled waits until it covers them")]
    public Option<Key> Filling { get; init; }

    [Description("Camera of the viewport the bands lie over. They cover the part of the frame it sees, and nothing where it stands elsewhere")]
    public Option<(CameraView Viewer, Tolerances Tolerance)> Over { get; init; }

    public Unicolour Shade { get; init; } = new(ColourSpace.Rgb, 0d, 0d, 0d);
    public Unicolour Ink { get; init; } = new(ColourSpace.Rgb, 1d, 1d, 1d);
    public Option<Unicolour> Chosen { get; init; }

    public static IO<Unit> Filled(TimeProvider clock, MotionLevel motion)
        => when(motion == MotionLevel.Full, IO.lift(clock.GetTimestamp).Bind(start => MainLoop.Continuous(
            repeatUntil(MainLoop.Turn.Bind(_ => IO.lift(() => clock.GetElapsedTime(start) >= s_fill.Length.ToTimeSpan())), static done => done)
                .Map(static _ => unit)))).As();

    public Option<Widget> In<TState>(WidgetState<TState> state) where TState : notnull
        => from theme in state.Theme.Filter(_ => !Bands.IsEmpty)
           from visible in Over.Match(
               Some: over => Camera.VisibleWindow(over.Viewer, over.Tolerance),
               None: static () => Some(new UnitRect(UnitPoint.Start, UnitPoint.BottomTrailing)))
           select Drawn(state, theme, visible);

    // --- [LAYOUT]

    private Widget Drawn<TState>(WidgetState<TState> state, SolvedTheme theme, UnitRect visible) where TState : notnull {
        Option<Key> hover = state.Hovered.Filter(key => Filling.IsNone && Bands.Exists(band => band.Id == key && band.Pick.IsSucc));
        TrackPartition target = (Filling | hover)
            .Bind(id => Bands.Map(static (band, slot) => (band.Id, Slot: slot)).Find(item => item.Id == id))
            .Map(item => TrackPartition.Focused(Bands.Count, item.Slot, Filling.IsSome ? Fraction.MaxValue : Fraction.Clamped(float.Max(0.34f, 2f / (Bands.Count + 1)))))
            .IfNone(() => TrackPartition.Equal(Bands.Count));
        TrackPartition layout = state.Sampled(Key, target, Filling.IsSome ? s_fill : s_follow);
        Option<(float Origin, float Width, float Scale)> frame =
            from over in Over
            from window in over.Viewer.VisibleWindow(Camera, over.Tolerance)
            let scale = state.Session.Map(static session => session.Stage.Scale).IfNone(1f)
            let pixels = over.Viewer.Pixels.Width * scale
            let width = pixels * ((float)window.High.X - (float)window.Low.X)
            where width is > 0f and < float.PositiveInfinity
            select (pixels * (float)window.Low.X, width, scale);
        Seq<(PictureBand Band, float Left, float Right)> spans = Bands.Zip(
            frame.Map(bounds => layout.PixelSpans(bounds.Origin, bounds.Width)).IfNone(layout.Spans),
            static (band, span) => (band, span.Start, span.End)).Strict();
        Widget pictures = Monoid.combine(spans.Filter(static span => span.Right > span.Left)
            .Map(span => Pictured(span.Band, new UnitRect(new UnitPoint(At(span.Left), visible.Low.Y), new UnitPoint(At(span.Right), visible.High.Y)))));
        return Filling.IsSome ? pictures
            : pictures + Ruled(state, theme, Camera.Sheet.Cropped(visible), spans, hover,
                frame.Map(static bounds => bounds.Width / bounds.Scale).IfNone(float.PositiveInfinity));

        Fraction At(float offset) => visible.Low.X.Toward(visible.High.X, offset).IfNone(visible.Low.X);
    }

    // --- [PICTURES]

    private Widget Pictured(PictureBand band, UnitRect crop) {
        Rectangle3d area = Camera.Sheet.Cropped(crop);
        return band.Pick.Match(
            Succ: _ => band.Picture.Map<Widget>(picture => new WidgetPart(picture with { Clip = Some(crop), Unavailable = Some(Unavailable) }) {
                Input = Filling.IsSome ? new PartInput.Passive() : Choosing(band),
            }).IfNone(Widget.Empty),
            Fail: error => new WidgetPart(area.Outline(), new Primitive.Label(Unavailable.Failed, area.Center)) {
                Input = new PartInput.Passive(), Tooltip = error.Message,
                Role = WidgetRole.Content, Style = new WidgetStyle { Fill = Some<WidgetPaint>(Shade), OccludedOpacity = 1d },
            });
    }

    private static PartInput Choosing(PictureBand band)
        => band.Pick.Match<PartInput>(Succ: pick => new PartInput.Press(new StateEdit((_, _) => pick)) { Key = band.Id }, Fail: static _ => new PartInput.Passive());

    // --- [RULER]

    private Widget Ruled<TState>(WidgetState<TState> state, SolvedTheme theme, Rectangle3d area,
        Seq<(PictureBand Band, float Left, float Right)> spans, Option<Key> hover, double width) where TState : notnull {
        Plane plane = area.Plane with { Origin = area.PointAt(0d, 0d) };
        WidgetPart anchor = WidgetPart.Anchored(area.Center);
        Scalar point = new Scalar.PointAt(anchor);
        double gap = theme.Points(Gap.Cell);
        Scalar tick = (gap * point).Min(area.Width / 4d);
        Scalar baseline = ((2d * theme.Control + 2d * theme.Points(Gap.Float)) * point).Min(area.Height / 3d);
        Scalar fade = (3d * baseline).Min(area.Height);
        WidgetStyle mark = new() { Stroke = Some<WidgetPaint>(Ink), OccludedOpacity = 1d, HaloWidth = 0d, Opacity = Some<Scalar>(0.72d) };
        Seq<(double At, bool Lit)> seams = spans.Zip(spans.Tail, (first, next) =>
            (At: area.Width * first.Right, Lit: hover == Some(first.Band.Id) || hover == Some(next.Band.Id))).Strict();
        return new Widget([
            anchor,
            new WidgetPart(new Primitive.Path(At(0d, 0d), At(area.Width, 0d), At(area.Width, fade), At(0d, fade)) {
                Closed = true,
                Fill = new Gradient(At(0d, fade), At(0d, 0d), GradientType.Linear, [Shaded(0d, 0d), Shaded(0.45d, 0.56d), Shaded(1d, 0.74d)]),
            }) { Role = WidgetRole.Content, Style = new WidgetStyle { Fill = Some<WidgetPaint>(Shade) } },
            new WidgetPart(new Primitive.Path(At(0d, baseline), At(area.Width, baseline))) { Role = WidgetRole.Trace, Style = mark },
            new WidgetPart([Slash(tick), .. seams.Map(seam => Slash(seam.At)), Slash(area.Width - tick)]) { Role = WidgetRole.Tick, Style = mark },
            .. seams.Map(seam => new WidgetPart(new Primitive.Path(At(seam.At, area.Height), At(seam.At, baseline))) {
                Role = WidgetRole.Trace, Style = mark with { Opacity = Some<Scalar>(seam.Lit ? 0.95d : 0.4d) },
            }),
            .. spans.Map(Labeled),
        ]);

        ScalarPoint At(Scalar x, Scalar y) => ScalarPoint.On(plane, x, y);

        GradientStop Shaded(double at, double opacity) => new(at, new ColorBinding.Set(Shade).With(new ColorModifier.Adjust { Alpha = opacity }));

        Primitive.Path Slash(Scalar x) => new(At((x - tick).Max(0d), baseline - tick), At((x + tick).Min(area.Width), baseline + tick));

        WidgetPart Labeled((PictureBand Band, float Left, float Right) span) {
            (PictureBand band, float left, float right) = span;
            bool emphasized = hover.IsSome ? hover == Some(band.Id) : band.Current;
            double size = theme.Typed(emphasized ? TypeRole.Heading : TypeRole.Body).Size;
            WidgetStyle lettering = new() {
                FontSize = Some<Scalar>(size), Weight = emphasized ? Rhino.DocObjects.Font.FontWeight.Medium : Rhino.DocObjects.Font.FontWeight.Normal,
                Ink = Some<WidgetPaint>(emphasized ? Chosen.IfNone(Ink) : Ink),
            };
            double advance = state.Width(band.Label, size, lettering);
            bool upright = advance + 2d * gap > width * (right - left);
            (double across, double up) = upright ? (size, advance) : (advance, size);
            return new WidgetPart(new Primitive.Label(band.Label, At(area.Width * (left + right) / 2d, baseline + (2d * gap + up / 2d) * point)) {
                Along = Some(upright ? plane.YAxis : plane.XAxis),
            }) {
                Role = WidgetRole.Content, Style = lettering, Input = Choosing(band),
                Shown = Some((area.Width * (right - left) > (across + 2d * gap) * point) * (area.Height > baseline + (up + 4d * gap) * point)),
            };
        }
    }
}
