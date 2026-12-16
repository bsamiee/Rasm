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
    private static readonly Seq<HueCurveKind> s_periodic = toSeq(HueCurveKind.Items).Filter(static kind => kind.Periodic);

    public static readonly PickKind White = new(
        static kind => kind is EffectKind<WhiteBalance>,
        static (effect, light, working) => effect switch {
            Effect<WhiteBalance> held => WhiteBalance.Neutral(light, working).Map(state => (Effect)(held with { State = state })),
            _ => Fault.Of(DarkroomReason.Missing, effect.Kind.Id),
        });

    public static readonly PickKind Hue = new(
        static kind => kind is EffectKind<SelectiveColor> or EffectKind<HueIsolation> or EffectKind<HueCurveGrade>,
        static (effect, light, _) => effect switch {
            Effect<SelectiveColor> held => held.State.Range.Around(light).Map(range => (Effect)(held with { State = held.State with { Range = range } })),
            Effect<HueIsolation> held => held.State.Range.Around(light).Map(range => (Effect)(held with { State = held.State with { Range = range } })),
            Effect<HueCurveGrade> held => s_band.Around(light)
                .Bind(around => s_periodic.FoldM(held.State, (state, curve) => state.Pinned(curve, around)).As())
                .Map(state => (Effect)(held with { State = state })),
            _ => Fault.Of(DarkroomReason.Missing, effect.Kind.Id),
        });

    public static readonly PickKind Exposure = new(
        static kind => kind is EffectKind<SceneExposure>,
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
    private static readonly Property<Effect, float> s_mix = Property.Of(static (Effect held) => held.Mix);

    public static Seq<(EffectKind Kind, Property<Effect, double> Setting)> Arrows { get; } = [
        .. Arrow(Property.Of(static (SceneExposure state) => (double)state.Stops, static (state, stops) => state with { Stops = (float)stops })),
        .. Arrow(Property.Of(static (WhiteBalance state) => state.White.Cct, static (state, kelvin) => state with { White = new Temperature(kelvin, state.White.Duv) })),
        .. Kinds<Bloom>().Map(static kind => (kind, Property.Of(static (Effect held) => (double)held.Mix, static (held, mix) => held with { Mix = (float)mix }) with {
            Domain = static held => s_mix.Domain(held) switch {
                Domain<float>.Measured { Scale: var scale } => new Domain<double>.Measured(scale),
                Domain<float>.Any or Domain<float>.Offered or Domain<float>.Text or Domain<float>.File => new Domain<double>.Any(),
            },
        })),
    ];

    public static Seq<Command<Effect>> Of(DarkroomState room, Effect effect)
        => toSeq(PickKind.Items).Filter(pick => pick.Fits(effect.Kind)).Map(pick => (Command<Effect>)Row.Change<Effect>(
            pick.Map(white: "Pick white", hue: "Pick hue", exposure: "Pick exposure"),
            held => room.Picture.At(room.View.Held<PictureTool.Light>().Map(static light => light.At).IfNone(UnitPoint.Center))
                .ToFin(Fault.Of(DarkroomReason.Missing, nameof(PictureReading.Frame)))
                .Bind(sample => pick.Picked(held, Linear(sample), room.Picture.Working))));

    public static Fin<DarkroomState> Moved(DarkroomState room, UnitPoint at)
        => room.View.Held<PictureTool.Light>()
            .ToFin(Fault.Of(DarkroomReason.Missing, nameof(PictureTool.Light)))
            .Bind(light => light.Picking.Bind(pick => room.Effect.Filter(effect => pick.Fits(effect.Kind)).Map(effect => (Pick: pick, Effect: effect)))
                .Traverse(held => room.Picture.At(at).ToFin(Fault.Of(DarkroomReason.Missing, at)).Bind(sample => held.Pick.Picked(held.Effect, Linear(sample), room.Picture.Working)))
                .As()
                .Bind(picked => picked.Match(Some: effect => room.Stack.Applied(new EffectEdit.Replace(effect)), None: () => Fin.Succ(room.Stack)))
                .Map(stack => room.Tooled(Some<PictureTool>(light with { At = at })) with { Stack = stack }));

    private static Vector3 Linear(FrameSample sample) => new((float)sample.Color.RgbLinear.R, (float)sample.Color.RgbLinear.G, (float)sample.Color.RgbLinear.B);

    private static Seq<EffectKind> Kinds<T>() where T : class, IEffect<T> => toSeq(EffectCatalog.Standard.Kinds.OfType<EffectKind<T>>()).Map(static EffectKind (kind) => kind);

    private static Seq<(EffectKind Kind, Property<Effect, double> Setting)> Arrow<T>(Property<T, double> setting) where T : class, IEffect<T>
        => Kinds<T>().Map(kind => (kind, setting.Under<Effect>(
            static effect => effect is Effect<T> held ? Some(held.State) : None,
            static (effect, state) => effect is Effect<T> held ? held with { State = state } : Fault.Of(DarkroomReason.Missing, effect.Kind.Id))));
}
