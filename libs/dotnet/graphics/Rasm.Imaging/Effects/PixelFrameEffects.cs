using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Effects;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class PixelFrameEffects {
    extension(PixelFrame picture) {
        public IO<PixelFrame> With(IRenderer renderer, params Seq<IEffect> effects) => picture.With(renderer, EffectCatalog.Standard.Chain(effects));

        public IO<PixelFrame> With(IRenderer renderer, Fin<EffectChain> chain, Option<EffectContext> context = default) {
            ColorEncoding stated = picture.Content.Encoding.IfNone(ColorEncoding.Srgb);
            EffectContext start = context.IfNone(() => new EffectContext(picture.Extent, stated.Gamut, DisplayDevice.Srgb));
            return from effects in IO.lift(chain)
                   from graph in effects.Graph(new Picture.Point(Picture.Of(picture), stated.To(start.Encoding)), start, EffectFiles.Create())
                   let ended = graph.Context.DisplayReferred && !start.DisplayReferred ? graph.Context.Encoding : stated
                   from drawn in renderer.Rendered(graph.Root.Converted(graph.Context.Encoding, ended), picture)
                   select drawn.As(drawn.Content.Encoded(Some(ended)));
        }
    }
}
