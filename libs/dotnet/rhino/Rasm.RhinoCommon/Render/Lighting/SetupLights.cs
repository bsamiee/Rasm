using System.ComponentModel;
using System.Drawing;
using System.Numerics;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Color;
using Rasm.Metal;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rhino.Display;
using UnitsNet;

namespace Rasm.RhinoCommon.Render.Lighting;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SetupLights {
    extension(LightingSetup setup) {
        [Description("Lights of a model that light a subject as the setup does, the sun of a clear day, the slope and the rim among them. A graded sky becomes even light. Cards are refused, as a model has no light that holds others back")]
        public Fin<Seq<RigLight>> Lights => Fault.Unless(setup.Cards.IsEmpty, RhinoReason.Unsupported, nameof(LightingSetup.Cards)).Bind(_ => Standing(setup.Plain));

        [Description("Setup of the lights that stand around a subject, whose colors a model holds by a gamma. Each keeps its direction, its distance, the angle it covers and its light on the subject. A light without the name of a role is an accent")]
        public static LightingSetup Around(Seq<RigLight> lights, float gamma)
            => LightingSetup.Unlit with {
                Sky = lights.Find(static light => light.Emitter is RigEmitter.AmbientLight).Map(light => Seen(light, gamma) switch {
                    var (gel, brightness) => LightSky.Even with { Level = brightness, Gel = gel },
                }).IfNone(LightSky.None),
                Lamps = lights.Choose(light => Lamp(light).Map(lamp => Seen(light, gamma) switch {
                    var (gel, brightness) => lamp with {
                        Role = toSeq(Enum.GetValues<LightRigRole>()).Find(role => string.Equals(role.ToString(), light.Name, StringComparison.Ordinal)).IfNone(LightRigRole.Accent),
                        Azimuth = light.Azimuth,
                        Elevation = light.Elevation,
                        Distance = (float)light.Distance,
                        Size = UnitMath.Max(light.Size, LightRigLamp.Sun.Size),
                        Stops = float.Log2(brightness),
                        Gel = gel,
                    },
                })).Filter(static lamp => float.IsFinite(lamp.Stops)).Strict(),
            };
    }

    private static Fin<Seq<RigLight>> Standing(LightingSetup plain)
        => (plain.Lamps.Map(static (lamp, index) => Colored(lamp.Temperature, lamp.Gel, lamp.Light).Map(color => Lit(lamp, index, color)))
            + (plain.Sky.Level > 0f
                ? Seq(Colored(plain.Sky.Temperature, plain.Sky.Gel, plain.Sky.Light).Map(color => new RigLight(nameof(LightingSetup.Sky), nameof(LightingSetup.Sky), new RigEmitter.AmbientLight(),
                    Angle.Zero, Angle.Zero, 0d, Angle.Zero, double.Log2(plain.Sky.Level), color, Light.ConstantAttenuationVector)))
                : [])).Traverse(identity).As();

    private static RigLight Lit(LightRigLamp lamp, int index, LightColor color) {
        RigEmitter emitter = lamp.Shape switch {
            LampShape.Distant => new RigEmitter.DirectionalLight(),
            LampShape.Tube => new RigEmitter.LinearLight(Angle.FromRadians(2d * double.Atan(double.Tan((double)lamp.Size.Radians / 2d) / lamp.Aspect))),
            _ when lamp.Coned => new RigEmitter.SpotLight(lamp.Beam / 2, 1d - lamp.Blend),
            LampShape.Rectangle or LampShape.Ellipse => new RigEmitter.RectangularLight(lamp.Aspect),
            LampShape.Sphere => new RigEmitter.PointLight(),
        };
        return new($"{lamp.Role}{index}", lamp.Role.ToString(), emitter, lamp.Azimuth, lamp.Elevation, lamp.Distance, lamp.Size, lamp.Stops, color,
            emitter is RigEmitter.DirectionalLight ? Light.ConstantAttenuationVector : Light.InverseSquaredAttenuationVector);
    }

    private static Option<LightRigLamp> Lamp(RigLight light)
        => light.Emitter switch {
            RigEmitter.PointLight => LightRigLamp.Bulb,
            RigEmitter.SpotLight spot => LightRigLamp.Spot with { Beam = 2 * spot.Angle, Blend = (float)(1d - spot.HotSpot) },
            RigEmitter.RectangularLight face => LightRigLamp.SquareSoftbox with { Aspect = (float)face.Aspect },
            RigEmitter.LinearLight line => LightRigLamp.Tube with { Aspect = (float)(double.Tan((double)light.Size.Radians / 2d) / double.Tan((double)line.Width.Radians / 2d)) },
            RigEmitter.DirectionalLight => LightRigLamp.Sun,
            RigEmitter.AmbientLight => None,
        };

    private static (LightGel Gel, float Brightness) Seen(RigLight light, float gamma) {
        Vector3 color = light.Color switch {
            Color diffuse => Color4f.ApplyGamma(new Color4f(diffuse), gamma) switch { var linear => new Vector3(linear.R, linear.G, linear.B) },
            UnitsNet.Temperature or ColorFilter => Gamut.StandardRgb.Linear(light.Color.Light) switch { var linear => new Vector3(linear.X, linear.Y, linear.Z) },
        };
        return (LightGel.Of(color), (float)double.Exp2(light.Stops) * (light.Color is Color ? Vector3.Dot(Gamut.StandardRgb.Luminance, color) : 1f));
    }

    private static Fin<LightColor> Colored(UnitsNet.Temperature body, LightGel gel, Vector3 light)
        => body.Kelvins > 0d && gel.Light == Vector3.One ? Fin.Succ<LightColor>(body) : ColorFilter.Validated(light.X, light.Y, light.Z).Map<LightColor>(static held => held);
}
