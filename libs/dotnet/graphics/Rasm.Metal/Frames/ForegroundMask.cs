using System.Numerics;
using System.Runtime.CompilerServices;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using CoreGraphics;
using CoreImage;
using CoreVideo;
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
        => (from tags in IO.lift(CoreImageRendering.s_tags.Value)
            from held in use(IO.lift(() => Optional(CIImage.FromMetalTexture(picture, tags)).ToFin(Fault.Of(ImagingReason.Unreadable, nameof(CIImage.FromMetalTexture)))))
            from upright in use(() => held.CreateByApplyingOrientation(CGImagePropertyOrientation.DownMirrored))
            from mask in Masked(upright)
            select mask).Bracket();

    private static IO<PixelFrame> Pictured(PixelFrame picture)
        => (from space in IO.lift(picture.Content.Encoding.Exists(static encoding => encoding.Transfer is not Transfer.Linear)
                ? ImageDecoding.s_space.Value
                : ImageDecoding.s_light.Value)
            from data in use(() => Bytes(picture))
            from image in use(() => CIImage.FromData(data, picture.Size.Width * Unsafe.SizeOf<Vector4>(), new CGSize(picture.Size.Width, picture.Size.Height),
                CIFormat.Rgbaf, space))
            from mask in Masked(image)
            select mask).Bracket();

    private static NSData Bytes(PixelFrame picture) {
        fixed (float* start = picture.Block)
            return NSData.FromBytes((nint)start, (nuint)(picture.Block.Length * sizeof(float)));
    }

    private static IO<PixelFrame> Masked(CIImage image)
        => from handler in use(() => new VNImageRequestHandler(image, new VNImageOptions()))
           from request in use(static () => new VNGenerateForegroundInstanceMaskRequest(completionHandler: null))
           from performed in IO.lift(() => handler.Perform([request], out NSError? error) ? Fin.Succ(unit) : Refused(error))
           from mask in IO.lift(() => toSeq(request.Results ?? []).Head.Traverse(found => Scaled(found, handler)).As())
           select mask.IfNone(s_empty);

    private static Fin<PixelFrame> Scaled(VNInstanceMaskObservation found, VNImageRequestHandler handler) {
        using CVPixelBuffer? mask = found.GenerateScaledMask(found.AllInstances, handler, out NSError? error);
        return from held in Optional(mask).ToFin(Refused(error))
               from extent in PixelExtent.Validated((int)held.Width, (int)held.Height)
               select new PixelFrame(default, extent, extent, new PixelContent.Values(), block => Copied(held, extent, block));
    }

    private static Fault<ImagingReason> Refused(NSError? error)
        => Fault.Of(ImagingReason.Unreadable, nameof(VNGenerateForegroundInstanceMaskRequest), inner: Optional(error).Map(static failed =>
            Error.New(new NSErrorException(failed))));

    private static unsafe void Copied(CVPixelBuffer mask, PixelExtent extent, Span<float> block) {
        using SpanOwner<float> shares = SpanOwner<float>.Allocate(extent.Width * extent.Height);
        _ = mask.Lock(CVPixelBufferLock.ReadOnly);
        try {
            new ReadOnlySpan2D<float>((void*)mask.BaseAddress, extent.Height, extent.Width, (int)mask.BytesPerRow / sizeof(float) - extent.Width).CopyTo(shares.Span);
        } finally {
            _ = mask.Unlock(CVPixelBufferLock.ReadOnly);
        }

        Span2D<float> texels = block.AsSpan2D(shares.Length, 4);
        texels.Fill(1f);
        shares.Span.CopyTo(texels.GetColumn(0));
        shares.Span.CopyTo(texels.GetColumn(1));
        shares.Span.CopyTo(texels.GetColumn(2));
    }
}
