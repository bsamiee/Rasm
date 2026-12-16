using System.Numerics;
using Darkroom.Looks;
using Rasm.Imaging.Effects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.RhinoCommon.Widgets;
using Rasm.UI.Editing;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Quantities;
using Rasm.UI.Editing.Values;
using Rasm.UI.Styling;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.UI;
using Wacton.Unicolour;

namespace Darkroom.Interface;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class LightPoint {
    private const double ShortRadius = 30d;
    private const double LongRadius = 117d;
    private static readonly Notation.Number s_stops = new(1) { Signed = true, Suffix = " stops" };
    private static readonly ColorBinding s_ground = new ColorBinding.Set(new Unicolour(ColourSpace.Rgb, 24d / 255d));
    private static readonly ColorBinding s_casing = new ColorBinding.Set(new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d, 0.4d));
    private static readonly ColorBinding s_white = new ColorBinding.Set(new Unicolour(ColourSpace.Rgb, 1d));
    private static readonly ColorBinding s_mist = new ColorBinding.Set(new Unicolour(ColourSpace.Rgb, 236d / 255d, 206d / 255d, 186d / 255d));
    private static readonly ColorBinding s_gold = new ColorBinding.Set(new Unicolour(ColourSpace.Rgb, 1d, 236d / 255d, 200d / 255d));
    private static readonly ColorBinding s_clear = new ColorBinding.Set(new Unicolour(ColourSpace.Rgb, 0d, 0d, 0d, 0d));
    private static readonly ColorBinding s_caught = new ColorBinding.Inherit(new ThemeKey.Setting(ColorSetting.Of(static () => SmartTrackSettings.ActivePointColor)), []);
    private static readonly TimingCurve s_motion = new TimingCurve.Eased(NodaTime.Duration.FromMilliseconds(160d), DarkroomInterface.Move.Easing);
    private static readonly Effect s_haze = Basis<Fog>() switch {
        Effect<Fog> { State: Fog.Depth depth } fog => fog with { State = depth with { Density = depth.Density with { Value = 0f } } },
        var fog => Fault.Of(DarkroomReason.Missing, fog.Kind.Name).Throw<Effect>(),
    };

    // --- [PROPERTIES]

    public static Property<DarkroomState, float> Light { get; } =
        Base<SceneExposure, float>(Effect.Setting(static (SceneExposure state) => state.Stops)) with { Name = nameof(Light) };

    public static Property<DarkroomState, Wacton.Unicolour.Temperature> Warmth { get; } =
        Base<WhiteBalance, Wacton.Unicolour.Temperature>(Effect.Setting(static (WhiteBalance state) => state.White)) with { Name = nameof(Warmth) };

    internal static Property<DarkroomState, double> Kelvin { get; } = Base<WhiteBalance, double>(
        Property.Of(static (WhiteBalance balance) => balance.White.Cct,
                static (balance, kelvin) => balance with { White = new Wacton.Unicolour.Temperature(kelvin, balance.White.Duv) })
            .Under<Effect>(
                static effect => effect is Effect<WhiteBalance> balance ? Some(balance.State) : None,
                static (effect, white) => effect is Effect<WhiteBalance> balance
                    ? balance with { State = white }
                    : Fault.Of(DarkroomReason.Missing, effect.Id))) with { Key = Warmth.Key, Name = Warmth.Name };

    public static Property<DarkroomState, float> Haze { get; } = Prepared(
        Property.Of(static (Fog.Depth state) => state.Density.Value).Under<Effect>(
            static effect => effect is Effect<Fog> { State: Fog.Depth depth } ? Some(depth) : None,
            static (effect, depth) => effect is Effect<Fog> fog ? fog with { State = depth } : Fault.Of(DarkroomReason.Missing, effect.Id)),
        DepthFog,
        s_haze) with { Name = nameof(Haze) };

    public static Property<DarkroomState, Fraction> Glow { get; } = Prepared(
        Property.Of(static (Effect effect) => effect.Mix, static (effect, mix) => effect is Effect<Bloom> { State.Strength: 0f } bloom && mix > 0f
            ? bloom with { Mix = mix, State = bloom.State with { Strength = Bloom.Default.Strength } }
            : effect with { Mix = mix })
            .Mapped(Fraction.Clamped, static mix => (float)mix) with { Domain = static _ => new Domain<Fraction>.Measured(Scale.Percent) },
        static stack => stack.Base<Bloom>(),
        Basis<Bloom>() with { Mix = 0f }) with { Name = nameof(Glow) };

    public static bool IsJudgingKey(Key key) => key.Within(Light.Key) || key.Within(Warmth.Key);

    internal static Property<DarkroomState, TValue> Base<T, TValue>(Property<Effect, TValue> setting) where T : class, IEffect<T> where TValue : notnull
        => Prepared(setting, static stack => stack.Base<T>(), Basis<T>());

    private static Effect Basis<T>() where T : class, IEffect<T> => EffectCatalog.Standard.Kinds.First(static kind => kind is EffectKind<T>).First;

    private static Option<Effect> DepthFog(EffectChain stack) => stack.Effects.Find(static effect => effect is Effect<Fog> { State: Fog.Depth } && effect.Where == Coverage.Whole);

    private static Property<DarkroomState, TValue> Prepared<TValue>(Property<Effect, TValue> setting, Func<EffectChain, Option<Effect>> first, Effect basis)
        where TValue : notnull {
        Option<Effect> Read(DarkroomState room) => first(room.Stack) || Some(basis);
        return setting.Under<DarkroomState>(Read, (room, next) => room.Stack.Applied(first(room.Stack).Match<EffectEdit>(
                    Some: held => new EffectEdit.Replace(next with { Id = held.Id, On = true }),
                    None: () => new EffectEdit.Insert(next with {
                        Id = room.Stack.Find(basis.Id).IsSome || room.Stack.Unread.Exists(stored => stored.Id == basis.Id) ? Guid.CreateVersion7() : basis.Id,
                    })))
                .Map(stack => room with { Stack = stack })) with {
            Default = Some<Func<DarkroomState, TValue>>(_ => setting.Read(basis).ToFin(Fault.Of(DarkroomReason.Missing, setting.Key)).ThrowIfFail()),
        };
    }

    // --- [VIEWPORT]

    public static Widget Of(WidgetState<DarkroomState> room, GradedFrame frame, UnitPoint at) {
        Rectangle3d sheet = frame.Camera.Sheet;
        Rhino.Geometry.Plane plane = sheet.Plane with { Origin = sheet.PointAt(at.Vector.X, 1d - at.Vector.Y) };
        DarkroomState state = room.Value;
        Option<FrameSample> sample = state.Picture.Sample(at);
        Bound<UnitPoint> spot = room.Of(static state => state.View.Spot);
        Handle center = sheet.Point(spot).Gripped(static part => part with {
            Readout = None,
            Style = part.Style with { PickboxRadius = 11d },
        });
        Scalar pixels = new Scalar.PointAt(center.Grip);
        Handle light = Arrow(room, Light, plane, plane.YAxis, pixels, 72d, 46d, ExposureMarks(state, sample), s_ground, s_white, s_stops)
            with {
            Follows = sample.Map(read => (Readout)DarkroomWords.Write(LocalText.Culture, "Light.NowReads",
                ("stops", RhinoQuantities.Of(room.Document).Write(s_stops, read.Stops + Light.Read(state).IfNone(0f))))).IfNone(new Readout()),
        };
        Handle warmth = Arrow(room, Kelvin, plane, plane.XAxis, pixels, 72d, 46d / 900d, BalanceMarks(sample, state),
            new ColorBinding.Set(new Unicolour(ColourSpace.Rgb, 0.56d, 0.8d, 1d)),
            new ColorBinding.Set(new Unicolour(ColourSpace.Rgb, 1d, 0.8d, 0.38d)));
        Handle haze = Arrow(room, Haze, plane, HazeDirection(frame.Camera, plane.Origin, sample.Bind(static read => read.Distance)), pixels, 62d, 190d,
            HazeMarks(sample, state), s_clear, s_mist);
        Bound<Fraction> mix = room.Of(Glow);
        Handle glow = Handles.Radius(mix, plane, ShortRadius, LongRadius, dashedBelow: Some<Scalar>(0.005d));
        Widget ring = new(((Widget)glow).Parts.Map(part => part.Input is PartInput.Hold
            ? part with {
                Readout = Some(Entry(mix, Scale.Percent.Notation)),
                Style = part.Style.Combine(new WidgetStyle {
                    Stroke = Some<WidgetPaint>(s_gold), Width = Some<Scalar>(1.5d), Halo = Some<WidgetPaint>(s_casing),
                    HaloWidth = 1.9d, PickboxRadius = 7d, Reveal = WidgetReveal.Always, Transition = s_motion,
                    States = HashMap((WidgetStyleState.Pressed, new WidgetStyle { Stroke = Some<WidgetPaint>(s_gold), Width = Some<Scalar>(2.8d), HaloWidth = 2.2d })),
                }),
            }
            : part));
        Seq<(Widget Widget, Scalar Hover, Scalar Pressed)> hands = Seq<Widget>(light, warmth, haze, ring).Map(static hand => (
            hand, Active(hand, WidgetStyleState.Hover), Active(hand, WidgetStyleState.Pressed))).Strict();
        Scalar hovered = hands.Fold((Scalar)0d, static (seen, hand) => seen.Max(hand.Hover));
        Scalar pressed = hands.Fold((Scalar)0d, static (seen, hand) => seen.Max(hand.Pressed));
        Widget instruments = Monoid.combine(hands.Map(hand => hand.Widget.Styled(new WidgetStyle {
            Opacity = Some((pressed - hand.Pressed).Choose(0.35d, (hovered - hand.Hover).Choose(0.45d, 1d))),
        }))).Styled(new WidgetStyleSheet(HashMap(
            ((WidgetRole.Rail, Option<uint>.None), new WidgetStyle {
                Width = Some<Scalar>(3.4d), Halo = Some<WidgetPaint>(s_casing), HaloWidth = 2.4d, Transition = s_motion,
                States = HashMap((WidgetStyleState.Pressed, new WidgetStyle { Width = Some<Scalar>(5d) })),
            }))));
        return (Widget)center + instruments + Pick(room, sheet)
            + sample.Map(read => Reading(state, plane, read, mix).Styled(new WidgetStyle { Opacity = Some((1d - hovered) * (1d - pressed)) })).IfNone(Widget.Empty);
    }

    private static Scalar Active(Widget hand, WidgetStyleState state)
        => hand.Parts.Filter(static part => part.Input is PartInput.Hold).Fold((Scalar)0d, (seen, part) => seen.Max(part.In(state)));

    private static Widget Pick(WidgetState<DarkroomState> room, Rectangle3d sheet)
        => (from session in room.Session
            from spot in session.Spot
            from at in room.Value.Picture.Projected(spot)
            select DarkroomModel.Surface(sheet,
                room.Press(nameof(DarkroomView.Spot), state => state with { View = state.View with { Spot = at } }))).IfNone(Widget.Empty);

    private static Handle Arrow<T>(
        WidgetState<DarkroomState> room, Property<DarkroomState, T> property, Rhino.Geometry.Plane plane, Vector3d along, Scalar pixels,
        double length, double pace, Seq<Landmark> marks, ColorBinding low, ColorBinding high, Option<Notation> notation = default) where T : notnull {
        Scale scale = property.Domain(room.Value) is Domain<T>.Measured measured ? measured.Scale : Scale.Free;
        Scale linear = scale with { Curve = new ScaleCurve.Linear(), Landmarks = marks, Notation = notation.IfNone(scale.Notation) };
        Bound<T> bound = room.Of(property with { Domain = _ => new Domain<T>.Measured(linear) });
        Scalar At(double number) => (length + (number - bound.Initial()) * pace) * pixels;
        Rhino.Geometry.Plane axis = new(plane.Origin, along);
        Handle hand = Handles.Of(new Drag(new Rasm.RhinoCommon.Widgets.Motion.Translate(bound, axis, Axes.Z) {
            Spans = [(At(linear.Low.At), At(linear.High.At))],
        }) {
            Guide = new Guide { Constraint = Some<GuideConstraint>(new GuideConstraint.OnLine(new Line(plane.Origin, along))) },
        });
        WidgetPart tip = hand.Grip with {
            Primitives = [new Primitive.Grip(ScalarPoint.Origin) { Radius = 4.6f, Stroke = 1.9f }],
            Readout = Some(Entry(bound, linear.Notation)),
            Style = hand.Grip.Style.Combine(new WidgetStyle {
                Stroke = Some<WidgetPaint>(high), Fill = Some<WidgetPaint>(s_ground), Halo = Some<WidgetPaint>(s_casing), HaloWidth = 1d,
                PickboxRadius = 9d, Transition = s_motion,
                States = HashMap((WidgetStyleState.Pressed, new WidgetStyle {
                    Fill = Some<WidgetPaint>(new WidgetPaint.Ramp(
                        marks.Fold((Scalar)0d, (caught, mark) => caught.Max(bound.Number().Is(mark.At))),
                        [new GradientStop(0d, high), new GradientStop(1d, s_caught)])),
                })),
            }),
        };
        ScalarPoint start = ScalarPoint.On(axis, 0d, 0d, 9d * pixels);
        ScalarPoint end = ScalarPoint.Of(tip);
        Seq<GradientStop> colors = [new GradientStop(0d, low), new GradientStop(1d, high)];
        return hand with {
            Grip = tip,
            Appearance = new HandlePaint.Ramp(colors),
            Beside = [new WidgetPart(new Primitive.Path(start, end) { Fill = new Gradient(start, end, GradientType.Linear, colors) }) {
                Group = tip,
                Shown = Some((1d - tip.In(WidgetStyleState.Hover)) * (1d - tip.In(WidgetStyleState.Pressed))),
                Role = WidgetRole.Line,
                Style = new WidgetStyle { Width = Some<Scalar>(2.4d), Halo = Some<WidgetPaint>(s_casing), HaloWidth = 2d },
            }],
        };
    }

    private static Readout Entry(Bound bound, Notation notation) => new(new ReadoutRun.Field(bound, notation), new ReadoutRun.Text($"  {bound.Name}"));

    private static Widget Reading(DarkroomState room, Rhino.Geometry.Plane plane, FrameSample sample, Bound<Fraction> mix) {
        QuantityFormat format = RhinoQuantities.Of(room.Document);
        string stops = format.Write(s_stops, sample.Stops + Light.Read(room).IfNone(0f));
        string surface = DarkroomWords.FormatList(
            sample.Object.Map(room.OwnerName).ToSeq()
            + sample.Material.Map(room.OwnerName).ToSeq()
            + sample.Distance.Map(distance => format.Write(Scale.Length.Notation, distance.Meters.ToDouble())).ToSeq(), format.Culture);
        string text = string.Join(System.Environment.NewLine, Seq(stops) + Some(surface).Filter(static held => held.Length > 0).ToSeq()
            + (room.Run.Running ? Some(DarkroomWords.Write(format.Culture, "Light.PassOld", ("view", room.Now.Label))) : None).ToSeq());
        Scalar height = -ShortRadius - (LongRadius - ShortRadius) * mix.Number() - 12d;
        PartFrame.Sized frame = new(plane);
        return new Widget(
            new WidgetPart(new Primitive.Label(text, new ScalarPoint(0d, height, 0d))) {
                Frame = frame, Role = WidgetRole.Readout, Style = new WidgetStyle { Reveal = WidgetReveal.Always },
            },
            new WidgetPart(new Primitive.Grip(new ScalarPoint(-35d, height, 0d)) { Marker = GripUserInterfaceObjectShape.Square, Radius = 5f }) {
                Frame = frame, Role = WidgetRole.Axis, Style = new WidgetStyle { Fill = Some<WidgetPaint>(sample.Color) },
            });
    }

    // --- [LANDMARKS]

    private static Seq<Landmark> ExposureMarks(DarkroomState room, Option<FrameSample> sample)
        => [Mark(0d, "Light.AsRendered"),
            .. sample.Filter(static read => read.Stops is > -3.9f and < 3.9f).Map(static read => Mark(-read.Stops, "Light.MiddleGray")).ToSeq(),
            .. Some(3.4d - room.Picture.Highlight995Stops).Filter(static stops => stops is > -3.9d and < 3.9d).Map(static stops => Mark(stops, "Light.NoBurn")).ToSeq()];

    private static Seq<Landmark> BalanceMarks(Option<FrameSample> sample, DarkroomState room)
        => [Mark(WhiteBalance.Default.White.Cct, "Light.AsRendered"), Mark(3200d, "Light.Tungsten"),
            .. sample.Bind(read => WhiteBalance.Neutral(new Vector3((float)read.Color.RgbLinear.R, (float)read.Color.RgbLinear.G, (float)read.Color.RgbLinear.B),
                    room.Picture.Working).ToOption())
                .Filter(static balance => balance.White.Cct is > 2600d and < 10400d).Map(static balance => Mark(balance.White.Cct, "Light.Neutral")).ToSeq()];

    private static Seq<Landmark> HazeMarks(Option<FrameSample> sample, DarkroomState room)
        => (from read in sample
            from distance in read.Distance
            from fog in (DepthFog(room.Stack) || Some(s_haze)).Bind(static effect => effect is Effect<Fog> { State: Fog.Depth depth } ? Some(depth) : None)
            where distance > fog.Start + UnitsNet.Length.FromMeters(2d)
            from half in fog.HalfGone(distance).ToOption()
            select Mark(half.Density.Value, "Light.HalfGone")).ToSeq();

    private static Landmark Mark(double at, string key) => new(at, DarkroomWords.Write(LocalText.Culture, key));

    private static Vector3d HazeDirection(CameraView camera, Point3d origin, Option<UnitsNet.Length> distance) {
        Vector3d forward = -camera.Pose.Frame.ZAxis;
        Vector3d flat = new(forward.X, forward.Y, 0d);
        Rhino.Geometry.Plane plane = camera.Pose.Frame;
        return (from measure in distance
                where !flat.IsTiny(RhinoMath.ZeroTolerance)
                let span = Quantities.As(measure, camera.Unit)
                let ray = origin - plane.Origin
                let seen = camera.Pose.Lens is CameraLens.Parallel ? origin - ray * plane.ZAxis * plane.ZAxis + forward * span : plane.Origin + ray / ray.Length * span
                let next = seen + flat / flat.Length * span * 0.25d
                from screen in camera.Map(CoordinateSystem.World, CoordinateSystem.Screen).ToOption()
                let movement = screen * next - screen * seen
                let projected = plane.XAxis * movement.X - plane.YAxis * movement.Y
                where !projected.IsTiny(RhinoMath.ZeroTolerance)
                select projected / projected.Length).IfNone(() => plane.XAxis * -0.82d - plane.YAxis * 0.57d);
    }
}
