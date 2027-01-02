using System.Reactive.Disposables;
using CoreGraphics;
using Foundation;
using Metal;
using Rasm.Skia.Hosting;
using Rasm.Skia.Media;
using Rasm.Skia.Rendering;
using Rasm.Traversals;
using SkiaSharp;

namespace Rasm.Skia.AppKit;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class AppKitPixels {
    private static readonly SKColorSpace s_displayP3 = SKColorSpace.CreateRgb(SKColorSpaceTransferFn.Srgb, SKColorSpaceXyz.DisplayP3);
    private static readonly SKColorSpace s_linearP3 = SKColorSpace.CreateRgb(SKColorSpaceTransferFn.Linear, SKColorSpaceXyz.DisplayP3);

    internal static (MTLPixelFormat Pixels, NSString Space, SKImageInfo Image) Format(bool extended, SKSizeI size = default)
        => extended switch {
            false => (MTLPixelFormat.BGRA8Unorm, CGColorSpaceNames.DisplayP3, new SKImageInfo(size.Width, size.Height, SKColorType.Bgra8888, SKAlphaType.Premul, s_displayP3)),
            true => (MTLPixelFormat.RGBA16Float, CGColorSpaceNames.ExtendedLinearDisplayP3, new SKImageInfo(size.Width, size.Height, SKColorType.RgbaF16, SKAlphaType.Premul, s_linearP3)),
        };

    internal static Fin<T> Read<T>(SKSurface surface, Func<CGImage, T> publish) {
        using SKPixmap? pixels = surface.PeekPixels();
        return pixels?.Info.ColorType switch {
            SKColorType.RgbaF16 => ReadPixels(pixels, CGBitmapFlags.PremultipliedLast | CGBitmapFlags.FloatComponents | CGBitmapFlags.ByteOrder16Little),
            SKColorType.Bgra8888 => ReadPixels(pixels, CGBitmapFlags.PremultipliedFirst | CGBitmapFlags.ByteOrder32Little),
            SKColorType.Rgba8888 => ReadPixels(pixels, CGBitmapFlags.PremultipliedLast | CGBitmapFlags.ByteOrder32Big),
            null => Fault.Of(SkiaReason.Refused, surface.Canvas.DeviceClipBounds),
            var format => Fault.Of(SkiaReason.Unfit, format),
        };

        Fin<T> ReadPixels(SKPixmap data, CGBitmapFlags flags) => Try.lift(Fin<T> () => {
            using CGColorSpace? gamut = CGColorSpace.CreateWithName(Format(data.Info.ColorType is SKColorType.RgbaF16).Space);
            if (gamut is null) return Fault.Of(SkiaReason.Refused, data.Info);
            int bits = data.Info.BitsPerPixel;
            using NSData bytes = NSData.FromBytes(data.GetPixels(), (nuint)data.BytesSize64);
            using CGDataProvider provider = new(bytes);
            using CGImage image = new(data.Width, data.Height, bits / ((int)gamut.Components + 1), bits, data.RowBytes,
                gamut, flags, provider, decode: null, shouldInterpolate: false, CGColorRenderingIntent.Default);
            return publish(image);
        }).Run();
    }
}

public static class MetalImages {
    private readonly record struct MappedPixels(nint Address, int Stride, IMTLBuffer? Copy = null);

    public static Fin<ImageSource> Backed(IMTLTexture texture, IDisposable owner, SKColorSpace? colorSpace = null, SKAlphaType alpha = SKAlphaType.Premul)
        => Transferred(owner, release => Described(texture, colorSpace, alpha).Map(info => Backed(texture, info, release)));

    public static Fin<SKImage> Sampled(IMTLTexture texture, IDisposable owner, GraphiteDevice device, SKColorSpace? colorSpace = null, SKAlphaType alpha = SKAlphaType.Premul)
        => Transferred(owner, release => Described(texture, colorSpace, alpha).Bind(info => Sampled(texture, release, info, device)));

    private static Fin<T> Transferred<T>(IDisposable owner, Func<Action, Fin<T>> open)
        => Try.lift(() => Disposable.Create(owner.Dispose)).Run().Transferring(held => open(held.Dispose));

    private static void Released(Action release) => ignore(HostFaults.Observed(Try.lift(release).Run(), nameof(MetalImages), None));

    private static Fin<SKImage> Sampled(IMTLTexture texture, Action release, SKImageInfo info, GraphiteDevice device)
        => device.Recording(() => Fault.Unless(texture.Device.Handle == device.Device.Handle && (texture.Usage is MTLTextureUsage.Unknown || texture.Usage.HasFlag(MTLTextureUsage.ShaderRead)),
            SkiaReason.Unfit, (texture.Device.Name, texture.Usage)).Bind(_ => {
                using SKGraphiteBackendTexture? backend = SKGraphiteBackendTexture.CreateMetal(info.Width, info.Height, texture.Handle);
                return Optional(backend)
                    .Bind(target => Optional(SKImage.FromTexture(device.Recorder, target, info.ColorType, info.AlphaType, info.ColorSpace, () => Released(release))))
                    .ToFin(Fault.Of(SkiaReason.Refused, info));
            }));

    // --- [DESCRIBING]

    private static Fin<SKImageInfo> Described(IMTLTexture texture, SKColorSpace? space, SKAlphaType alpha)
        => from color in Encoded(texture.PixelFormat).ToFin(Fault.Of(SkiaReason.Unfit, texture.PixelFormat))
           from _ in Fault.Unless(texture is { TextureType: MTLTextureType.k2D, FramebufferOnly: false, StorageMode: MTLStorageMode.Shared or MTLStorageMode.Managed or MTLStorageMode.Private },
               SkiaReason.Unfit, (texture.TextureType, texture.StorageMode, texture.FramebufferOnly))
           select new SKImageInfo((int)texture.Width, (int)texture.Height, color, color.GetAlphaType(alpha), space);

    private static Option<SKColorType> Encoded(MTLPixelFormat format)
        => format switch {
            MTLPixelFormat.A8Unorm => SKColorType.Alpha8,
            MTLPixelFormat.R8Unorm => SKColorType.R8Unorm,
            MTLPixelFormat.R16Unorm => SKColorType.R16Unorm,
            MTLPixelFormat.R16Float => SKColorType.RF16,
            MTLPixelFormat.RG8Unorm => SKColorType.Rg88,
            MTLPixelFormat.RG16Unorm => SKColorType.Rg1616,
            MTLPixelFormat.RG16Float => SKColorType.RgF16,
            MTLPixelFormat.B5G6R5Unorm => SKColorType.Rgb565,
            MTLPixelFormat.ABGR4Unorm => SKColorType.Argb4444,
            MTLPixelFormat.RGBA8Unorm => SKColorType.Rgba8888,
            MTLPixelFormat.RGBA8Unorm_sRGB => SKColorType.Srgba8888,
            MTLPixelFormat.BGRA8Unorm => SKColorType.Bgra8888,
            MTLPixelFormat.RGB10A2Unorm => SKColorType.Rgba1010102,
            MTLPixelFormat.BGR10A2Unorm => SKColorType.Bgra1010102,
            MTLPixelFormat.BGR10_XR => SKColorType.Bgr101010xXR,
            MTLPixelFormat.BGRA10_XR => SKColorType.Bgra10101010XR,
            MTLPixelFormat.RGBA16Unorm => SKColorType.Rgba16161616,
            MTLPixelFormat.RGBA16Float => SKColorType.RgbaF16,
            MTLPixelFormat.RGBA32Float => SKColorType.RgbaF32,
            _ => None,
        };

    // --- [OPENING]

    private static ImageSource Backed(IMTLTexture texture, SKImageInfo info, Action release) {
        Lock gate = new();
        Option<MappedPixels> mapped = None;
        ImageSource.Backed? source = null;
        return source = new ImageSource.Backed(info, Opened, () =>
            IO.lift(() => mapped.Iter(static pixels => pixels.Copy?.Dispose())).Ensuring(IO.lift(release)).Run());

        Fin<SKImage> Opened(PaintDevice device) => device switch {
            PaintDevice.Graphite { Recorder: var recorder } => GraphiteDevice.For(recorder)
                .Bind(shared => Held(held => Sampled(texture, held, info, shared)))
                .BindFail(sampled => Rastered().MapFail(read => sampled + read)),
            PaintDevice.Raster or PaintDevice.Ganesh => Rastered(),
        };

        Fin<SKImage> Rastered() => Held(drop => Pixels().Bind(pixels => {
            using SKPixmap shown = new(info, pixels.Address, pixels.Stride);
            return Optional(SKImage.FromPixels(shown, (_, _) => Released(drop))).ToFin(Fault.Of(SkiaReason.Refused, info));
        }));

        Fin<MappedPixels> Pixels() {
            lock (gate) {
                Fin<MappedPixels> pixels = mapped.Match(Some: static held => held, None: () => Mapped(texture, info));
                mapped = pixels.ToOption();
                return pixels;
            }
        }

        Fin<SKImage> Held(Func<Action, Fin<SKImage>> open)
            => Optional(source).Bind(static held => held.Retain()).ToFin(Fault.Of(SkiaReason.Missing, info))
                .Bind(held => Transferred(held, open));
    }

    private static Fin<MappedPixels> Mapped(IMTLTexture texture, SKImageInfo info) {
        if (texture is { StorageMode: MTLStorageMode.Shared, Buffer.Contents: not 0 and var address, BufferOffset: var offset, BufferBytesPerRow: var row })
            return new MappedPixels(address + (nint)offset, (int)row);

        nuint stride = (nuint)info.RowBytes;
        return Optional(texture.Device.CreateBuffer(stride * texture.Height, MTLResourceOptions.StorageModeShared))
            .ToFin(Fault.Of(SkiaReason.Refused, info)).Transferring(Fin<MappedPixels> (copy) => {
                using IMTLCommandBuffer? commands = GraphiteDevice.Commands(texture.Device);
                using IMTLBlitCommandEncoder? blit = commands?.BlitCommandEncoder;
                if (commands is null || blit is null) return Fault.Of(SkiaReason.Refused, info);
                try {
                    blit.CopyFromTexture(texture, 0, 0, default, new MTLSize(info.Width, info.Height, 1), copy, 0, stride, 0);
                } finally {
                    blit.EndEncoding();
                }

                commands.Commit();
                commands.WaitUntilCompleted();
                return Fault.Unless(commands.Status is MTLCommandBufferStatus.Completed, SkiaReason.Refused, commands.Status)
                    .Map(_ => new MappedPixels(copy.Contents, info.RowBytes, copy));
            });
    }
}
