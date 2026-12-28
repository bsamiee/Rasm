using System.Numerics;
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
            => Fault.Unless(rig.Cards.IsEmpty, RhinoReason.Unsupported, nameof(StudioRig.Cards)).Bind(_ => (
                rig.Lamps.Map((lamp, index) => Colored(lamp.Temperature, lamp.Gel, lamp.Light).Map(color => {
                    RigEmitter emitter = lamp.Emitter switch {
                        _ when lamp.Coned => new RigEmitter.SpotLight(lamp.Beam / 2, 1d - lamp.Blend),
                        StudioEmitter.Disc or StudioEmitter.Rectangle => new RigEmitter.RectangularLight(lamp.Aspect),
                        StudioEmitter.Bulb => new RigEmitter.PointLight(),
                        StudioEmitter.Sun => new RigEmitter.DirectionalLight(),
                    };
                    return new RigLight($"{lamp.Role}{index}", lamp.Role.ToString(), emitter, lamp.Azimuth, lamp.Elevation, rig.Distance, lamp.Size, lamp.Stops, color,
                        emitter is RigEmitter.DirectionalLight ? Light.ConstantAttenuationVector : Light.InverseSquaredAttenuationVector);
                }))
                + (rig.Sky.Level > 0f
                    ? Seq(Colored(rig.Sky.Temperature, rig.Sky.Gel, rig.Sky.Light).Map(color => new RigLight(nameof(StudioRig.Sky), nameof(StudioRig.Sky), new RigEmitter.AmbientLight(),
                        Angle.Zero, Angle.Zero, 0d, Angle.Zero, double.Log2(rig.Sky.Level), color, Light.ConstantAttenuationVector)))
                    : [])).Traverse(identity).As());
    }

    private static Fin<LightColor> Colored(Temperature body, Gel gel, Vector3 light)
        => body.Kelvins > 0d && gel.Light == Vector3.One ? Fin.Succ<LightColor>(body) : ColorFilter.Validated(light.X, light.Y, light.Z).Map<LightColor>(static held => held);
}
