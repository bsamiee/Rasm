using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;
using Rasm.UI.Editing.Properties;

namespace Rasm.Imaging.Effects.Formation;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ImageFormation(ToneMapping View, Option<DisplayDevice> Device = default) : IEffect<ImageFormation>, IDomains<ImageFormation> {
    public static ImageFormation Default { get; } = new(new ToneMapping.AgXView());

    public static Seq<DomainRule<ImageFormation>> Domains { get; } =
        [DomainRule.Of((ImageFormation state) => state.Device, static _ => [None, .. DisplayDevice.Items.Map(static device => Some(device))])];

    public static Seq<(string Name, ImageFormation State)> Looks { get; } =
        ((Seq<(string Name, ToneMapping View)>)[
            .. AgXLook.Items.Select(static look => (look.Key, new ToneMapping.AgXView(look))),
            .. FilmicLook.Items.Select(static look => (look.Key, new ToneMapping.FilmicView(look))),
            (nameof(FilmStock.Nostalgia), new ToneMapping.FilmPrint(FilmStock.Nostalgia)),
            (nameof(FilmStock.Silver), new ToneMapping.FilmPrint(FilmStock.Silver)),
        ]).Map(static row => ($"{row.View.GetType().Name} {row.Name}", new ImageFormation(row.View)));

    public Fin<Option<PixelPass>> Pass(PixelPass input, EffectContext context) {
        DisplayDevice device = Device.IfNone(context.Display);
        return View.Transform(context.Working, device).Map(view => Some<PixelPass>(new PixelPass.Point(input, view.Formed(context.Encoding, device.Encoding))));
    }

    public EffectContext After(float mix, EffectContext context) {
        DisplayDevice device = Device.IfNone(context.Display);
        return context with { Display = device, Working = device.Encoding.Gamut, Signal = device.Encoding.Transfer };
    }
}
