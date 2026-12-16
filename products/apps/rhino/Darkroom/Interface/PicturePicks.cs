using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Grade;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.UI.Editing.Properties;
using Rasm.UI.Editing.Values;
using Rasm.UI.Interfaces;

namespace Darkroom.Interface;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
internal sealed partial class PickKind {
    private static readonly HueRange s_band = HueRange.Create(Vector3.Zero, new Vector3(1f / 6f), Vector3.Zero);
    private static readonly Seq<HueCurveKind> s_periodic = toSeq(HueCurveKind.Items).Filter(static kind => kind.Periodic);

    public static readonly PickKind White = new(
        places: false,
        static kind => kind is EffectKind<WhiteBalance>,
        static (effect, sample, working) => effect switch {
            Effect<WhiteBalance> held => WhiteBalance.Neutral(Linear(sample), working).Map(state => (Effect)(held with { State = state })),
            _ => Fault.Of(DarkroomReason.Missing, effect.Kind.Id),
        });

    public static readonly PickKind Hue = new(
        places: false,
        static kind => kind is EffectKind<SelectiveColor> or EffectKind<HueIsolation> or EffectKind<HueCurveGrade>,
        static (effect, sample, _) => effect switch {
            Effect<SelectiveColor> held => held.State.Range.Around(Linear(sample)).Map(range => (Effect)(held with { State = held.State with { Range = range } })),
            Effect<HueIsolation> held => held.State.Range.Around(Linear(sample)).Map(range => (Effect)(held with { State = held.State with { Range = range } })),
            Effect<HueCurveGrade> held => s_band.Around(Linear(sample))
                .Bind(around => s_periodic.FoldM(held.State, (state, curve) => state.Pinned(curve, around)).As())
                .Map(state => (Effect)(held with { State = state })),
            _ => Fault.Of(DarkroomReason.Missing, effect.Kind.Id),
        });

    public static readonly PickKind Exposure = new(
        places: false,
        static kind => kind is EffectKind<SceneExposure>,
        static (effect, sample, working) => effect switch {
            Effect<SceneExposure> held => SceneExposure.Metered(Linear(sample), working).Map(state => (Effect)(held with { State = state })),
            _ => Fault.Of(DarkroomReason.Missing, effect.Kind.Id),
        });

    public static readonly PickKind Object = new(
        places: true,
        static kind => kind.Mixes,
        static (effect, sample, _) => sample.Object.ToFin(Fault.Of(DarkroomReason.Missing, nameof(FrameSample.Object)))
            .Map(id => Owning(effect, id, static source => source is CoverageSource.Objects { Ids: var ids } ? Some(ids) : None, static ids => new CoverageSource.Objects(ids))));

    public static readonly PickKind Material = new(
        places: true,
        static kind => kind.Mixes,
        static (effect, sample, _) => sample.Material.ToFin(Fault.Of(DarkroomReason.Missing, nameof(FrameSample.Material)))
            .Map(id => Owning(effect, id, static source => source is CoverageSource.Materials { Ids: var ids } ? Some(ids) : None, static ids => new CoverageSource.Materials(ids))));

    public bool Places { get; }

    public Func<EffectKind, bool> Fits { get; }

    public static Seq<PickKind> Fitting(EffectKind kind) => toSeq(Items).Filter(pick => pick.Fits(kind));

    [UseDelegateFromConstructor]
    public partial Fin<Effect> Picked(Effect effect, FrameSample sample, Gamut working);

    private static Vector3 Linear(FrameSample sample) => new((float)sample.Color.RgbLinear.R, (float)sample.Color.RgbLinear.G, (float)sample.Color.RgbLinear.B);

    private static Effect Owning(Effect effect, Guid id, Func<CoverageSource, Option<Seq<Guid>>> held, Func<Seq<Guid>, CoverageSource> made) {
        Seq<CoverageLayer> layers = effect.Where.Layers;
        return effect with {
            Where = new Coverage(layers.Exists(layer => held(layer.Source).IsSome)
                ? layers.Map(layer => held(layer.Source).Map(ids => layer with { Source = made(ids.Add(id).Distinct()) }).IfNone(layer))
                : layers.Add(new CoverageLayer(made([id])))),
        };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class PicturePicks {
    private static readonly Property<Effect, float> s_mix = Property.Of(static (Effect held) => held.Mix);

    public static Seq<(EffectKind Kind, Property<Effect, double> Setting)> Arrows { get; } = [
        .. Arrow(Property.Of(static (SceneExposure state) => (double)state.Stops, static (state, stops) => state with { Stops = (float)stops })),
        .. Arrow(Property.Of(static (WhiteBalance state) => state.White.Cct, static (state, kelvin) => state with { White = new Wacton.Unicolour.Temperature(kelvin, state.White.Duv) })),
        .. Kinds<Bloom>().Map(static kind => (kind, Property.Of(static (Effect held) => (double)held.Mix, static (held, mix) => held with { Mix = (float)mix }) with {
            Domain = static held => s_mix.Domain(held) switch {
                Domain<float>.Measured { Scale: var scale } => new Domain<double>.Measured(scale),
                Domain<float>.Any or Domain<float>.Offered or Domain<float>.Text or Domain<float>.File => new Domain<double>.Any(),
            },
        })),
    ];

    public static Seq<Command<Effect>> Of(DarkroomState room, Seq<PickKind> picks)
        => picks.Map(pick => (Command<Effect>)Row.Change<Effect>(
            pick.Map(white: "Pick white", hue: "Pick hue", exposure: "Pick exposure", @object: "Pick object", material: "Pick material"),
            held => room.Picture.At(room.View.Held<PictureTool.Light>().Map(static light => light.At).IfNone(UnitPoint.Center))
                .ToFin(Fault.Of(DarkroomReason.Missing, nameof(PictureReading.Frame)))
                .Bind(sample => pick.Picked(held, sample, room.Picture.Working))));

    public static Fin<DarkroomState> Moved(DarkroomState room, UnitPoint at)
        => room.View.Held<PictureTool.Light>()
            .ToFin(Fault.Of(DarkroomReason.Missing, nameof(PictureTool.Light)))
            .Bind(light => light.Picking.Bind(pick => room.Effect.Filter(effect => pick.Fits(effect.Kind)).Map(effect => (Pick: pick, Effect: effect)))
                .Traverse(held => room.Picture.At(at).ToFin(Fault.Of(DarkroomReason.Missing, at)).Bind(sample => held.Pick.Picked(held.Effect, sample, room.Picture.Working)))
                .As()
                .Bind(picked => picked.Match(Some: effect => room.Stack.Applied(new EffectEdit.Replace(effect)), None: () => room.Stack))
                .Map(stack => room.Tooled(Some<PictureTool>(light with { At = at })) with { Stack = stack }));

    private static Seq<EffectKind> Kinds<T>() where T : class, IEffect<T> => toSeq(EffectCatalog.Standard.Kinds.OfType<EffectKind<T>>()).Map(static EffectKind (kind) => kind);

    private static Seq<(EffectKind Kind, Property<Effect, double> Setting)> Arrow<T>(Property<T, double> setting) where T : class, IEffect<T>
        => Kinds<T>().Map(kind => (kind, setting.Under<Effect>(
            static effect => effect is Effect<T> held ? Some(held.State) : None,
            static (effect, state) => effect is Effect<T> held ? held with { State = state } : Fault.Of(DarkroomReason.Missing, effect.Kind.Id))));
}
