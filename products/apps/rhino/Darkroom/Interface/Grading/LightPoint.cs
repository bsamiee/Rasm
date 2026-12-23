using Darkroom.Interface.Lighting;
using Darkroom.Interface.Picture;
using Darkroom.Looks;
using MathNet.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Effects.Atmosphere;
using Rasm.Imaging.Effects.Optics;
using Rasm.Imaging.Pixels;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Viewport.Cameras;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rasm.Skia.Editing.Properties;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Editing.Values;
using Rasm.Skia.Editing;
using Rasm.Skia.Interfaces;
using Rasm.Skia.Styling;
using Rhino.ApplicationSettings;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino;
using System.Globalization;
using Wacton.Unicolour;

namespace Darkroom.Interface.Grading;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class LightPoint {
    private const double ShortRadius = 30d;
    private const double LongRadius = 117d;
    private const double ArrowLength = 72d;
    private const double ArrowWidth = 2.4d;
    private const double GripRadius = 4.6d;
    private const double GripStroke = 1.9d;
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
        Effect.Setting(Property.Of(static (WhiteBalance balance) => balance.White.Cct,
            static (balance, kelvin) => balance with { White = new Wacton.Unicolour.Temperature(kelvin, balance.White.Duv) }))) with { Name = Warmth.Name };

    internal static Property<DarkroomState, double> Tint { get; } = Base<WhiteBalance, double>(
        Effect.Setting(Property.Of(static (WhiteBalance balance) => balance.White.Duv,
            static (balance, duv) => balance with { White = new Wacton.Unicolour.Temperature(balance.White.Cct, duv) })));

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
        Basis<Bloom>() with { Mix = 0f }, editsMix: true) with { Name = nameof(Glow) };

    public static bool IsJudgingKey(Key key) => key.Within(Light.Key) || key.Within(Warmth.Key) || key.Within(Kelvin.Key) || key.Within(Tint.Key);

    internal static Property<DarkroomState, TValue> Base<T, TValue>(Property<Effect, TValue> setting) where T : class, IEffect<T> where TValue : notnull
        => Prepared(setting, static stack => stack.Base<T>(), Basis<T>());

    private static Effect Basis<T>() where T : class, IEffect<T> => EffectCatalog.Standard.Kinds.First(static kind => kind is EffectKind<T>).First;

    private static Option<Effect> DepthFog(EffectChain stack)
        => stack.Effects.Find(static effect => effect is Effect<Fog> { State: Fog.Depth, Plain: true });

    private static Property<DarkroomState, TValue> Prepared<TValue>(Property<Effect, TValue> setting, Func<EffectChain, Option<Effect>> first, Effect basis,
        bool editsMix = false)
        where TValue : notnull {
        Option<Effect> Read(DarkroomState room) => first(room.Stack) || Some(basis);
        Fin<DarkroomState> Apply(DarkroomState room, Effect next) {
            Effect active = next with { On = true, Mix = next.Mix is 0f && !editsMix ? 1f : next.Mix };
            return first(room.Stack).Match(
                Some: held => room.Stack.Applied(new EffectEdit.Replace(active with { Id = held.Id })),
                None: () => room.Stack.TryInsert(active, Enumerable.InfiniteSequence(0, 1).Select(index => index is 0 ? basis.Id : Guid.CreateVersion7()))
                    .Map(static inserted => inserted.Stack)).Map(stack => room with { Stack = stack });
        }

        return setting.Under<DarkroomState>(Read, Apply) with {
            Default = Some<Func<DarkroomState, Option<TValue>>>(room => setting.Read(LookLibrary.Basis(room.BaseLook, first(room.Stack).IfNone(basis)))),
        };
    }

    // --- [COMMANDS]

    internal static Seq<Command<DarkroomState>> Actions(CultureInfo culture) => [
        Sampled(DarkroomWords.Write(culture, "Light.SetMiddleGray"), Light,
            static room => Read(room).Bind(read => ExposureAt(room, -read.Stops)).Map(static stops => (float)stops)),
        Sampled(DarkroomWords.Write(culture, "Light.BalanceSample"), Warmth, static room => Neutral(room, Read(room)).Map(static balance => balance.White)),
        SceneLighting.AimAtSample,
    ];

    private static Command<DarkroomState> Sampled<T>(string label, Property<DarkroomState, T> field, Func<DarkroomState, Option<T>> read) where T : notnull
        => Row.Change<DarkroomState>(label, state => read(state).Map(value => field.Written(state, value)).IfNone(state)) with {
            Shown = state => read(state).IsSome,
        };

    private static Option<FrameSample> Read(DarkroomState room)
        => room.Picture.Sample(room.View.Spot).Filter(static sample => sample.SceneRgb.IsSome);

    private static Option<WhiteBalance> Neutral(DarkroomState state, Option<FrameSample> sample)
        => sample.Filter(static read => float.IsFinite(read.Stops)).Bind(static read => read.SceneRgb)
            .Bind(rgb => WhiteBalance.Neutral(rgb, state.Picture.Working).ToOption());

    // --- [DRAWING]

    public static Widget Of(WidgetState<DarkroomState> room, GradedFrame frame, UnitPoint at) {
        Rectangle3d sheet = frame.Camera.Sheet;
        Rhino.Geometry.Plane plane = sheet.Plane with { Origin = sheet.PointAt(at) };
        DarkroomState state = room.Value;
        Option<FrameSample> sample = frame.At(at);
        QuantityFormat format = RhinoQuantities.Of(room.Document);
        Bound<UnitPoint> spot = room.Of(static state => state.View.Spot);
        Handle center = sheet.Point(spot).Gripped(static part => part with {
            Primitives = [new Primitive.Grip(ScalarPoint.Origin)],
            Readout = None,
            Style = GripStyle(s_white, 4.2d) with { PickboxRadius = 11d },
        });
        Scalar pixels = new Scalar.PointAt(center.Grip);
        Handle light = Arrow(room, Light with { Domain = current => new Domain<float>.Measured(ToneScope.ExposureScale(Light.Domain(current))) },
            plane, plane.YAxis, pixels, ArrowLength, 46d, ExposureMarks(state, sample), s_ground, s_white);
        Readout exposure = sample.Filter(read => room.Holds(Light) && read.SceneRgb.IsSome)
            .Map(read => (Readout)DarkroomWords.Write(format.Culture, "Light.NowReads", ("stops", Stops(format, read.Stops + ExposureGain(state)))))
            .IfNone(new Readout());
        Option<WhiteBalance> neutral = Neutral(state, sample);
        string balance = DarkroomWords.Write(format.Culture, "Light.BalanceSample");
        Option<StateEdit> white = neutral.Map(target => room.Press(balance, current => Warmth.Written(current, target.White)));
        Handle warmth = Arrow(room, Kelvin, plane, plane.XAxis, pixels, ArrowLength, 46d / 900d, BalanceMarks(neutral),
            new ColorBinding.Set(new Unicolour(ColourSpace.Rgb, 0.56d, 0.8d, 1d)),
            new ColorBinding.Set(new Unicolour(ColourSpace.Rgb, 1d, 0.8d, 0.38d)))
            .Gripped(grip => grip with {
                Secondary = white,
                Tooltip = white.Map(_ => balance),
            });
        Option<Widget> haze = frame.Channels.Exists(static channel => channel == GuideRole.Depth.Channel) ? Some<Widget>(Arrow(room, Haze, plane,
            HazeDirection(frame.Camera, plane.Origin, sample.Bind(static read => read.Distance)), pixels, ArrowLength - 10d, 190d,
            (from read in sample
             from distance in read.Distance
             from fog in (DepthFog(state.Stack) || Some(s_haze)).Bind(static effect => effect is Effect<Fog> { State: Fog.Depth depth } ? Some(depth) : None)
             from half in fog.HalfGone(distance).ToOption()
             select Mark(half.Density.Value, "Light.HalfGone")).ToSeq(), s_clear, s_mist)) : None;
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
        Seq<(Widget Widget, Scalar Hover, Scalar Pressed)> hands = (Seq<Widget>(light with { Follows = exposure }, warmth, ring) + haze.ToSeq()).Map(static hand => (
            hand, Active(hand, WidgetStyleState.Hover), Active(hand, WidgetStyleState.Pressed))).Strict();
        Scalar hovered = hands.Fold((Scalar)0d, static (seen, hand) => seen.Max(hand.Hover));
        Scalar pressed = hands.Fold((Scalar)0d, static (seen, hand) => seen.Max(hand.Pressed));
        Widget instruments = Monoid.combine(hands.Map(hand => Faded(hand.Widget,
            1d - 0.65d * (pressed - hand.Pressed) - 0.55d * (1d - pressed) * (hovered - hand.Hover)))).Styled(new WidgetStyleSheet(HashMap(
            ((WidgetRole.Rail, Option<uint>.None), new WidgetStyle {
                Width = Some<Scalar>(3.4d), Halo = Some<WidgetPaint>(s_casing), HaloWidth = 2.4d, Transition = s_motion,
                States = HashMap((WidgetStyleState.Pressed, new WidgetStyle { Width = Some<Scalar>(5d) })),
            }))));
        Widget spotPick = DarkroomModel.PickSurface(room, frame, new Key.Named(nameof(DarkroomView.Spot)), nameof(DarkroomView.Spot), static (current, point)
            => current with { View = current.View with { Spot = point } });
        return spotPick + instruments + (Widget)center
            + sample.Filter(static read => read.SceneRgb.IsSome)
                .Map(read => Reading(room, format, plane, read, mix, (1d - hovered) * (1d - pressed), white)).IfNone(Widget.Empty);
    }

    private static Widget Faded(Widget widget, Scalar opacity) => widget with {
        Parts = widget.Parts.Map(part => part with {
            Style = part.Style with { Opacity = Some(part.Style.Opacity.IfNone(1d) * opacity) },
        }).Strict(),
    };

    private static Scalar Active(Widget hand, WidgetStyleState state) => hand.Parts.Filter(static part => part.Input is PartInput.Hold).Fold((Scalar)0d, (seen, part) => seen.Max(part.In(state)));

    private static Handle Arrow<T>(
        WidgetState<DarkroomState> room, Property<DarkroomState, T> property, Rhino.Geometry.Plane plane, Vector3d along, Scalar pixels,
        double length, double pace, Seq<Landmark> marks, ColorBinding low, ColorBinding high) where T : notnull {
        Scale scale = property.Domain(room.Value) is Domain<T>.Measured measured ? measured.Scale : Scale.Free;
        Interval normal = scale.Usual.Map(static usual => new Interval(usual.Low, usual.High)).IfNone(() => new Interval(scale.Low.At, scale.High.At));
        Scale linear = scale with {
            Curve = new ScaleCurve.Linear(),
            Landmarks = toSeq(marks.Filter(mark => normal.IncludesParameter(mark.At)).DistinctBy(static mark => mark.At)).Strict(),
        };
        Bound<T> bound = room.Of(property with { Domain = _ => new Domain<T>.Measured(linear) });
        Scalar At(double number) => (length + (number - bound.Initial()) * pace) * pixels;
        Rhino.Geometry.Plane axis = new(plane.Origin, along);
        Handle hand = Handles.Of(new Drag(new Rasm.RhinoCommon.Widgets.Interaction.Motion.Translate(bound, axis, Axes.Z) {
            Spans = [(At(linear.Low.At), At(linear.High.At))],
        }) {
            Guide = new Guide { Constraint = Some<GuideConstraint>(new GuideConstraint.OnLine(new Line(plane.Origin, along))) },
        });
        WidgetPart tip = hand.Grip with {
            Primitives = [new Primitive.Grip(ScalarPoint.Origin)],
            Readout = Some(Entry(bound, linear.Notation)),
            Style = GripStyle(high, GripRadius, Some<WidgetPaint>(new WidgetPaint.Ramp(
                linear.Landmarks.Fold((Scalar)0d, (caught, mark) => caught.Max(bound.Number().Is(mark.At))),
                [new GradientStop(0d, high), new GradientStop(1d, s_caught)]))),
        };
        ScalarPoint start = ScalarPoint.On(axis, 0d, 0d, 2d * GripRadius * pixels);
        ScalarPoint end = ScalarPoint.Of(tip);
        Seq<GradientStop> colors = [new GradientStop(0d, low), new GradientStop(1d, high)];
        return hand with {
            Grip = tip,
            Appearance = new HandlePaint.Ramp(colors),
            Beside = [new WidgetPart(new Primitive.Path(start, end) { Fill = new Gradient(start, end, GradientType.Linear, colors) }) {
                Group = tip,
                Shown = Some((1d - tip.In(WidgetStyleState.Hover)) * (1d - tip.In(WidgetStyleState.Pressed))),
                Role = WidgetRole.Line,
                Style = new WidgetStyle { Width = Some<Scalar>(ArrowWidth), Halo = Some<WidgetPaint>(s_casing), HaloWidth = GripStroke },
            }],
        };
    }

    private static WidgetStyle GripStyle(ColorBinding rim, double radius, Option<WidgetPaint> held = default)
        => new() {
            Stroke = Some<WidgetPaint>(rim), Fill = Some<WidgetPaint>(s_ground), Halo = Some<WidgetPaint>(s_casing), HaloWidth = 1d,
            Width = Some<Scalar>(GripStroke), Extent = Some<Scalar>(2d * radius), PickboxRadius = 2d * radius,
            Transition = s_motion,
            States = HashMap(
                (WidgetStyleState.Hover, new WidgetStyle { Extent = Some<Scalar>(2.5d * radius) }),
                (WidgetStyleState.Pressed, new WidgetStyle { Extent = Some<Scalar>(2.8d * radius), Fill = held || Some<WidgetPaint>(rim) })),
        };

    private static Readout Entry(Bound bound, Notation notation)
        => new(new ReadoutRun.Field(bound, notation) { Weight = Font.FontWeight.Semibold }, new ReadoutRun.Text($"  {bound.Name}"));

    private static string Stops(QuantityFormat format, double stops)
        => double.IsNegativeInfinity(stops) ? DarkroomWords.Write(format.Culture, "Light.Black") : format.Write(CoverageControls.Stops, stops);

    private static double ExposureGain(DarkroomState room)
        => room.Stack.Base<SceneExposure>().Map(static effect => effect is Effect<SceneExposure> { Runs: true } exposure
            ? exposure.Mix is 1f ? exposure.State.Stops
                : SpecialFunctions.Log1p(exposure.Mix * SpecialFunctions.Expm1(exposure.State.Stops * Constants.Ln2)) / Constants.Ln2
            : 0d).IfNone(0d);

    private static Widget Reading(WidgetState<DarkroomState> widget, QuantityFormat format, Rhino.Geometry.Plane plane,
        FrameSample sample, Bound<Fraction> mix, Scalar opacity, Option<StateEdit> balance) {
        DarkroomState room = widget.Value;
        Seq<string> details = sample.Object.Bind(id => DarkroomWords.OwnerName(room.Document, id)).ToSeq()
            + sample.Material.Bind(id => DarkroomWords.OwnerName(room.Document, id)).ToSeq()
            + sample.Distance.Map(distance => widget.Units.Format(distance)).ToSeq();
        Readout reading = new(new ReadoutRun.Text("■  ") { Accent = 1d, Size = Some<Scalar>(11d) },
            new ReadoutRun.Text(Stops(format, sample.Stops)) { Weight = Font.FontWeight.Semibold });
        Readout surface = details.IsEmpty ? new() : new(new ReadoutRun.Text($"\n{string.Join($"{format.Culture.TextInfo.ListSeparator} ", details)}"));
        Readout prior = room.Run.Running ? $"\n{DarkroomWords.Write(format.Culture, "Light.PassOld", ("view", room.Now.Label))}" : new Readout();
        Option<string> neutral = balance.Map(_ => DarkroomWords.Write(format.Culture, "Light.BalanceSample"));
        Readout correction = neutral.Map<Readout>(static label => $"\n{label}").IfNone(new Readout());
        Scalar radius = ShortRadius + (LongRadius - ShortRadius) * mix.Number();
        Unicolour color = sample.Color.ConvertToConfiguration(Gamut.StandardRgb.Configuration).MapToRgbGamut();
        return new WidgetPart(new Primitive.Label(reading + surface + correction + prior, new ScalarPoint(0d, -radius - 12d, 0d)) {
            Places = [new LabelPlace(Vector2d.Zero) { Vertical = TextVerticalAlignment.Top }, .. LabelPlace.Beside],
        }) {
            Frame = new PartFrame.Sized(plane), Role = WidgetRole.Readout, Shown = Some(opacity > 0d),
            Input = balance.Map<PartInput>(static edit => new PartInput.Press(edit)).IfNone(static () => new PartInput.Passive()),
            Tooltip = neutral,
            Style = new WidgetStyle {
                Reveal = WidgetReveal.Always, Opacity = Some(opacity), Width = Some<Scalar>(0d),
                Stroke = Some<WidgetPaint>(new Unicolour(color.Configuration, ColourSpace.Rgb, color.Rgb.Tuple, 1d)),
            },
        };
    }

    private static Option<double> ExposureAt(DarkroomState room, double delta) {
        double mix = room.Stack.Base<SceneExposure>().Map(static effect => (double)effect.Mix).Filter(static share => share > 0d).IfNone(1d);
        return Some(mix is 1d ? delta : SpecialFunctions.Log1p(SpecialFunctions.Expm1(delta * Constants.Ln2) / mix) / Constants.Ln2).Filter(stops => double.IsFinite(stops)
            && (Light.Domain(room) is not Domain<float>.Measured measured || (stops >= measured.Scale.Low.At && stops <= measured.Scale.High.At)));
    }

    private static Seq<Landmark> ExposureMarks(DarkroomState room, Option<FrameSample> sample)
        => [Mark(SceneExposure.Default.Stops, "Light.AsRendered"),
            .. sample.Filter(static read => read.SceneRgb.IsSome).Bind(read => ExposureAt(room, -read.Stops)).Map(static at => Mark(at, "Light.MiddleGray")).ToSeq(),
            .. room.Picture.HighlightStops.Bind(at => ExposureAt(room, ScopeKind.BurnStops - at)).Map(static at => Mark(at, "Light.NoBurn")).ToSeq()];

    private static Seq<Landmark> BalanceMarks(Option<WhiteBalance> neutral)
        => [Mark(WhiteBalance.Default.White.Cct, "Light.AsRendered"), Mark(3200d, "Light.Tungsten"),
            .. neutral.Map(static balance => Mark(balance.White.Cct, "Light.Neutral")).ToSeq()];

    private static Landmark Mark(double at, string key) => new(at, DarkroomWords.Write(LocalText.Culture, key));

    private static Vector3d HazeDirection(CameraView camera, Point3d origin, Option<UnitsNet.Length> distance) {
        Vector3d forward = -camera.Pose.Frame.ZAxis;
        Vector3d flat = new(forward.X, forward.Y, 0d);
        Rhino.Geometry.Plane plane = camera.Pose.Frame;
        return (from measure in distance
                where !flat.IsTiny(RhinoMath.ZeroTolerance)
                let span = Quantities.As(measure, camera.Unit)
                let ray = origin - plane.Origin
                let at = ray * forward
                where at > RhinoMath.ZeroTolerance
                let seen = camera.Pose.Lens is CameraLens.Parallel ? origin + forward * (span - at) : plane.Origin + ray * (span / at)
                let next = seen + flat / flat.Length * span * 0.25d
                from screen in camera.Map(CoordinateSystem.World, CoordinateSystem.Screen).ToOption()
                let movement = screen * next - screen * seen
                let projected = plane.XAxis * movement.X - plane.YAxis * movement.Y
                where !projected.IsTiny(RhinoMath.ZeroTolerance)
                let direction = projected / projected.Length
                where double.Abs(direction * plane.XAxis) >= 0.25d
                select direction).IfNone(() => -plane.XAxis * double.Cos(double.Pi / 5d) - plane.YAxis * double.Sin(double.Pi / 5d));
    }
}
