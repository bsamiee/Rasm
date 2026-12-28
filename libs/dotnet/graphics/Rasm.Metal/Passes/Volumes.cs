using System.ComponentModel;
using System.Numerics;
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
            scope.Record(nameof(NativeMethods.effect_volume_plan), pins => Stated(held, pins), (effect_volume_role.picture, destination), [
                (effect_volume_role.scene, held.Scene), (effect_volume_role.depth, held.Depth),
                .. held.Grids.Map(static (grid, number) => (effect_volume_role.grid + (uint)number, new PlannedSource(grid.Cells))),
            ]));

    // --- [RECORDS]

    internal static unsafe effect_volume_scene Stated(ProceduralField.Volumes held, PinnedMemory pins) {
        VolumeScene scene = held.Settings;
        return new() {
            view = scene.View.Parameters(camera: Atmospheres.Upright(held.Camera), seed: new HashSeed(0, 0u, held.Stream).Parameters(), frame: 0u),
            volumes = pins.Of<effect_volume>(scene.Volumes.Map(volume => Placed(volume, held)).ToArray()), volume_count = (uint)scene.Volumes.Count,
            lamps = pins.Of<metal_light>(scene.Lamps.Map(LampRecords.Parameters).ToArray()), lamp_count = (uint)scene.Lamps.Count,
            accumulation = new metal_accumulation { exposure = 1f },
        };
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
            drift: time * Vector3.Transform(Atmospheres.Upright(volume.Wind), Quaternion.Conjugate(turn)), turnover: time,
            flame_seed: new HashSeed(volume.Flame.Seed, 0u, held.Stream).Parameters());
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
}
