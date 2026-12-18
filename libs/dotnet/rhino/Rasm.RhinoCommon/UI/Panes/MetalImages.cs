using System.Runtime.Versioning;
using CommunityToolkit.HighPerformance.Buffers;
using Foundation;
using Metal;
using Rasm.Metal.Pipelines;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.UI.Eto.Panes;
using Rasm.UI.Media;
using Rasm.UI.Rendering;
using SkiaSharp;

namespace Rasm.RhinoCommon.UI.Panes;

// --- [OPERATIONS] ----------------------------------------------------------------------

[SupportedOSPlatform("macos")]
public static class MetalImages {

    public static Fin<ImageSource> Backed(TextureLease lease, SKColorSpace? colorSpace = null)
        => from owner in lease.Retain().ToFin(Fault.Of(RhinoReason.Missing, lease.Shape))
           from info in Try.lift(() => Described(owner, colorSpace)).Run().MapFail(error => {
               owner.Dispose();
               return error;
           })
           select (ImageSource)new ImageSource.Backed(info, device => Opened(owner, info, device), owner.Dispose);

    internal static Option<SKImage> Backdrop(TextureLease lease, SKColorSpace colorSpace, GraphiteDevice device)
        => Described(lease, colorSpace).Bind(info => Opened(lease, info, new PaintDevice.Graphite(device.Recorder))).ToOption();

    private static Fin<SKImageInfo> Described(TextureLease lease, SKColorSpace? space) {
        IMTLTexture texture = lease.Texture;
        TextureShape shape = lease.Shape;
        SKColorType color = shape.Format switch {
            MTLPixelFormat.RGBA8Unorm => SKColorType.Rgba8888,
            MTLPixelFormat.BGRA8Unorm => SKColorType.Bgra8888,
            MTLPixelFormat.RGB10A2Unorm => SKColorType.Rgba1010102,
            MTLPixelFormat.RGBA16Unorm => SKColorType.Rgba16161616,
            MTLPixelFormat.RGBA16Float => SKColorType.RgbaF16,
            MTLPixelFormat.RGBA32Float => SKColorType.RgbaF32,
            _ => SKColorType.Unknown,
        };
        return texture is { TextureType: MTLTextureType.k2D, FramebufferOnly: false, StorageMode: not MTLStorageMode.Memoryless } && color is not SKColorType.Unknown
            ? new SKImageInfo(shape.Extent.Width, shape.Extent.Height, color, SKAlphaType.Premul, space)
            : Fault.Of(RhinoReason.Unsupported, (shape.Format, texture.TextureType, texture.StorageMode, texture.FramebufferOnly));
    }

    private static Fin<SKImage> Opened(TextureLease owner, SKImageInfo info, PaintDevice device)
        => owner.Retain().ToFin(Fault.Of(RhinoReason.Missing, owner.Shape)).Bind(reference =>
            Try.lift(() => device switch {
                PaintDevice.Graphite graphite => GraphiteDevice.Shared.Bind(shared => Wrapped(reference, info, graphite.Recorder, shared)),
                PaintDevice.Raster or PaintDevice.Ganesh => Copied(reference, info),
            }).Run().MapFail(error => {
                reference.Dispose();
                return error;
            }));

    private static Fin<SKImage> Wrapped(TextureLease reference, SKImageInfo info, SKGraphiteRecorder recorder, GraphiteDevice device) {
        IMTLTexture texture = reference.Texture;
        return Fault.Unless(recorder.Handle == device.Recorder.Handle && texture.Device.Handle == device.Device.Handle,
                RhinoReason.Mismatched, (recorder.Backend, texture.Device.Name, device.Device.Name))
            .Bind(_ => Fault.Unless(texture.Usage is MTLTextureUsage.Unknown || texture.Usage.HasFlag(MTLTextureUsage.ShaderRead),
                RhinoReason.Unsupported, texture.Usage))
            .Bind(_ => {
                IMTLTexture read = reference.Reading(device.Queue);
                using SKGraphiteBackendTexture? backend = SKGraphiteBackendTexture.CreateMetal(info.Width, info.Height, read.Handle);
                SKGraphiteReleaseDelegate released = () => ignore(MainLoop.Post(IO.lift(reference.Dispose)).RunSafe());
                return Optional(backend)
                    .Bind(target => Optional(SKImage.FromTexture(recorder, target, info.ColorType, info.AlphaType, info.ColorSpace, released)))
                    .ToFin(Fault.Of(RhinoReason.Declined, reference.Shape));
            });
    }

    private static Fin<SKImage> Copied(TextureLease reference, SKImageInfo info) {
        using (reference) {
            IMTLTexture texture = reference.Texture;
            IMTLDevice device = texture.Device;
            using MTLTextureDescriptor descriptor = MTLTextureDescriptor.CreateTexture2DDescriptor(texture.PixelFormat, texture.Width, texture.Height, mipmapped: false);
            descriptor.StorageMode = MTLStorageMode.Shared;
            using IMTLCommandQueue? queue = device.CreateCommandQueue();
            using IMTLCommandBuffer? commands = queue?.CommandBuffer();
            using IMTLTexture? staging = device.CreateTexture(descriptor);
            using IMTLBlitCommandEncoder? blit = staging is null ? null : commands?.BlitCommandEncoder;
            return (commands, staging, blit) switch {
                ( { } buffer, { } target, { } encoder) => Read(texture, target, buffer, encoder, info),
                _ => Fault.Of(RhinoReason.Declined, reference.Shape),
            };
        }
    }

    private static Fin<SKImage> Read(IMTLTexture texture, IMTLTexture staging, IMTLCommandBuffer buffer, IMTLBlitCommandEncoder blit, SKImageInfo info) {
        MTLRegion region = MTLRegion.Create2D(0, 0, info.Width, info.Height);
        blit.CopyFromTexture(texture, 0, 0, region.Origin, region.Size, staging, 0, 0, region.Origin);
        blit.EndEncoding();
        buffer.Commit();
        buffer.WaitUntilCompleted();
        if (buffer.Status is not MTLCommandBufferStatus.Completed)
            return Fault.Of(RhinoReason.Failed, buffer.Status, inner: Optional(buffer.Error).Map(static error => Error.New(new NSErrorException(error))));

        using MemoryOwner<byte> pixels = MemoryOwner<byte>.Allocate(checked((int)info.BytesSize64));
        unsafe {
            fixed (byte* start = pixels.Span) {
                staging.GetBytes((nint)start, (nuint)info.RowBytes, region, 0);
                return Optional(SKImage.FromPixelCopy(info, (nint)start, info.RowBytes)).ToFin(Fault.Of(RhinoReason.Declined, info));
            }
        }
    }
}
