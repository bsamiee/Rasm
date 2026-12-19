using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance.Buffers;
using CommunityToolkit.HighPerformance.Helpers;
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
        => (from held in CoreImageRendering.Textured(picture)
            from upright in use(() => held.CreateByApplyingOrientation(CGImagePropertyOrientation.DownMirrored))
            from mask in Masked(upright)
            select mask).Bracket();

    private static IO<PixelFrame> Pictured(PixelFrame picture)
        => (from space in use(IO.lift(AppleColorSpaces.Opened(picture.Content.Encoding.IfNone(ColorMetadata.LinearSrgb.Encoding))))
            from data in use(() => picture.Origin.IsEmpty && picture.Size == picture.Extent
                && picture.Content is PixelContent.Colors { Alpha: var alpha } && alpha == AlphaConvention.Associated
                    ? Data(MemoryMarshal.AsBytes(picture.Block))
                    : Associated(picture))
            from image in use(() => CIImage.FromData(data, picture.Extent.Width * Unsafe.SizeOf<Vector4>(), new CGSize(picture.Extent.Width, picture.Extent.Height),
                CIFormat.Rgbaf, space))
            from mask in Masked(image)
            select mask).Bracket();

    private static NSData Associated(PixelFrame picture) {
        using MemoryOwner<Vector4> canvas = MemoryOwner<Vector4>.Allocate(checked(picture.Extent.Width * picture.Extent.Height));
        picture.CopyTo(canvas.Memory, AlphaConvention.Associated);
        return Data(MemoryMarshal.AsBytes(canvas.Span));
    }

    private static NSData Data(ReadOnlySpan<byte> pixels) {
        fixed (byte* start = pixels)
            return NSData.FromBytes((nint)start, (nuint)pixels.Length);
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
               from frame in Copied(held, extent)
               select frame;
    }

    private static Fault<ImagingReason> Refused(NSError? error)
        => Fault.Of(ImagingReason.Unreadable, nameof(VNGenerateForegroundInstanceMaskRequest), inner: Optional(error).Map(static failed =>
            Error.New(new NSErrorException(failed))));

    private static Fin<PixelFrame> Copied(CVPixelBuffer mask, PixelExtent extent) {
        return mask.Lock(CVPixelBufferLock.ReadOnly) switch {
            CVReturn.Success => ReadLocked(),
            var status => Fault.Of(ImagingReason.Unreadable, status),
        };

        PixelFrame ReadLocked() {
            try {
                return new PixelFrame(default, extent, extent, new PixelContent.Values(), pixels => {
                    unsafe {
                        fixed (float* start = pixels)
                            ParallelHelper.For2D(..extent.Height, ..extent.Width, new MaskTexels(
                                (float*)mask.BaseAddress, (int)mask.BytesPerRow / sizeof(float), (Vector4*)start, extent.Width));
                    }
                });
            } finally {
                _ = mask.Unlock(CVPixelBufferLock.ReadOnly);
            }
        }
    }

    private readonly unsafe struct MaskTexels(float* source, int stride, Vector4* destination, int width) : IAction2D {
        public void Invoke(int i, int j) => destination[i * width + j] = new Vector4(new Vector3(source[i * stride + j]), 1f);
    }
}
