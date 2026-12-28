using System.ComponentModel;
using System.Numerics;
using Metal;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Volumes;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class LitVolumes {
    internal static Work Encode(ProceduralField.Volumes volumes, PixelExtent extent)
        => Work.Draw(volumes, extent, static (scope, held, destination) =>
            from size in IO.lift(destination.Dimensions)
            from scene in held.Scene.Traverse(scope.Image).As()
            from depth in held.Depth.Traverse(scope.Image).As()
            from grids in held.Grids.MapM(grid => scope.Volume(grid.Cells))
            from drawn in scope.Record([
                new PlannedOperation(BundledNativeLibrary.Export(nameof(NativeMethods.effect_volume_plan)), pins => Stated(held, pins), size, [
                    .. scene.Map(static image => Given((uint)effect_volume_role.scene, image.Texture)), .. depth.Map(static image => Given((uint)effect_volume_role.depth, image.Texture)),
                    .. grids.Map(static (cells, number) => Given((uint)effect_volume_role.grid + (uint)number, cells)),
                    Given((uint)effect_volume_role.picture, destination.Texture) with { Filled = false },
                ]) { Wanted = 1UL << (int)effect_volume_role.picture },
            ], nameof(NativeMethods.effect_volume_plan))
            select unit);

    private static PlannedResource Given(uint role, IMTLResource resource) => new(role, Some(resource), Filled: true);

    // --- [RECORDS]

    private static unsafe nint Stated(ProceduralField.Volumes held, PinnedMemory pins) {
        VolumeScene scene = held.Settings;
        return (nint)pins.Of<effect_volume_scene>(new[] {
            new effect_volume_scene {
                view = scene.View.Parameters(camera: Atmospheres.Upright(held.Camera), seed: new HashSeed(0, 0u, held.Stream).Parameters(), frame: 0u),
                volumes = pins.Of<effect_volume>(scene.Volumes.Map(volume => Placed(volume, held)).ToArray()), volume_count = (uint)scene.Volumes.Count,
                lamps = pins.Of<metal_light>(scene.Lamps.Map(Shining).ToArray()), lamp_count = (uint)scene.Lamps.Count,
                accumulation = new metal_accumulation { exposure = 1f },
            },
        });
    }

    private static effect_volume Placed(Volume volume, ProceduralField.Volumes held) {
        float time = (float)held.Time;
        Vector3 stated = new((float)volume.SizeX.Meters, (float)volume.SizeY.Meters, (float)volume.SizeZ.Meters);
        Vector3 size = stated == Vector3.Zero ? volume.Density.Bind(number => held.Grids.At(number - 1)).Map(static grid => grid.Reading.extent).IfNone(Vector3.Zero) : stated;
        Quaternion turn = new(Atmospheres.Upright(new Vector3(volume.Turn.X, volume.Turn.Y, volume.Turn.Z)), volume.Turn.W);
        Vector3 corner = volume.Form is VolumeForm.Flame ? Vector3.Zero : Vector3.Transform(new Vector3(size.X / 2f, 0f, size.Z / 2f), turn);
        effect_volume placed = volume.Parameters(
            working: Gamut.StandardRgb, density: Read(volume.Density), temperature: Read(volume.Temperature), burning: Read(volume.Burning), color: Read(volume.Color),
            place: new field_placement { origin = Atmospheres.Upright(volume.Floor) - corner, turn = Turned(turn) },
            drift: time * Vector3.Transform(Atmospheres.Upright(volume.Wind), Quaternion.Conjugate(turn)), turnover: time * volume.Change,
            seed: new HashSeed(volume.Seed, 0u, held.Stream).Parameters(), flame_seed: new HashSeed(volume.Flame.Seed, 0u, held.Stream).Parameters());
        return placed with { flame = placed.flame with { climb = placed.flame.climb + time * volume.Rise } };

        field_picture Read(Option<int> number)
            => (from at in number
                from grid in held.Grids.At(at - 1)
                select grid.Reading with { picture = grid.Reading.picture with { form = field_picture_form.volume, slot = (uint)at } }).IfNone(default(field_picture));
    }

    [Description("Heading, tilt and spin of a turn")]
    private static Vector3 Turned(Quaternion turn) {
        float sum = 2f * float.Atan2(turn.Z, turn.W);
        float apart = 2f * float.Atan2(turn.Y, turn.X);
        return new Vector3((sum + apart) / 2f, 2f * float.Atan2(float.Hypot(turn.X, turn.Y), float.Hypot(turn.Z, turn.W)), (sum - apart) / 2f);
    }

    // --- [LAMPS]

    private static metal_light Shining(VolumeLamp lamp)
        => lamp switch {
            VolumeLamp.Distant sun => new() {
                shape = metal_light_shape.distant, center = Vector3.Normalize(Atmospheres.Upright(sun.Direction)), angular_radius = (float)sun.Radius.Radians, radiance = sun.Radiance,
            },
            VolumeLamp.Sphere globe => new() { shape = metal_light_shape.sphere, center = Atmospheres.Upright(globe.Center), across = new Vector3((float)globe.Radius.Meters, 0f, 0f), radiance = globe.Radiance },
            VolumeLamp.Face face => new() {
                shape = face.Round ? metal_light_shape.ellipse : metal_light_shape.rectangle, center = Atmospheres.Upright(face.Center), across = Atmospheres.Upright(face.Across),
                up = Atmospheres.Upright(face.Up), focus = face.Focus, radiance = face.Radiance,
            },
            VolumeLamp.Tube tube => new() {
                shape = metal_light_shape.tube, center = Atmospheres.Upright((tube.Start + tube.End) / 2f), across = Atmospheres.Upright(tube.End - tube.Start) / 2f,
                up = (float)tube.Radius.Meters * Beside(Atmospheres.Upright(tube.End - tube.Start)), radiance = tube.Radiance,
            },
        };

    private static Vector3 Beside(Vector3 way) => Vector3.Normalize(Vector3.Cross(way, float.Abs(way.Y) < 0.9f * way.Length() ? Vector3.UnitY : Vector3.UnitX));
}
