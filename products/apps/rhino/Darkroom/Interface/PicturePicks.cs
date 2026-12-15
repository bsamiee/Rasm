using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Grade;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Interfaces;
using Wacton.Unicolour;

namespace Darkroom.Interface;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
internal sealed partial class PickKind {
    private static readonly HueRange s_band = HueRange.Create(Vector3.Zero, new Vector3(1f / 6f), Vector3.Zero);
    private static readonly Seq<HueCurveKind> s_periodic = [HueCurveKind.HueHue, HueCurveKind.HueSat, HueCurveKind.HueLum, HueCurveKind.HueFx];

    public static readonly PickKind White = new(
        static kind => kind.StateType == typeof(WhiteBalance),
        static (effect, light, working) => effect switch {
            Effect<WhiteBalance> held => WhiteBalance.Neutral(light, working).Map(state => (Effect)(held with { State = state })),
            _ => Fault.Of(DarkroomReason.Missing, effect.Kind.Id),
        });

    public static readonly PickKind Hue = new(
        static kind => kind.StateType == typeof(SelectiveColor) || kind.StateType == typeof(HueIsolation) || kind.StateType == typeof(HueCurveGrade),
        static (effect, light, _) => effect switch {
            Effect<SelectiveColor> held => held.State.Range.Around(light).Map(range => (Effect)(held with { State = held.State with { Range = range } })),
            Effect<HueIsolation> held => held.State.Range.Around(light).Map(range => (Effect)(held with { State = held.State with { Range = range } })),
            Effect<HueCurveGrade> held => s_band.Around(light)
                .Bind(around => s_periodic.FoldM(held.State, (state, curve) => state.Pinned(curve, around)).As())
                .Map(state => (Effect)(held with { State = state })),
            _ => Fault.Of(DarkroomReason.Missing, effect.Kind.Id),
        });

    public static readonly PickKind Exposure = new(
        static kind => kind.StateType == typeof(SceneExposure),
        static (effect, light, working) => effect switch {
            Effect<SceneExposure> held => SceneExposure.Metered(light, working).Map(state => (Effect)(held with { State = state })),
            _ => Fault.Of(DarkroomReason.Missing, effect.Kind.Id),
        });

    public Func<EffectKind, bool> Fits { get; }

    [UseDelegateFromConstructor]
    public partial Fin<Effect> Picked(Effect effect, Vector3 light, Gamut working);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class PicturePicks {
    public static Seq<(EffectKind Kind, Property<Effect, double> Setting, double Span)> Arrows { get; } = Seq(
            (State: typeof(SceneExposure), Setting: Lifted(Property.Of(static (SceneExposure state) => (double)state.Stops, static (state, stops) => state with { Stops = (float)stops })), Span: 4d),
            (State: typeof(WhiteBalance), Setting: Lifted(Property.Of(static (WhiteBalance state) => state.White.Cct, static (state, kelvin) => state with { White = new Temperature(kelvin, state.White.Duv) })), Span: 4000d),
            (State: typeof(Bloom), Setting: Property.Of(static (Effect held) => (double)held.Mix, static (held, mix) => held with { Mix = (float)mix }), Span: 1d))
        .Choose(static arrow => EffectCatalog.Standard.Kinds.Find(kind => kind.StateType == arrow.State).Map(kind => (Kind: kind, arrow.Setting, arrow.Span)));

    public static Seq<Command<Effect>> Of(DarkroomState room, Effect effect)
        => toSeq(PickKind.Items).Filter(pick => pick.Fits(effect.Kind)).Map(pick => (Command<Effect>)Row.Change<Effect>(
            pick.Map(white: "Pick white", hue: "Pick hue", exposure: "Pick exposure"),
            held => room.Picture.At(room.View.Tool.Bind(static tool => tool switch {
                PictureTool.Light light => Some(light.At),
                PictureTool.Strip or PictureTool.Compare or PictureTool.Stops or PictureTool.Frame => None,
            }).IfNone(UnitPoint.Center))
                .ToFin(Fault.Of(DarkroomReason.Missing, nameof(PictureReading.Frame)))
                .Bind(sample => pick.Picked(held, Linear(sample), room.Picture.Working))));

    public static Fin<DarkroomState> Moved(DarkroomState room, UnitPoint at)
        => room.View.Tool.Bind(static tool => tool switch {
            PictureTool.Light light => Some(light),
            PictureTool.Strip or PictureTool.Compare or PictureTool.Stops or PictureTool.Frame => None,
        })
            .ToFin(Fault.Of(DarkroomReason.Missing, nameof(PictureTool.Light)))
            .Bind(light => light.Picking.Bind(pick => room.Effect.Filter(effect => pick.Fits(effect.Kind)).Map(effect => (Pick: pick, Effect: effect)))
                .Traverse(held => room.Picture.At(at).ToFin(Fault.Of(DarkroomReason.Missing, at)).Bind(sample => held.Pick.Picked(held.Effect, Linear(sample), room.Picture.Working)))
                .As()
                .Bind(picked => picked.Match(Some: effect => room.Stack.Applied(new EffectEdit.Replace(effect)), None: () => Fin.Succ(room.Stack)))
                .Map(stack => room.Tooled(Some<PictureTool>(light with { At = at })) with { Stack = stack }));

    private static Vector3 Linear(FrameSample sample) => new((float)sample.Color.RgbLinear.R, (float)sample.Color.RgbLinear.G, (float)sample.Color.RgbLinear.B);

    private static Property<Effect, double> Lifted<T>(Property<T, double> setting) where T : class, IEffect<T>
        => setting.Under<Effect>(static effect => effect is Effect<T> held ? Some(held.State) : None, static (effect, state) => effect is Effect<T> held ? held with { State = state } : effect);
}
