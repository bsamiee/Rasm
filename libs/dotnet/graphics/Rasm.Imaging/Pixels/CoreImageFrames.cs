using System.Drawing;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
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
    private static readonly Lazy<Fin<CIContext>> s_context = new(static () => Optional(CIContext.Create()).ToFin(Fault.Of(ImagingReason.Unsupported, nameof(CIContext))));
    private static readonly Lazy<Fin<NSString>> s_colorSpace = new(static () => Key("kCIImageColorSpace"));

    internal static Fin<CIContext> Context => s_context.Value;

    internal static int RowBytes(PixelExtent extent) => checked(extent.Width * Unsafe.SizeOf<Vector4>());

    internal static Fin<NSString> Key(string symbol) {
        nint library = Dlfcn.dlopen(Constants.CoreImageLibrary, Dlfcn.Mode.Lazy | Dlfcn.Mode.Local);
        try {
            return (library is not 0 ? Optional(Dlfcn.GetStringConstant(library, symbol)) : None).ToFin(Fault.Of(ImagingReason.Unsupported, symbol));
        } finally {
            ignore(library is not 0 ? Dlfcn.dlclose(library) : 0);
        }
    }

    internal static NSData Copied<T>(ReadOnlySpan<T> values) where T : unmanaged {
        unsafe {
            fixed (T* start = values)
                return NSData.FromBytes((nint)start, (nuint)values.Length * (nuint)sizeof(T));
        }
    }

    extension(PixelFrame frame) {
        public IO<CIImage> ToCoreImage()
            => from space in use(IO.lift(() => AppleColorSpaces.Of(frame.Content.Encoding.IfNone(ColorEncoding.Linear(Gamut.StandardRgb)))))
               from data in use(IO.lift(() => frame.Read(AlphaConvention.Associated, Copied)))
               from image in use(() => CIImage.FromData(data, RowBytes(frame.Extent), new CGSize(frame.Extent.Width, frame.Extent.Height), CIFormat.Rgbaf, space))
               select image;
    }

    extension(CIImage image) {
        public IO<PixelFrame> ToFrame(PixelContent content, CGColorSpace? space, Option<Rectangle> region = default)
            => from context in IO.lift(static () => Context)
               from extent in IO.lift(PixelExtent.Validated((int)image.Extent.Width, (int)image.Extent.Height))
               let window = region.IfNone(new Rectangle(0, 0, extent.Width, extent.Height))
               from size in IO.lift(PixelExtent.Validated(window.Width, window.Height))
               from format in IO.lift(Optional(CIFormat.Rgbaf.GetConstant()).ToFin(Fault.Of(ImagingReason.Unsupported, CIFormat.Rgbaf)))
               from frame in IO.lift(() => new PixelFrame(window.Location, size, extent, content, block => {
                   unsafe {
                       fixed (float* data = block)
                           context.RenderToBitmap(image, (nint)data, RowBytes(size),
                               new CGRect(image.Extent.X + window.Left, image.Extent.Y + extent.Height - window.Bottom, size.Width, size.Height), format, space);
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
}
