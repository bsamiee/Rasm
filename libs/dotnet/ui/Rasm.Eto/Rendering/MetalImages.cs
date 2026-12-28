using System.ComponentModel;
using System.Runtime.Versioning;
using Metal;
using Rasm.Eto.Panes;
using Rasm.Skia;
using Rasm.Skia.Media;
using Rasm.Skia.Rendering;
using SkiaSharp;

namespace Rasm.Eto.Rendering;

// --- [OPERATIONS] ----------------------------------------------------------------------

[SupportedOSPlatform("macos")]
public static class MetalImages {
    private readonly record struct MappedPixels(IMTLBuffer Buffer, nint Address, int Stride);

    [Description("Picture a view paints from a texture the GPU has finished writing. The owner keeps the texture, and is disposed of once, after the picture and every image opened from it are let go and the GPU has read them")]
    public static Fin<ImageSource> Backed(IMTLTexture texture, IDisposable owner, SKColorSpace? colorSpace = null)
        => Described(texture, colorSpace).Map<ImageSource>(info => {
            Lazy<Fin<MappedPixels>> mapped = new(() => Mapped(texture, info));
            ImageSource.Backed? source = null;
            return source = new ImageSource.Backed(info, device => Opened(() => Optional(source).Bind(static held => held.Retain()), texture, mapped, info, device), () => {
                owner.Dispose();
                ignore(mapped.IsValueCreated ? mapped.Value.IfSucc(static pixels => pixels.Buffer.Dispose()) : unit);
            });
        }).MapFail(error => fun(owner.Dispose)().Return(error));

    [Description("Image a Graphite canvas samples from a texture the GPU has finished writing. The owner is disposed of once, after the image is let go and the GPU has read it")]
    public static Fin<SKImage> Sampled(IMTLTexture texture, IDisposable owner, GraphiteDevice device, SKColorSpace? colorSpace = null)
        => Described(texture, colorSpace).Bind(info => Sampled(texture, owner, info, device)).MapFail(error => fun(owner.Dispose)().Return(error));

    // --- [DESCRIPTION]

    private static Fin<SKImageInfo> Described(IMTLTexture texture, SKColorSpace? space)
        => from color in Encoded(texture.PixelFormat).ToFin(Fault.Of(SkiaReason.Unfit, texture.PixelFormat))
           from _ in Fault.Unless(texture is { TextureType: MTLTextureType.k2D, FramebufferOnly: false, StorageMode: not MTLStorageMode.Memoryless },
               SkiaReason.Unfit, (texture.TextureType, texture.StorageMode, texture.FramebufferOnly))
           select new SKImageInfo((int)texture.Width, (int)texture.Height, color, color.GetAlphaType(SKAlphaType.Premul), space);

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

    private static Fin<SKImage> Opened(Func<Option<ImageSource.Backed>> retain, IMTLTexture texture, Lazy<Fin<MappedPixels>> mapped, SKImageInfo info, PaintDevice device) {
        return device switch {
            PaintDevice.Graphite { Recorder: var recorder } => GraphiteDevice.Shared
                .Bind(shared => Fault.Unless(recorder.Handle == shared.Recorder.Handle, SkiaReason.Unfit, recorder.Backend).Map(_ => shared))
                .Bind(shared => Held(held => Sampled(texture, held, info, shared)))
                .BindFail(sampled => Rastered().MapFail(read => sampled + read)),
            PaintDevice.Raster or PaintDevice.Ganesh => Rastered(),
        };

        Fin<SKImage> Rastered() => mapped.Value.Bind(pixels => Held(held => Mapped(pixels, held, info)));

        Fin<SKImage> Held(Func<IDisposable, Fin<SKImage>> open)
            => retain().ToFin(Fault.Of(SkiaReason.Missing, info)).Bind(held => Try.lift(() => open(held)).Run().MapFail(error => fun(held.Dispose)().Return(error)));
    }

    private static Fin<SKImage> Sampled(IMTLTexture texture, IDisposable held, SKImageInfo info, GraphiteDevice device)
        => Fault.Unless(texture.Device.Handle == device.Device.Handle && (texture.Usage is MTLTextureUsage.Unknown || texture.Usage.HasFlag(MTLTextureUsage.ShaderRead)),
            SkiaReason.Unfit, (texture.Device.Name, texture.Usage)).Bind(_ => {
                using SKGraphiteBackendTexture? backend = SKGraphiteBackendTexture.CreateMetal(info.Width, info.Height, texture.Handle);
                return Optional(backend)
                    .Bind(target => Optional(SKImage.FromTexture(device.Recorder, target, info.ColorType, info.AlphaType, info.ColorSpace, held.Dispose)))
                    .ToFin(Fault.Of(SkiaReason.Refused, info));
            });

    private static Fin<SKImage> Mapped(MappedPixels pixels, IDisposable held, SKImageInfo info) {
        using SKPixmap shown = new(info, pixels.Address, pixels.Stride);
        return Optional(SKImage.FromPixels(shown, (_, _) => held.Dispose())).ToFin(Fault.Of(SkiaReason.Refused, info));
    }

    private static Fin<MappedPixels> Mapped(IMTLTexture texture, SKImageInfo info)
        => texture is { Buffer: { Contents: not 0 } buffer, BufferOffset: var offset, BufferBytesPerRow: var stride }
            ? new MappedPixels(buffer, buffer.Contents + (nint)offset, (int)stride)
            : Copied(texture, info).Map(copy => new MappedPixels(copy, copy.Contents, info.RowBytes));

    private static Fin<IMTLBuffer> Copied(IMTLTexture texture, SKImageInfo info) {
        nuint stride = (nuint)info.RowBytes;
        using IMTLCommandQueue? queue = texture.Device.CreateCommandQueue();
        using IMTLCommandBuffer? commands = queue?.CommandBuffer();
        using IMTLBlitCommandEncoder? blit = commands?.BlitCommandEncoder;
        IMTLBuffer? buffer = texture.Device.CreateBuffer(stride * texture.Height, MTLResourceOptions.StorageModeShared);
        return (commands, blit, buffer) switch {
            ( { } submitted, { } encoder, { } copy) => Read(submitted, encoder, copy).MapFail(error => fun(copy.Dispose)().Return(error)),
            _ => Fault.Of(SkiaReason.Refused, info),
        };

        Fin<IMTLBuffer> Read(IMTLCommandBuffer submitted, IMTLBlitCommandEncoder encoder, IMTLBuffer copy) {
            encoder.CopyFromTexture(texture, 0, 0, default, new MTLSize((nint)texture.Width, (nint)texture.Height, 1), copy, 0, stride, 0);
            encoder.EndEncoding();
            submitted.Commit();
            submitted.WaitUntilCompleted();
            return Fault.Unless(submitted.Status is MTLCommandBufferStatus.Completed, SkiaReason.Refused, submitted.Status).Map(_ => copy);
        }
    }
}
