using System.Numerics;
using System.Runtime.CompilerServices;
using CoreGraphics;
using CoreImage;
using Foundation;
using ImageIO;
using Metal;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Passes;
using Vision;

namespace Rasm.Metal.Frames;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ForegroundMask {
    private static readonly ConditionalWeakTable<PixelFrame, PixelFrame> s_masks = [];
    private static readonly PixelFrame s_empty = PixelFrame.Row([Vector4.UnitW], new PixelContent.Values()).ThrowIfFail();

    public static IO<PixelFrame> Read(PixelFrame picture)
        => IO.lift(() => s_masks.TryGetValue(picture, out PixelFrame? held) ? Some(held) : None)
            .Bind(held => held.Match(Some: static mask => IO.pure(mask), None: () => Pictured(picture).Map(mask => s_masks.GetValue(picture, _ => mask))));

    public static IO<PixelFrame> Read(IMTLTexture picture)
        => (from held in CoreImageRendering.Textured(picture)
            from upright in use(() => held.CreateByApplyingOrientation(CGImagePropertyOrientation.DownMirrored))
            from mask in Masked(upright)
            select mask).Bracket();

    private static IO<PixelFrame> Pictured(PixelFrame picture)
        => (from space in use(IO.lift(AppleColorSpaces.Opened(picture.Content.Encoding.IfNone(ColorMetadata.LinearSrgb.Encoding))))
            from data in use(IO.lift(() => ColorPixels.Read(picture, ColorPixels.Copied)))
            from image in use(() => CIImage.FromData(data, ColorPixels.RowBytes(picture.Extent), new CGSize(picture.Extent.Width, picture.Extent.Height),
                CIFormat.Rgbaf, space))
            from mask in Masked(image)
            select mask).Bracket();

    private static IO<PixelFrame> Masked(CIImage image)
        => from options in use(static () => new NSDictionary())
           from handler in use(() => new VNImageRequestHandler(image, options))
           from request in use(static () => new VNGenerateForegroundInstanceMaskRequest(completionHandler: null))
           from performed in IO.lift(() => handler.Perform([request], out NSError? error) ? Fin.Succ(unit) : Refused(error))
           from mask in Optional(request.Results?.FirstOrDefault()).Match(Some: found => Scaled(found, handler), None: static () => IO.pure(s_empty))
           select mask;

    private static IO<PixelFrame> Scaled(VNInstanceMaskObservation found, VNImageRequestHandler handler)
        => from observation in use(() => found)
           from instances in use(() => observation.AllInstances)
           from mask in use(IO.lift(() => Optional(observation.GenerateScaledMask(instances, handler, out NSError? error)).ToFin(Refused(error))))
           from key in IO.lift(ColorPixels.ColorSpace.Value)
           from options in use(() => new NSMutableDictionary { [key] = NSNull.Null })
           from image in use(() => CIImage.FromImageBuffer(mask, new CIImageInitializationOptions(options)))
           from red in use(static () => new CIVector(1, 0, 0, 0))
           from channels in use(() => new CIColorMatrix { InputImage = image, RVector = red, GVector = red, BVector = red })
           from output in use(IO.lift(() => Optional(channels.OutputImage).ToFin(Fault.Of(ImagingReason.Unreadable, mask.PixelFormatType))))
           from frame in ColorPixels.Rendered(output, new PixelContent.Values(), space: null)
           select frame;

    private static Fault<ImagingReason> Refused(NSError? error)
        => Fault.Of(ImagingReason.Unreadable, nameof(VNGenerateForegroundInstanceMaskRequest), inner: Optional(error).Map(static failed =>
            Error.New(new NSErrorException(failed))));
}
