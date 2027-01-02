using System.Numerics;
using NodaTime;
using Rasm.Imaging.Shading;
using Rasm.Imaging.Skies;
using Rasm.Metal.Commands;
using Rasm.Metal.Passes;
using Rasm.Metal.Pipelines;
using UnitsNet;

namespace Rasm.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SkyPlace(
    Instant Time, Angle Latitude, Angle Longitude) {
    public UnitsNet.Length Elevation { get; init; }
    public Angle North { get; init; }
    public Pressure Pressure { get; init; } = Pressure.FromKilopascals(101d);
    public UnitsNet.Temperature Temperature { get; init; } = UnitsNet.Temperature.FromKelvins(283d);
    public float Haze { get; init; }
    public ReadOnlyMemory<shading_haze> Stations { get; init; }
    public NodaTime.Duration Delay { get; init; } = NodaTime.Duration.FromSeconds(69.2d);

    public unsafe Sky Sky {
        get {
            effect_sky_place place = new() {
                time = Time.ToUnixTimeTicks() / (double)NodaConstants.TicksPerSecond, latitude = (float)Latitude.Radians, longitude = (float)Longitude.Radians,
                elevation = (float)Elevation.Meters, north = (float)North.Radians, pressure = (float)Pressure.Pascals, temperature = (float)Temperature.Kelvins, delay = (float)Delay.TotalSeconds, haze = Haze,
            };
            effect_sky_night night = default;
            effect_sky_scene seen;
            fixed (shading_haze* rows = Stations.Span)
                seen = NativeMethods.effect_sky_scene_read(&place, &night, rows, (nuint)Stations.Length);

            (Vector3 x, Vector3 y, Vector3 z) = (Atmospheres.Level(night.turn.c0), Atmospheres.Level(night.turn.c1), Atmospheres.Level(night.turn.c2));
            return Sky.Default with {
                Air = SkyAir.Earth with {
                    Elevation = Elevation,
                    Matter = SkyAir.Earth.Matter.Map((matter, index) => matter with { Extinction = ReciprocalLength.FromInverseMeters(seen.air.matter[index].extinction) }).Strict(),
                },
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
