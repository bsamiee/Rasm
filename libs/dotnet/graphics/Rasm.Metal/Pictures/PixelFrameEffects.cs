using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Tone;

namespace Rasm.Metal.Pictures;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class PixelFrameEffects {
    extension(PixelFrame picture) {
        public IO<PixelFrame> With(params Seq<IEffect> effects)
            => picture.With(new EffectContext(picture.Extent, picture.Content.Encoding.IfNone(ColorEncoding.Srgb).Gamut, DisplayDevice.Srgb), effects);

        public IO<PixelFrame> With(EffectContext context, params Seq<IEffect> effects)
            => from placed in IO.lift(effects.Map(static (effect, index) => (Effect: effect, Id: new Guid(index + 1, 0, 0, new byte[8]))).Traverse(static row
                   => row.Effect.Placed(EffectCatalog.Standard, row.Id).ToFin(Fault.Of(ImagingReason.Missing, row.Effect.GetType()))).As())
               from chain in IO.lift(EffectChain.Validated(placed))
               let stated = picture.Content.Encoding.IfNone(ColorEncoding.Srgb)
               from graph in chain.Graph(new Picture.Point(Picture.Of(picture), stated.To(context.Encoding)), context, EffectFiles.Create())
               from drawn in MetalRenderer.Default.Bind(renderer => renderer.Rendered(new Picture.Point(graph.Root, graph.Context.Encoding.To(stated)), picture))
               select drawn.As(drawn.Content.Encoded(Some(stated)));
    }
}
