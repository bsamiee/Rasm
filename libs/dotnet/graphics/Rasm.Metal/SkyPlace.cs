using System.ComponentModel;
using System.Numerics;
using NodaTime;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Skies;
using Rasm.Metal.Commands;
using Rasm.Metal.Passes;
using UnitsNet;

namespace Rasm.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A place on Earth at a time, with the sun, moon and stars that stand over it then, within 0.02 degrees from 1900 to 2100")]
public sealed record SkyPlace(
    Instant Time, [property: Description("North of the equator above 0")] Angle Latitude, [property: Description("East of Greenwich above 0")] Angle Longitude) {
    [Description("Height of the ground above sea level")]
    public UnitsNet.Length Elevation { get; init; }

    [Description("Way north lies in the world, turned from its second axis toward the first")]
    public Angle North { get; init; }

    [Description("Pressure of the air there, which lifts what stands near the horizon. 0 for none")]
    public Pressure Pressure { get; init; } = Pressure.FromKilopascals(101d);

    public UnitsNet.Temperature Temperature { get; init; } = UnitsNet.Temperature.FromKelvins(283d);

    [Description("Time the turning Earth has fallen behind even time. 69.2 seconds since 2017")]
    public NodaTime.Duration Delay { get; init; } = NodaTime.Duration.FromSeconds(69.2d);

    [Description("The sky there for a person to bend: air over its ground, sun and moon where they stand, the stars turned to it, and a white that suits their light")]
    public unsafe Sky Sky {
        get {
            effect_sky_place place = new() {
                time = Time.ToUnixTimeTicks() / (double)NodaConstants.TicksPerSecond, latitude = (float)Latitude.Radians, longitude = (float)Longitude.Radians,
                elevation = (float)Elevation.Meters, north = (float)North.Radians, pressure = (float)Pressure.Pascals, temperature = (float)Temperature.Kelvins, delay = (float)Delay.TotalSeconds,
            };
            effect_sky_night night = default;
            effect_sky_scene seen = NativeMethods.effect_sky_scene_read(&place, &night);
            (Vector3 x, Vector3 y, Vector3 z) = (Atmospheres.Level(night.turn.c0), Atmospheres.Level(night.turn.c1), Atmospheres.Level(night.turn.c2));
            return Sky.Default with {
                Air = SkyAir.Earth with { Elevation = Elevation },
                Lights = [Light(seen.bodies[0]), Light(seen.bodies[1])],
                White = Luminance.FromCandelasPerSquareMeter(1d / seen.exposure),
                Night = SkyNight.Clear with { Turn = Quaternion.CreateFromRotationMatrix(new Matrix4x4(x.X, x.Y, x.Z, 0f, y.X, y.Y, y.Z, 0f, z.X, z.Y, z.Z, 0f, 0f, 0f, 0f, 1f)) },
            };

            static SkyLight Light(effect_sky_body body)
                => new(Atmospheres.Level(body.direction)) {
                    Body = new SkyBody { AngularRadius = Angle.FromRadians(body.angular_radius), Light = body.light, Limb = body.limb },
                    Lit = body.lit == Vector3.Zero ? None : Some(Atmospheres.Level(body.lit)), North = Atmospheres.Level(body.north),
                };
        }
    }
}

[Description("A sun or moon as a lamp so far away that its light comes from one direction")]
public sealed record SkyLamp(
    [property: Description("Direction toward it in the world")] Vector3 Direction, Angle Radius,
    [property: Description("Light of its face in the values of the picture, linear Rec.709")] Vector3 Radiance);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SkyLamps {
    extension(Sky sky) {
        [Description("The suns and moons as they light a place in the world, after the air and before any cloud. Dark once they have set. A panorama without discs lights the same scene beside them")]
        public unsafe Seq<SkyLamp> Lamps(Vector3 place = default) {
            effect_sky_scene seen = Atmospheres.Lit(sky, new Camera(Matrix4x4.CreateTranslation(place), new Projection.Equirectangular(PixelExtent.Reference), None));
            metal_light[] lights = new metal_light[sky.Lights.Count];
            fixed (metal_light* first = lights)
                return toSeq(lights).Take((int)NativeMethods.effect_sky_lights_read(&seen, first))
                    .Map(static light => new SkyLamp(Atmospheres.Level(light.center), Angle.FromRadians(light.angular_radius), light.radiance)).Strict();
        }
    }
}
