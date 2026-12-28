using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using UnitsNet.Units;

namespace Rasm.Imaging.Filters;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Equalize(
    [property: Description("Greatest gain in contrast")][property: Range(1f, 16f), Usual(1d, 6d)] float Limit = 3f,
    [property: Unit(RatioUnit.DecimalFraction), Range(0f, 1f)] float Amount = 0.5f) : IEffect<Equalize> {
    public static Equalize Default { get; } = new();

    [Description("Side of the tiles that share a histogram")]
    public ShortSideLength Tile { get; init; } = ShortSideLength.Create(1f / 6f);
    [Description("Stops around middle gray the histogram covers")]
    public LevelRange Stops { get; init; } = new(-9.5f, 4.5f);
    [Description("Moves areas and leaves their texture and noise as they are. Off, each pixel moves alone")]
    public bool KeepsDetail { get; init; } = true;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        int Tiles(int length) => int.Clamp((int)double.Round(length / double.Max(1d, Tile.Pixels(context.Canvas)), MidpointRounding.ToEven), 1, 64);
        ImageFilter.LocalTone areas = new([], context.Working) {
            Equalization = new ToneEqualization(Tiles(context.Extent.Width), Tiles(context.Extent.Height), Stops, Limit, Amount),
        };
        return Amount is 0f ? Option<EffectResult>.None : Some<EffectResult>(new Picture.Filtered(input, KeepsDetail ? areas : areas with { Area = 0f }));
    }
}
