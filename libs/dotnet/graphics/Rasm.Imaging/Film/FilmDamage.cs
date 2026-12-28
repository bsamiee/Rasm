using System.Drawing;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Film;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record FilmDamage(FilmWear Wear, FilmStock Stock, FilmFrame Frame) : IEffect<FilmDamage> {
    public static FilmDamage Default { get; } = new(FilmWear.Default, FilmStock.Vision2383, FilmFrame.Cinema35 with { Gate = FilmGate.Default });
    public static FilmDamage GateHair { get; } = Default with { Wear = FilmWear.GateHair };
    public static FilmDamage Vintage { get; } = Default with { Wear = FilmWear.Vintage };
    public static FilmDamage Damaged { get; } = Default with { Wear = FilmWear.Damaged };

    public EffectClock Clock { get; init; } = EffectClock.Default;

    private Seq<FilmWear> Worn => Wear.Cons(Frame.Wear).Filter(static wear => wear.OnStrip().IsSome || wear.InGate().IsSome);

    public bool Idle => Frame.Gate.IsNone && Worn.IsEmpty;

    public EffectNeeds Needs => Clock.Needs;

    public Fin<Option<EffectResult>> Pass(Picture input, EffectContext context) {
        (PixelExtent extent, Point origin) = context.Window.IfNone((context.Extent, default));
        return from frame in Frame.At(Clock.At(context).Held).Admitted()
               from wear in Worn.Traverse(static held => held.Admitted()).As()
               select Some<EffectResult>(context.Encoded(frame.Shown(context.Decoded(input), wear, Stock, extent, origin, context.Stream)));
    }
}
