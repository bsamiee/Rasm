using System.Numerics;
using Rasm.ClangSharp;
using Rasm.Imaging.Color;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Reconstruction;
using Rasm.Imaging.Shading;
using Rasm.Imaging.Volumes;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Reconstruction;
using Rasm.Traversals;

namespace Rasm.Metal.Passes;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record DrawnSlices(reconstruction_froxel_grid Grid, double Time, uint Frame);

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class LitVolumes {
    internal static field_picture Upright(VolumeGrid grid) => grid.Reading.extent == Vector3.Zero ? grid.Reading : grid.Reading with {
        place = grid.Reading.place with { origin = Atmospheres.Upright(grid.Reading.place.origin), turn = Turned(Atmospheres.SkyTurn * grid.Attitude) },
    };

    internal static PlannedOperation Stated(VolumePicture volumes, Option<(Accumulation Settings, Option<DrawnSlices> Before)> stream = default)
        => PlannedOperation.Of(nameof(NativeMethods.effect_volume_plan), pins => Stated(volumes, pins, stream), effect_volume_role.picture, [
            (effect_volume_role.scene, volumes.Scene), (effect_volume_role.depth, volumes.Depth),
            .. volumes.Grids.Map(static (grid, number) => (effect_volume_role.grid + (uint)number, new PlannedSource(grid.Cells))),
            .. volumes.Masks.Somes().Map(static (picture, number) => (effect_volume_role.lamp + (uint)number, new PlannedSource(PictureCopies.WithMipmaps(Some(picture))))),
            (effect_volume_role.sprites, PlannedSource.Of(volumes.Embers.Map(static embers => embers.Rows))), (effect_volume_role.sprite_count, PlannedSource.Of(volumes.Embers.Bind(static embers => embers.Count))),
            .. volumes.Shades.Map(static (shade, number) => (effect_volume_role.shade + (uint)number, new PlannedSource(shade.Depth))),
        ]).Following(stream.IsSome);

    internal static Fin<PlannedOperation> Stated(PaintedFlame painted) {
        effect_volume placed = Placed(painted.Burning, painted.Time, painted.Stream, []);
        return from supported in Fault.Unless(placed.medium.code is shading_medium_form.smoke, MetalReason.Unsupported, painted.Burning.Medium)
               from glow in painted.Encoding.Table(painted.Colors.Samples.AsSpan())
               select PlannedOperation.Of(nameof(Planners.effect_flame_picture_plan), new effect_flame_picture {
                   frame = painted.Frame, turn = placed.place.turn, extinction = placed.medium.smoke.extinction, slices = uint.Clamp((uint)painted.Slices, 1u, InternalMetalTypes.effect_flame_most_slices), flame = placed.flame,
               }, effect_flame_picture_role.picture, [(effect_flame_picture_role.glow, glow)]);
    }

    internal static unsafe effect_volume_scene Stated(VolumePicture held, PinnedMemory pins, Option<(Accumulation Settings, Option<DrawnSlices> Before)> stream = default) {
        VolumeScene scene = held.Settings;
        Option<DrawnSlices> before = stream.Bind(static frames => frames.Before);
        Seq<Volume> volumes = scene.Volumes.Filter(volume => held.Embers.IsSome || volume.Form is not VolumeForm.Sprites).Strict();
        return new() {
            view = scene.View.Parameters(camera: Atmospheres.Upright(held.Camera), seed: new HashSeed(0, 0u, held.Stream).Parameters(), frame: before.Map(static drawn => drawn.Frame + 1u).IfNone(0u)),
            volumes = pins.Of<effect_volume>(volumes.Map(volume => {
                effect_volume placed = Placed(volume, held.Time, held.Stream, held.Grids);
                return placed with { fire = placed.fire with { brightness = placed.fire.brightness / (float)scene.White.CandelasPerSquareMeter } };
            }).ToArray()), volume_count = (uint)volumes.Count, sprite_capacity = held.Embers.Map(static embers => (uint)embers.Rows.Count).IfNone(0u),
            lamps = pins.Of<shading_light>(scene.Lamps.Map(Atmospheres.Upright).ToArray()), lamp_count = (uint)scene.Lamps.Count,
            masks = pins.Of<shading_light_mask>(scene.Masks.Map((mask, place) => (mask.Mask, Picture: held.Masks.At(place).Flatten()))
                .Offsets(1UL, static (next, row) => next + row.Picture.IsSome.Flag, static (row, next) => Atmospheres.Upright(row.Mask) with {
                    picture = new shading_texture_picture { handle = row.Picture.Map(_ => next).IfNone(0UL) },
                }).ToArray()), mask_count = (uint)scene.Masks.Count,
            shades = pins.Of<effect_volume_shade>(held.Shades.Map(shade => new effect_volume_shade { view = Atmospheres.Upright(shade.Camera), lamp = (uint)shade.Lamp, bias = (float)scene.ShadowBias.Meters }).ToArray()),
            shade_count = (uint)held.Shades.Count,
            accumulation = stream.Map(frames => AccumulatedPicture.Averaged(frames.Settings, before.Map(drawn => double.Abs(held.Time - drawn.Time)).IfNone(0d))).IfNone(new reconstruction_accumulation { exposure = 1f }),
            previous = before.Map(static drawn => drawn.Grid).IfNone(default(reconstruction_froxel_grid)),
        };
    }

    private static effect_volume Placed(Volume volume, double moment, uint stream, Seq<VolumeGrid> grids) {
        float time = (float)moment;
        Vector3 size = new((float)volume.SizeX.Meters, (float)volume.SizeY.Meters, (float)volume.SizeZ.Meters);
        Quaternion turn = new(Atmospheres.Upright(new Vector3(volume.Turn.X, volume.Turn.Y, volume.Turn.Z)), volume.Turn.W);
        Vector3 corner = volume.Form is VolumeForm.Flame ? Vector3.Zero : Vector3.Transform(new Vector3(size.X / 2f, 0f, size.Z / 2f), turn);
        field_placement place = new() { origin = Atmospheres.Upright(volume.Floor) - corner, turn = Turned(turn) };
        Quaternion axes = size == Vector3.Zero ? volume.Density.Bind(number => grids.At(number - 1)).Map(static grid => Atmospheres.SkyTurn * grid.Attitude).IfNone(turn) : turn;
        effect_volume placed = volume.Parameters(
            density: Read(volume.Density), temperature: Read(volume.Temperature), burning: Read(volume.Burning), color: Read(volume.Color), origin: Read(volume.Origin),
            alternate: Read(volume.Alternate), place: place, drift: time * Vector3.Transform(Atmospheres.Upright(volume.Wind), Quaternion.Conjugate(axes)), turnover: time,
            working: Gamut.StandardRgb, flame_seed: new HashSeed(volume.Flame.Seed, 0u, stream).Parameters(), renewal: (float)volume.Renewal.TotalSeconds);
        return placed with { flame = placed.flame with { climb = placed.flame.climb + time * volume.Rise, churn = placed.flame.churn + time * volume.Turnover } };

        field_picture Read(Option<int> number)
            => (from at in number
                from grid in grids.At(at - 1)
                let reading = Upright(grid)
                let whole = grid.Reading.extent == Vector3.Zero
                select reading with {
                    picture = reading.picture with { form = field_picture_form.volume, slot = (uint)at },
                    extent = whole ? size : reading.extent,
                    place = whole ? place : reading.place,
                }).IfNone(default(field_picture));
    }

    private static Vector3 Turned(Quaternion turn) {
        float sum = 2f * float.Atan2(turn.Z, turn.W);
        float apart = 2f * float.Atan2(turn.Y, turn.X);
        return new Vector3((sum + apart) / 2f, 2f * float.Atan2(float.Hypot(turn.X, turn.Y), float.Hypot(turn.Z, turn.W)), (sum - apart) / 2f);
    }
}
