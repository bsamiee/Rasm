using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Filters;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Equalize(
    [property: Description("Greatest gain in contrast")][property: Range(1f, 16f)] float Limit = 3f,
    [property: Range(0f, 1f)] float Amount = 0.5f) : IEffect<Equalize>, IDomains<Equalize> {
    public static Equalize Default { get; } = new();

    public static Seq<DomainRule<Equalize>> Domains { get; } = [
        DomainRule.Of(static (Equalize state) => state.Limit, static _ => Scale.Free.Within(1d, 16d) with { Usual = Some((1d, 6d)) }),
        DomainRule.Of(static (Equalize state) => state.Amount, static _ => Scale.Percent),
    ];

    [Description("Side of the tiles that share a histogram")]
    public ShortSideLength Tile { get; init; } = ShortSideLength.Create(1f / 6f);
    [Description("Stops around middle gray the histogram covers")]
    public LevelRange Stops { get; init; } = new(-9.5f, 4.5f);
    [Description("Moves areas and leaves their texture and noise as they are. Off, each pixel moves alone")]
    public bool KeepsDetail { get; init; } = true;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        int Tiles(int length) => int.Clamp((int)double.Round(length / double.Max(1d, Tile.Pixels(context.Canvas)), MidpointRounding.ToEven), 1, 64);
        return Amount is 0f ? Option<EffectResult>.None
            : Some<EffectResult>(new Picture.Filtered(input, new ImageFilter.LocalTone([], context.Working) {
                Equalization = new ToneEqualization(Tiles(context.Extent.Width), Tiles(context.Extent.Height), Stops, Limit, Amount), Base = KeepsDetail ? None : Some(0),
            }));
    }
}
