using System.ComponentModel;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using CoreGraphics;
using CoreImage;
using Foundation;
using ImageIO;
using Metal;
using Rasm.Imaging.Pixels;
using Vision;

namespace Rasm.Imaging.Masks;

// --- [OPERATIONS] ----------------------------------------------------------------------

[Description("White where a photograph shows its subject, as macOS finds it")]
[SupportedOSPlatform("macos26.0")]
public static class ForegroundMask {
    private static readonly ConditionalWeakTable<PixelFrame, PixelFrame> s_masks = [];
    private static readonly PixelFrame s_empty = PixelFrame.Row([Vector4.UnitW], new PixelContent.Values()).ThrowIfFail();

    public static IO<PixelFrame> Read(PixelFrame picture)
        => IO.lift(() => s_masks.TryGetValue(picture, out PixelFrame? held) ? Some(held) : None)
            .Bind(held => held.Match(Some: static mask => IO.pure(mask), None: () => Pictured(picture).Map(mask => s_masks.GetValue(picture, _ => mask))));

    public static IO<PixelFrame> Read(IMTLTexture picture)
        => (from held in Textured(picture)
            from upright in use(() => held.CreateByApplyingOrientation(CGImagePropertyOrientation.DownMirrored))
            from mask in Masked(upright)
            select mask).Bracket();

    private static IO<CIImage> Textured(IMTLTexture texture)
        => from space in use(IO.lift(static () => Optional(CGColorSpace.CreateWithName(CGColorSpaceNames.ExtendedLinearSrgb))
               .ToFin(Fault.Of(ImagingReason.Unsupported, nameof(CGColorSpaceNames.ExtendedLinearSrgb)))))
           from told in use(() => new CIImageInitializationOptions { ColorSpace = space }.Dictionary)
           from tags in use(() => NSDictionary<NSString, NSObject>.FromObjectsAndKeys(told.Values, told.Keys, (nint)told.Count))
           from image in use(IO.lift(() => Optional(CIImage.FromMetalTexture(texture, tags)).ToFin(Fault.Of(ImagingReason.Unsupported, texture.PixelFormat))))
           select image;

    private static IO<PixelFrame> Pictured(PixelFrame picture)
        => picture.ToCoreImage().Bind(Masked).Bracket();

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
           from image in mask.ToValues()
           from red in use(static () => new CIVector(1, 0, 0, 0))
           from channels in use(() => new CIColorMatrix { InputImage = image, RVector = red, GVector = red, BVector = red })
           from output in use(IO.lift(() => Optional(channels.OutputImage).ToFin(Fault.Of(ImagingReason.Unreadable, mask.PixelFormatType))))
           from frame in output.ToFrame(new PixelContent.Values(), space: null)
           select frame;

    private static Fault<ImagingReason> Refused(NSError? error)
        => Fault.Of(ImagingReason.Unreadable, nameof(VNGenerateForegroundInstanceMaskRequest), inner: Optional(error).Map(static failed =>
            Error.New(new NSErrorException(failed))));
}
