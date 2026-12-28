using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance.Buffers;
using CoreGraphics;
using CoreImage;
using Foundation;
using ObjCRuntime;
using Rasm.Imaging;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pipelines;

namespace Rasm.Metal.Frames;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ColorPixels {
    internal static HeldResource<CIContext> Context { get; } = new(static () => Optional(CIContext.Create()).ToFin(Fault.Of(ImagingReason.Unsupported, nameof(CIContext))));
    internal static HeldResource<NSString> ExpandToHdr { get; } = Key("kCIImageExpandToHDR");
    internal static HeldResource<NSString> HdrImage { get; } = Key("kCIImageRepresentationHDRImage");
    internal static HeldResource<NSString> ColorSpace { get; } = Key("kCIImageColorSpace");

    internal static CGBitmapFlags Bitmap { get; } = CGBitmapFlags.FloatComponents | CGBitmapFlags.PremultipliedLast
        | (BitConverter.IsLittleEndian ? CGBitmapFlags.ByteOrder32Little : CGBitmapFlags.ByteOrder32Big);

    private static HeldResource<NSString> Key(string symbol) => new(() => {
        nint library = Dlfcn.dlopen(Constants.CoreImageLibrary, Dlfcn.Mode.Lazy | Dlfcn.Mode.Local);
        try {
            return (library is not 0 ? Optional(Dlfcn.GetStringConstant(library, symbol)) : None).ToFin(Fault.Of(ImagingReason.Unsupported, symbol));
        } finally {
            ignore(library is not 0 ? Dlfcn.dlclose(library) : 0);
        }
    });

    internal static int RowBytes(PixelExtent extent) => checked(extent.Width * Unsafe.SizeOf<Vector4>());

    internal static Fin<T> Read<T>(PixelFrame frame, Func<ReadOnlySpan<Vector4>, T> consume, Option<ColorEncoding> straight = default)
        => frame.Origin.IsEmpty && frame.Size == frame.Extent && (frame.Content, straight.IsSome) switch {
            (PixelContent.Colors colors, true) => colors.Stated == straight && colors.Alpha == AlphaConvention.Straight,
            (PixelContent.Colors colors, false) => colors.Alpha == AlphaConvention.Associated,
            (PixelContent.Values, _) => straight.IsNone,
        }
            ? consume(MemoryMarshal.Cast<float, Vector4>(frame.Block))
            : Converted(frame, consume, straight);

    private static Fin<T> Converted<T>(PixelFrame frame, Func<ReadOnlySpan<Vector4>, T> consume, Option<ColorEncoding> straight) {
        using MemoryOwner<Vector4> canvas = MemoryOwner<Vector4>.Allocate(checked(frame.Extent.Width * frame.Extent.Height));
        return straight.Match(
            Some: encoding => frame.CopyTo(canvas.Memory, AlphaConvention.Straight, encoding),
            None: () => {
                frame.CopyTo(canvas.Memory, AlphaConvention.Associated);
                return unit;
            }).Map(_ => consume(canvas.Span));
    }

    internal static IO<PixelFrame> Rendered(CIImage image, PixelContent content, CGColorSpace? space)
        => from context in IO.lift(Context.Value)
           from extent in IO.lift(PixelExtent.Validated((int)image.Extent.Width, (int)image.Extent.Height))
           from format in IO.lift(Optional(CIFormat.Rgbaf.GetConstant()).ToFin(Fault.Of(ImagingReason.Unsupported, CIFormat.Rgbaf)))
           select new PixelFrame(default, extent, extent, content, block => {
               unsafe {
                   fixed (float* data = block)
                       context.RenderToBitmap(image, (nint)data, RowBytes(extent), image.Extent, format, space);
               }
           });

    internal static NSData Copied(ReadOnlySpan<Vector4> pixels) {
        unsafe {
            fixed (Vector4* start = pixels)
                return NSData.FromBytes((nint)start, (nuint)pixels.Length * (nuint)sizeof(Vector4));
        }
    }
}
