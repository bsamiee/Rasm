using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rhino.Display;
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

        [Description("Rig of the lights that stand around a subject, whose colors a model holds by a gamma. Each keeps its direction, the angle it covers and its light on the subject, and all take one distance. A light without the name of a role is an accent")]
        public static StudioRig Of(Seq<RigLight> lights, float gamma) {
            Seq<double> reaches = lights.Filter(static light => light.Emitter is not (RigEmitter.AmbientLight or RigEmitter.DirectionalLight)).Map(static light => light.Distance).Strict();
            return new() {
                Distance = reaches.IsEmpty ? StudioRig.Default.Distance : (float)double.Max(reaches.Sum() / reaches.Count, 1d),
                Sky = lights.Find(static light => light.Emitter is RigEmitter.AmbientLight).Map(light => Seen(light, gamma) switch {
                    var (gel, brightness) => StudioSky.Even with { Level = brightness, Gel = gel },
                }).IfNone(StudioSky.None),
                Lamps = lights.Choose(light => Lamp(light).Map(lamp => Seen(light, gamma) switch {
                    var (gel, brightness) => lamp with {
                        Role = Enum.TryParse(light.Name, out StudioRole role) ? role : StudioRole.Accent,
                        Azimuth = light.Azimuth,
                        Elevation = light.Elevation,
                        Size = UnitMath.Max(light.Size, StudioLamp.Sun.Size),
                        Stops = float.Log2(brightness),
                        Gel = gel,
                    },
                })).Strict(),
                Cards = [],
            };
        }
    }

    private static Option<StudioLamp> Lamp(RigLight light)
        => light.Emitter switch {
            RigEmitter.PointLight => StudioLamp.Bulb,
            RigEmitter.SpotLight spot => StudioLamp.Spot with { Beam = 2 * spot.Angle, Blend = (float)(1d - spot.HotSpot) },
            RigEmitter.RectangularLight face => StudioLamp.SquareSoftbox with { Aspect = (float)face.Aspect },
            RigEmitter.LinearLight line => StudioLamp.SquareSoftbox with { Aspect = (float)(double.Tan((double)light.Size.Radians / 2d) / double.Tan((double)line.Width.Radians / 2d)) },
            RigEmitter.DirectionalLight => StudioLamp.Sun,
            RigEmitter.AmbientLight => None,
        };

    private static (Gel Gel, float Brightness) Seen(RigLight light, float gamma) {
        Vector3 color = light.Color switch {
            Color diffuse => Color4f.ApplyGamma(new Color4f(diffuse), gamma) switch { var linear => new Vector3(linear.R, linear.G, linear.B) },
            UnitsNet.Temperature or ColorFilter => Gamut.StandardRgb.Linear(light.Color.Light) switch { var linear => new Vector3(linear.X, linear.Y, linear.Z) },
        };
        return (Gel.Of(color), (float)double.Exp2(light.Stops) * (light.Color is Color ? Vector3.Dot(Gamut.StandardRgb.Luminance, color) : 1f));
    }

    private static Fin<LightColor> Colored(UnitsNet.Temperature body, Gel gel, Vector3 light)
        => body.Kelvins > 0d && gel.Light == Vector3.One ? Fin.Succ<LightColor>(body) : ColorFilter.Validated(light.X, light.Y, light.Z).Map<LightColor>(static held => held);
}
