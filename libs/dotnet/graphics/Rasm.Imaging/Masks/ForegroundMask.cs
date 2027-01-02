using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using CoreImage;
using Foundation;
using ImageIO;
using Metal;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Vision;

namespace Rasm.Imaging.Masks;

// --- [OPERATIONS] ----------------------------------------------------------------------

[SupportedOSPlatform("macos26.0")]
public static class ForegroundMask {
    private static readonly ConditionalWeakTable<PixelFrame, PixelFrame> s_masks = [];

    public static IO<PixelFrame> Read(PixelFrame picture)
        => IO.lift(() => s_masks.TryGetValue(picture, out PixelFrame? held) ? Some(held) : None)
            .Bind(held => held.Match(Some: static mask => IO.pure(mask), None: () => picture.ToCoreImage().Bind(Masked).Bracket().Map(mask => s_masks.GetValue(picture, _ => mask))));

    public static IO<PixelFrame> Read(IMTLTexture picture, ColorEncoding encoding)
        => (from space in AppleColorSpaces.Of(encoding)
            from held in use(IO.lift(() => {
                using NSDictionary told = new CIImageInitializationOptions { ColorSpace = space }.Dictionary;
                using NSDictionary<NSString, NSObject> tags = NSDictionary<NSString, NSObject>.FromObjectsAndKeys(told.Values, told.Keys, (nint)told.Count);
                return Optional(CIImage.FromMetalTexture(picture, tags)).ToFin(Fault.Of(ImagingReason.Unsupported, picture.PixelFormat));
            }))
            from upright in use(() => held.CreateByApplyingOrientation(CGImagePropertyOrientation.DownMirrored))
            from mask in Masked(upright)
            select mask).Bracket();

    private static IO<PixelFrame> Masked(CIImage image)
        => from options in use(static () => new NSDictionary())
           from handler in use(() => new VNImageRequestHandler(image, options))
           from request in use(static () => new VNGenerateForegroundInstanceMaskRequest(completionHandler: null))
           from performed in IO.lift(() => handler.Perform([request], out NSError? error) ? Fin.Succ(unit) : Refused(error))
           let empty = IO.lift(() => PixelExtent.Validated((int)image.Extent.Width, (int)image.Extent.Height))
               .Map(static size => new PixelFrame(default, size, size, new PixelContent.Values(), static (_, _, row) => row.Fill(Vector4.UnitW)))
           from mask in Optional(request.Results?.FirstOrDefault()).Match(
               Some: found => from observation in use(() => found)
                              from instances in use(() => observation.AllInstances)
                              from pixels in instances.Count is 0 ? empty : Scaled(observation, instances, handler)
                              select pixels,
               None: () => empty)
           select mask;

    private static IO<PixelFrame> Scaled(VNInstanceMaskObservation observation, NSIndexSet instances, VNImageRequestHandler handler)
        => from mask in use(IO.lift(() => Optional(observation.GenerateScaledMask(instances, handler, out NSError? error)).ToFin(Refused(error))))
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
