using System.Runtime.Versioning;
using Foundation;
using Metal;
using Rasm.Metal;
using Rasm.Metal.Pipelines;
using Rasm.RhinoCommon.Documents;
using Rasm.Traversals;
using Rasm.UI.Eto.Panes;
using Rasm.UI.Media;
using Rasm.UI.Rendering;
using SkiaSharp;

namespace Rasm.RhinoCommon.UI.Panes;

// --- [OPERATIONS] ----------------------------------------------------------------------

[SupportedOSPlatform("macos")]
public static class MetalImages {

    private static readonly AtomHashMap<ulong, IMTLCommandQueue> s_readers = AtomHashMap<ulong, IMTLCommandQueue>();

    public static Fin<ImageSource> Backed(TextureLease lease, SKColorSpace? colorSpace = null)
        => from owner in lease.Retain().ToFin(Fault.Of(RhinoReason.Missing, lease.Shape))
           from info in Try.lift(() => Described(owner, colorSpace)).Run().MapFail(error => fun(owner.Dispose)().Return(error))
           let mapping = new Lazy<Fin<TextureLease>>(() => Mapped(owner))
           select (ImageSource)new ImageSource.Backed(info, device => Opened(owner, mapping, info, device), () => Released(owner, mapping));

    internal static Option<SKImage> Backdrop(TextureLease lease, SKColorSpace colorSpace, GraphiteDevice device)
        => Try.lift(() => Described(lease, colorSpace)).Run().Bind(info => Wrapped(lease, info, device)).ToOption();

    // --- [DESCRIPTION]

    private static Fin<SKImageInfo> Described(TextureLease lease, SKColorSpace? space) {
        IMTLTexture texture = lease.Texture;
        return from color in Encoded(lease.Shape.Format).ToFin(Fault.Of(RhinoReason.Unsupported, lease.Shape.Format))
               from _ in Fault.Unless(texture is { TextureType: MTLTextureType.k2D, FramebufferOnly: false, StorageMode: not MTLStorageMode.Memoryless },
                   RhinoReason.Unsupported, (texture.TextureType, texture.StorageMode, texture.FramebufferOnly))
               select new SKImageInfo(lease.Shape.Extent.Width, lease.Shape.Extent.Height, color, color.GetAlphaType(SKAlphaType.Premul), space);
    }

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

    private static Fin<SKImage> Opened(TextureLease owner, Lazy<Fin<TextureLease>> mapping, SKImageInfo info, PaintDevice device)
        => device switch {
            PaintDevice.Graphite { Recorder: var recorder } => GraphiteDevice.Shared
                .Bind(shared => Fault.Unless(recorder.Handle == shared.Recorder.Handle, RhinoReason.Mismatched, recorder.Backend).Map(_ => shared))
                .Bind(shared => Wrapped(owner, info, shared))
                .BindFail(wrapped => Rastered(mapping.Value, info).MapFail(read => wrapped + read)),
            PaintDevice.Raster or PaintDevice.Ganesh => Rastered(mapping.Value, info),
        };

    private static Fin<SKImage> Wrapped(TextureLease owner, SKImageInfo info, GraphiteDevice device)
        => owner.Retain().ToFin(Fault.Of(RhinoReason.Missing, owner.Shape))
            .Bind(reference => Try.lift(() => Sampled(reference, info, device)).Run().MapFail(error => fun(reference.Dispose)().Return(error)));

    private static Fin<SKImage> Sampled(TextureLease reference, SKImageInfo info, GraphiteDevice device) {
        IMTLTexture texture = reference.Texture;
        return Fault.Unless(texture.Device.Handle == device.Device.Handle, RhinoReason.Mismatched, (texture.Device.Name, device.Device.Name))
            .Bind(_ => Fault.Unless(texture.Usage is MTLTextureUsage.Unknown || texture.Usage.HasFlag(MTLTextureUsage.ShaderRead), RhinoReason.Unsupported, texture.Usage))
            .Bind(_ => {
                using SKGraphiteBackendTexture? backend = SKGraphiteBackendTexture.CreateMetal(info.Width, info.Height, reference.Reading(device.Queue).Handle);
                return Optional(backend)
                    .Bind(target => Optional(SKImage.FromTexture(device.Recorder, target, info.ColorType, info.AlphaType, info.ColorSpace, reference.Dispose)))
                    .ToFin(Fault.Of(RhinoReason.Declined, reference.Shape));
            });
    }

    private static Fin<SKImage> Rastered(Fin<TextureLease> mapping, SKImageInfo info)
        => mapping.Bind(mapped => mapped.Retain().ToFin(Fault.Of(RhinoReason.Missing, mapped.Shape)))
            .Bind(reference => Try.lift(() => Pixmapped(reference, info)).Run().MapFail(error => fun(reference.Dispose)().Return(error)));

    private static Fin<SKImage> Pixmapped(TextureLease reference, SKImageInfo info) {
        using SKPixmap? pixels = reference.Texture is { Buffer.Contents: not 0 and var address, BufferOffset: var offset, BufferBytesPerRow: var stride }
            ? new SKPixmap(info, address + (nint)offset, (int)stride)
            : null;
        return Optional(pixels).ToFin(Fault.Of(RhinoReason.Unsupported, reference.Shape))
            .Bind(held => Optional(SKImage.FromPixels(held, (_, _) => reference.Dispose())).ToFin(Fault.Of(RhinoReason.Declined, info)));
    }

    // --- [MAPPING]

    private static Fin<TextureLease> Mapped(TextureLease owner)
        => owner.Retain().ToFin(Fault.Of(RhinoReason.Missing, owner.Shape)).Bind<TextureLease>(source => source.Texture switch {
            { Buffer.StorageMode: MTLStorageMode.Shared } => source,
            var texture => Try.lift(() => Staged(source, texture)).Run(),
        });

    private static Fin<TextureLease> Staged(TextureLease source, IMTLTexture texture) {
        using (source) {
            MTLRegion region = MTLRegion.Create2D(0, 0, source.Shape.Extent.Width, source.Shape.Extent.Height);
            return from encoder in PassEncoder.For(texture.Device).RunSafe()
                   from target in encoder.Textures.Mapped(source.Shape with { Usage = MTLTextureUsage.ShaderRead })
                   from _ in (texture.StorageMode switch {
                       MTLStorageMode.Shared => Fetched(texture, target.Texture, region),
                       _ => Reader(texture.Device).Bind(queue => Blitted(queue, texture, target.Texture, region)),
                   }).MapFail(error => fun(target.Dispose)().Return(error))
                   select target;
        }
    }

    private static Fin<Unit> Fetched(IMTLTexture texture, IMTLTexture target, MTLRegion region)
        => Optional(target.Buffer).ToFin(Fault.Of(RhinoReason.Unsupported, target.PixelFormat))
            .Map(buffer => fun(() => texture.GetBytes(buffer.Contents + (nint)target.BufferOffset, target.BufferBytesPerRow, region, 0))());

    private static Fin<Unit> Blitted(IMTLCommandQueue queue, IMTLTexture texture, IMTLTexture target, MTLRegion region) {
        using IMTLCommandBuffer? commands = queue.CommandBuffer();
        using IMTLBlitCommandEncoder? blit = commands?.BlitCommandEncoder;
        return (commands, blit) switch {
            ( { } buffer, { } encoder) => (from copied in IO.lift(() =>
                    encoder.CopyFromTexture(texture, 0, 0, region.Origin, region.Size, target, 0, 0, region.Origin)).Ensuring(IO.lift(encoder.EndEncoding))
                                           from committed in IO.lift(buffer.Commit)
                                           from waited in IO.lift(buffer.WaitUntilCompleted)
                                           from completed in IO.lift(() => Fault.Unless(buffer.Status is MTLCommandBufferStatus.Completed, RhinoReason.Failed, buffer.Status,
                                               inner: Optional(buffer.Error).Map(static error => Error.New(new NSErrorException(error)))))
                                           select unit).RunSafe(),
            _ => Fault.Of(RhinoReason.Declined, queue.Device.Name),
        };
    }

    private static Fin<IMTLCommandQueue> Reader(IMTLDevice device)
        => s_readers.Find(device.RegistryId).Match(
            Some: Fin.Succ,
            None: () => Optional(device.CreateCommandQueue()).ToFin(Fault.Of(RhinoReason.Declined, device.Name))
                .Map(made => s_readers.FindOrAdd(device.RegistryId, () => made) switch {
                    var kept when ReferenceEquals(kept, made) => kept,
                    var kept => fun(made.Dispose)().Return(kept),
                }));

    // --- [RELEASE]

    private static Unit Released(TextureLease owner, Lazy<Fin<TextureLease>> mapping)
        => Seq(Some(owner), Some(mapping).Filter(static held => held.IsValueCreated).Bind(static held => held.Value.ToOption()))
            .Somes().Iter(static held => held.Dispose());
}
