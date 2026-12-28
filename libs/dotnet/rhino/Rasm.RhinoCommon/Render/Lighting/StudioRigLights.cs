using Rasm.Imaging.Analysis;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using UnitsNet;

namespace Rasm.RhinoCommon.Render.Lighting;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class StudioRigLights {
    extension(StudioRig rig) {
        public Fin<Seq<RigLight>> Lights
            => Fault.Unless(rig.Cards.IsEmpty, RhinoReason.Unsupported, rig.Title).Bind(_ => (
                rig.Lamps.Map((lamp, index) => Colored(lamp.Color).Map(color => {
                    RigEmitter emitter = lamp.Beam.Map<RigEmitter>(static beam => new RigEmitter.SpotLight(beam.Angle / 2, 1d - (float)beam.Blend)).IfNone(() => lamp.Emitter switch {
                        StudioEmitter.Disc or StudioEmitter.Square => new RigEmitter.RectangularLight(),
                        StudioEmitter.Bulb => new RigEmitter.PointLight(),
                        StudioEmitter.Sun => new RigEmitter.DirectionalLight(),
                    });
                    return new RigLight($"{lamp.Role}{index}", lamp.Role.ToString(), emitter, lamp.Azimuth, lamp.Elevation, rig.Distance, lamp.Size, lamp.Stops, color,
                        emitter is RigEmitter.DirectionalLight ? Light.ConstantAttenuationVector : Light.InverseSquaredAttenuationVector);
                }))
                + rig.Ambient.Map(static sky => Colored(sky.Gel).Map(color => new RigLight(nameof(StudioRig.Ambient), nameof(StudioRig.Ambient), new RigEmitter.AmbientLight(),
                    Angle.Zero, Angle.Zero, 0d, Angle.Zero, sky.Stops, color, Light.ConstantAttenuationVector))).ToSeq()).Traverse(identity).As());
    }

    private static Fin<LightColor> Colored(LampColor color)
        => color switch {
            Temperature temperature => Fin.Succ<LightColor>(temperature),
            Gel { Light: var filter } => ColorFilter.Validated(filter.X, filter.Y, filter.Z).Map<LightColor>(static held => held),
        };
}
