using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Effects;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class PixelFrameEffects {
    extension(PixelFrame picture) {
        public IO<PixelFrame> With(IRenderer renderer, params Seq<IEffect> effects)
            => picture.With(new EffectContext(picture.Extent, picture.Content.Encoding.IfNone(ColorEncoding.Srgb).Gamut, DisplayDevice.Srgb), renderer, effects);

        public IO<PixelFrame> With(EffectContext context, IRenderer renderer, params Seq<IEffect> effects)
            => from placed in IO.lift(effects.Map(static (effect, index) => (Effect: effect, Id: new Guid(index + 1, 0, 0, new byte[8]))).Traverse(static row
                   => row.Effect.Placed(EffectCatalog.Standard, row.Id).ToFin(Fault.Of(ImagingReason.Missing, row.Effect.GetType()))).As())
               from chain in IO.lift(EffectChain.Validated(placed))
               from drawn in picture.With(chain, context, renderer)
               select drawn;

        public IO<PixelFrame> With(EffectChain chain, EffectContext context, IRenderer renderer) {
            ColorEncoding stated = picture.Content.Encoding.IfNone(ColorEncoding.Srgb);
            return from graph in chain.Graph(new Picture.Point(Picture.Of(picture), stated.To(context.Encoding)), context, EffectFiles.Create())
                   let ended = graph.Context.DisplayReferred && !context.DisplayReferred ? graph.Context.Encoding : stated
                   from drawn in renderer.Rendered(graph.Root.Converted(graph.Context.Encoding, ended), picture)
                   select drawn.As(drawn.Content.Encoded(Some(ended)));
        }
    }
}
