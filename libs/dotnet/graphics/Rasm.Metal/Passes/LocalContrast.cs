using System.Numerics;
using Rasm.Imaging;
using Rasm.Imaging.Filters;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Passes;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class LocalContrast {
    internal static unsafe IO<Unit> Toned(Target target, ImageFilter.LocalTone filter)
        => (from given in filter.Haze.Bind(static removal => removal.Veil).Traverse(target.Read).As()
            from toned in target.Scope.Record(nameof(Planners.imaging_local_tone_plan), pins => new Tone_by_area {
                tone = new Local_tone {
                    light = new Light_weights { rgb = filter.Working.Luminance }, pivot = float.Log2(filter.Pivot), contrast = filter.Contrast, lift = filter.Lift, reach = filter.Reach,
                    detail = filter.Detail, edge = filter.Edge, noise = filter.Noise, darkest = filter.Range.Low, brightest = filter.Range.High,
                    equalization = filter.Equalization.Map(static tiles => tiles.Parameters(tiles.Range.Low, tiles.Range.High - tiles.Range.Low)).IfNone(default(Tone_equalization)),
                    haze = filter.Haze.Map(static removal => removal.Parameters(removal.Air.IfNone(Vector3.One))).IfNone(default(Haze)),
                },
                gains = pins.Of<Detail_gain>(filter.Gains.Map(static band => new Detail_gain { width = band.Width, gain = band.Gain }).ToArray()), gain_count = (nuint)filter.Gains.Count,
                area = filter.Area, veil = filter.Haze.Bind(static removal => removal.VeilWidth).IfNone(given.IsSome ? 0f : 1f / 64f),
                measures_air = filter.Haze.Exists(static removal => removal.Air.IsNone).Flag,
            }, target.Extent, ((uint)local_tone_role.picture, target.Destination), [
                ((uint)local_tone_role.scene, Some(target.Source)), ((uint)local_tone_role.veil, given),
            ])
            select toned).Bracket();
}
