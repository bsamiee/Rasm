using Rasm.Imaging.Analysis;
using Rasm.RhinoCommon.Documents.Objects;

namespace Rasm.RhinoCommon.Render.Lighting;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record RigPreset(string Name, Seq<RigLight> Lights) {
    public static Seq<RigPreset> Items { get; } = StudioRig.Items.Filter(static rig => rig.Cards.IsEmpty)
        .Map(static rig => new RigPreset(rig.Title, rig.Lamps.Map((lamp, index) => Lit(lamp, index, rig.Distance)).Strict())).Strict();

    private static RigLight Lit(StudioLamp lamp, int index, double distance) {
        RigEmitter emitter = lamp.Beam.Map<RigEmitter>(static beam => new RigEmitter.SpotLight(beam.Angle / 2, 1d - (float)beam.Blend)).IfNone(() => lamp.Emitter switch {
            StudioEmitter.Disc or StudioEmitter.Square => new RigEmitter.RectangularLight(),
            StudioEmitter.Bulb => new RigEmitter.PointLight(),
            StudioEmitter.Sun => new RigEmitter.DirectionalLight(),
        });
        return new($"{lamp.Role}{index}", lamp.Role.ToString(), emitter, lamp.Azimuth, lamp.Elevation, distance, lamp.Size, lamp.Stops,
            lamp.Temperature.Map<LightColor>(static temperature => temperature).IfNone(static () => System.Drawing.Color.White), RigMatch.Falloff(emitter));
    }
}
