using System.Numerics;
using CoreGraphics;
using CoreImage;
using Foundation;
using ImageIO;
using Metal;
using Rasm.Imaging;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Encoding;

namespace Rasm.Metal.ImageIO;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Decoding {
    private static readonly AtomHashMap<ulong, Fin<CIContext>> Contexts = AtomHashMap<ulong, Fin<CIContext>>();

    internal static IO<PixelFrame> Decoded(CommandScope scope, ImageSource.File file) =>
        (from source in use(IO.lift(() => Optional(CGImageSource.FromUrl(NSUrl.FromFilename(file.Path))).ToFin(Fault.Of(ImagingReason.Unreadable, file.Path))))
         from held in IO.lift(() => Fault.Unless(source.ImageCount > 0, ImagingReason.UnknownFormat, file.Path))
         from image in IO.lift(() => CIImage.FromCGImageSource(source, source.GetPrimaryImageIndex(), new CIImageInitializationOptionsWithMetadata { ApplyOrientationProperty = true }))
         from extent in IO.lift(() => PixelExtent.Validated((int)image.Extent.Width, (int)image.Extent.Height))
         from context in IO.lift(() => Context(scope.Device))
         from space in IO.lift(() => Named(CGColorSpaceNames.ExtendedSrgb))
         from frame in IO.lift(() => Rendered(context, image, extent, space))
         select frame).Bracket();

    private static Fin<CIContext> Context(IMTLDevice device) =>
        Contexts.FindOrAdd(device.RegistryId, () => Named(CGColorSpaceNames.ExtendedLinearSrgb).Map(space =>
            CIContext.FromMetalDevice(device, new CIContextOptions { WorkingColorSpace = space, CIImageFormat = CIImage.FormatRGBAf, CacheIntermediates = false })));

    private static Fin<CGColorSpace> Named(NSString name) => Optional(CGColorSpace.CreateWithName(name.ToString())).ToFin(Fault.Of(MetalReason.Missing, name));

    private static Fin<PixelFrame> Rendered(CIContext context, CIImage image, PixelExtent extent, CGColorSpace space) {
        Fin<Unit> rendered = unit;
        PixelFrame frame = new(default, extent, extent, block => rendered = Render(context, image, extent, space, block));
        return rendered.Map(_ => frame);
    }

    private static unsafe Fin<Unit> Render(CIContext context, CIImage image, PixelExtent extent, CGColorSpace space, Span<float> block) {
        fixed (float* texels = block) {
            using CIRenderDestination target = new((nint)texels, (nuint)extent.Width, (nuint)extent.Height, (nuint)(extent.Width * sizeof(Vector4)), CIFormat.RGBAf) {
                AlphaMode = CIRenderDestinationAlphaMode.Unpremultiplied, ColorSpace = space, Clamped = false, Dithered = false, Flipped = true,
            };
            CIRenderTask? task = context.StartTaskToRender(image, image.Extent, target, CGPoint.Empty, out NSError? refused);
            return CoreImage.Filters.Answered(task, refused, (extent.Width, extent.Height))
                .Bind(started => CoreImage.Filters.Answered(started.WaitUntilCompleted(out NSError? failed), failed, (extent.Width, extent.Height)))
                .Map(static _ => unit);
        }
    }
}
