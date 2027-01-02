using System.Drawing;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.Versioning;
using CoreGraphics;
using CoreImage;
using CoreVideo;
using Foundation;
using ObjCRuntime;
using Rasm.Imaging.Color;

namespace Rasm.Imaging.Pixels;

// --- [OPERATIONS] ----------------------------------------------------------------------

[SupportedOSPlatform("macos26.0")]
public static class CoreImageFrames {
    private static readonly Lazy<CIContext> s_context = new(static () => new CIContext(new CIContextOptions { WorkingFormatField = CIFormat.Rgbaf }));

    private static readonly Lazy<Fin<NSString>> s_colorSpace = new(static () => {
        const string Symbol = "kCIImageColorSpace";
        nint library = Dlfcn.dlopen(Constants.CoreImageLibrary, Dlfcn.Mode.Lazy | Dlfcn.Mode.Local);
        try {
            return (library is not 0 ? Optional(Dlfcn.GetStringConstant(library, Symbol)) : None).ToFin(Fault.Of(ImagingReason.Unsupported, Symbol));
        } finally {
            ignore(library is not 0 ? Dlfcn.dlclose(library) : 0);
        }
    });

    extension(PixelFrame frame) {
        public IO<CIImage> ToCoreImage()
            => from space in AppleColorSpaces.Of(frame.Content.Encoding.IfNone(ColorEncoding.LinearSrgb))
               from data in use(IO.lift(() => frame.Read(AlphaConvention.Associated, Copied)))
               from image in use(IO.lift(() => Optional(CIImage.FromData(data, RowBytes(frame.Extent), new CGSize(frame.Extent.Width, frame.Extent.Height), CIFormat.Rgbaf, space))
                   .ToFin(Fault.Of(ImagingReason.Unreadable, frame.Extent))))
               select image;
    }

    extension(CIImage image) {
        public IO<PixelFrame> ToFrame(PixelContent content, CGColorSpace? space, Option<Rectangle> region = default)
            => from bounds in IO.lift(() => image.Extent)
               let bounded = (double)bounds.Width is > 0d and <= int.MaxValue && (double)bounds.Height is > 0d and <= int.MaxValue
               from window in IO.lift(region.Match<Fin<Rectangle>>(Some: static held => held,
                   None: () => bounded ? new Rectangle(0, 0, (int)bounds.Width, (int)bounds.Height) : Fault.Of(ImagingReason.Oversize, bounds)))
               from size in IO.lift(PixelExtent.Validated(window.Width, window.Height))
               from extent in IO.lift(bounded ? PixelExtent.Validated((int)bounds.Width, (int)bounds.Height) : size)
               let area = new CGRect((bounded ? bounds.X : 0d) + window.Left, (bounded ? bounds.Y + extent.Height : 0d) - window.Top - size.Height, size.Width, size.Height)
               from format in IO.lift(Optional(CIFormat.Rgbaf.GetConstant()).ToFin(Fault.Of(ImagingReason.Unsupported, CIFormat.Rgbaf)))
               from frame in IO.lift(() => new PixelFrame(bounded ? window.Location : default, size, extent, content, block => {
                   unsafe {
                       fixed (float* data = block)
                           s_context.Value.RenderToBitmap(image, (nint)data, RowBytes(size), area, format, space);
                   }
               }))
               select frame;
    }

    extension(CVImageBuffer buffer) {
        public IO<CIImage> ToValues()
            => from key in IO.lift(static () => s_colorSpace.Value)
               from options in use(() => new NSMutableDictionary { [key] = NSNull.Null })
               from image in use(() => CIImage.FromImageBuffer(buffer, new CIImageInitializationOptions(options)))
               select image;
    }

    internal static NSData Copied<T>(ReadOnlySpan<T> values) where T : unmanaged {
        unsafe {
            fixed (T* start = values)
                return NSData.FromBytes((nint)start, (nuint)values.Length * (nuint)sizeof(T));
        }
    }

    private static int RowBytes(PixelExtent extent) => checked(extent.Width * Unsafe.SizeOf<Vector4>());
}
