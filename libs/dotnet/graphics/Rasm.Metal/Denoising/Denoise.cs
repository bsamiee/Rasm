using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Encoding;
using Rasm.Metal.PerformanceShaders;

namespace Rasm.Metal.Denoising;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record OidnFilter(ImmutableArray<byte> Type, ImmutableArray<byte> Image, Seq<(ImmutableArray<byte> Name, bool Value)> Parameters);

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed unsafe class OidnDevice(IMTLCommandQueue queue) : IDisposable {
    private readonly Lock gate = new();
    private Option<nint> opened;

    // --- [DEVICE]

    internal Fin<nint> Open() {
        lock (gate) {
            Fin<nint> device = opened.Case is nint held ? held : Opened();
            device.IfSucc(handle => opened = handle);
            return device;
        }
    }

    private Fin<nint> Opened() =>
        from supported in Try.lift(() => NativeMethods.oidnIsMetalDeviceSupported((void*)queue.Device.Handle)).Run()
            .MapFail(static error => error.HasException<DllNotFoundException>() ? Fault.Of(MetalReason.Missing, typeof(NativeMethods), inner: Some(error)) : error)
        from metal in Fault.Unless(supported, MetalReason.Missing, queue.Device.Name)
        from created in Created()
        select created;

    private Fin<nint> Created() {
        nint queued = queue.Handle;
        nint created = (nint)NativeMethods.oidnNewMetalDevice((void**)&queued, 1);
        NativeMethods.oidnCommitDevice((OIDNDeviceImpl*)created);
        return Denoise.Status(created).Map(_ => created).MapFail(fault => {
            if (created is not 0)
                NativeMethods.oidnReleaseDevice((OIDNDeviceImpl*)created);
            return fault;
        });
    }

    // --- [RELEASE]

    public void Dispose() {
        lock (gate) {
            opened.Iter(static handle => NativeMethods.oidnReleaseDevice((OIDNDeviceImpl*)handle));
            opened = None;
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static unsafe class Denoise {

    // --- [STATUS]

    internal static Fin<Unit> Status(nint device) {
        sbyte* message = null;
        return NativeMethods.oidnGetDeviceError((OIDNDeviceImpl*)device, &message) switch {
            OIDNError.OIDN_ERROR_NONE => unit,
            OIDNError.OIDN_ERROR_CANCELLED => Errors.Cancelled,
            (OIDNError.OIDN_ERROR_UNKNOWN or OIDNError.OIDN_ERROR_INVALID_ARGUMENT or OIDNError.OIDN_ERROR_INVALID_OPERATION or OIDNError.OIDN_ERROR_OUT_OF_MEMORY or OIDNError.OIDN_ERROR_UNSUPPORTED_HARDWARE) and var error =>
                Fault.Of(MetalReason.Refused, (error, Marshal.PtrToStringUTF8((nint)message))),
        };
    }

    // --- [EXECUTION]

    internal static IO<Unit> Denoised(CommandScope scope, PixelPass.Denoised pass, MPSImage color, MPSImage destination) =>
        pass.Filter.Switch((Scope: scope, pass.Quality, Color: color, Destination: destination),
            beauty: static (state, beauty) =>
                from albedo in beauty.Guides.TraverseM(guides => state.Scope.Image(guides.Albedo)).As()
                from normal in beauty.Guides.Bind(static guides => guides.Normal).TraverseM(normal => state.Scope.Image(normal)).As()
                let parameters = beauty.Guides.Match<Seq<(ImmutableArray<byte>, bool)>>(
                    Some: static guides => [([.. "hdr\0"u8], true), ([.. "cleanAux\0"u8], guides.Clean)],
                    None: static () => [([.. "hdr\0"u8], true)])
                from filtered in Filtered(state.Scope, new OidnFilter([.. "RT\0"u8], [.. "color\0"u8], parameters), state.Quality, state.Color, albedo, normal, state.Destination)
                select filtered,
            lightmap: static (state, lightmap) =>
                Filtered(state.Scope, new OidnFilter([.. "RTLightmap\0"u8], [.. "color\0"u8], [([.. "directional\0"u8], lightmap.Directional)]), state.Quality, state.Color, None, None, state.Destination),
            albedo: static (state, _) =>
                Filtered(state.Scope, new OidnFilter([.. "RT\0"u8], [.. "albedo\0"u8], []), state.Quality, state.Color, None, None, state.Destination),
            normal: static (state, _) =>
                Filtered(state.Scope, new OidnFilter([.. "RT\0"u8], [.. "normal\0"u8], []), state.Quality, state.Color, None, None, state.Destination));

    private static IO<Unit> Filtered(CommandScope scope, OidnFilter filter, DenoiseQuality quality, MPSImage source, Option<MPSImage> albedo, Option<MPSImage> normal, MPSImage destination) =>
        (from extent in source.Colored
         from written in destination.Colored
         from matched in IO.lift(Fault.Unless(written == extent, MetalReason.Mismatch, (written, extent)))
         from albedoChecked in albedo.TraverseM(image => image.Colored.Bind(size => IO.lift(Fault.Unless(size == extent, MetalReason.Mismatch, (size, extent))))).As()
         from normalChecked in normal.TraverseM(image => image.Colored.Bind(size => IO.lift(Fault.Unless(size == extent, MetalReason.Mismatch, (size, extent))))).As()
         from device in IO.lift(scope.Encoder.Oidn.Open())
         let row = (nuint)extent.Width * (nuint)Unsafe.SizeOf<Vector4>()
         let bytes = row * (nuint)extent.Height
         from shared in PrivateBuffer(scope.Encoder.Device, bytes, extent)
         from albedoBuffer in albedo.TraverseM(_ => PrivateBuffer(scope.Encoder.Device, bytes, extent)).As()
         from normalBuffer in normal.TraverseM(_ => PrivateBuffer(scope.Encoder.Device, bytes, extent)).As()
         from stored in IO.lift(() => {
             using IMTLBlitCommandEncoder blit = scope.Buffer.BlitCommandEncoder;
             MTLSize size = new(extent.Width, extent.Height, 1);
             blit.CopyFromTexture(source.Texture, 0, 0, new MTLOrigin(0, 0, 0), size, shared, 0, row, bytes);
             ignore(from image in albedo from buffer in albedoBuffer select Copy(blit, image.Texture, size, buffer, row, bytes));
             ignore(from image in normal from buffer in normalBuffer select Copy(blit, image.Texture, size, buffer, row, bytes));
             blit.EndEncoding();
             scope.Buffer.CommitAndContinue();
             return unit;
         })
         from token in cancelToken
         from executed in IO.lift(Executed(device, filter, quality, extent, shared, albedoBuffer, normalBuffer, token))
         from loaded in IO.lift(() => {
             using IMTLBlitCommandEncoder blit = scope.Buffer.BlitCommandEncoder;
             blit.CopyFromBuffer(shared, 0, row, bytes, new MTLSize(extent.Width, extent.Height, 1), destination.Texture, 0, 0, new MTLOrigin(0, 0, 0));
             blit.EndEncoding();
             return unit;
         })
         select loaded).Bracket();

    private static IO<IMTLBuffer> PrivateBuffer(IMTLDevice device, nuint bytes, PixelExtent extent) =>
        use(IO.lift(() => Optional(device.CreateBuffer(bytes, MTLResourceOptions.StorageModePrivate)).ToFin(Fault.Of(MetalReason.Refused, (extent.Width, extent.Height)))));

    private static Unit Copy(IMTLBlitCommandEncoder blit, IMTLTexture texture, MTLSize size, IMTLBuffer buffer, nuint row, nuint bytes) {
        blit.CopyFromTexture(texture, 0, 0, new MTLOrigin(0, 0, 0), size, buffer, 0, row, bytes);
        return unit;
    }

    private static Fin<Unit> Executed(nint device, OidnFilter stated, DenoiseQuality quality, PixelExtent extent, IMTLBuffer shared, Option<IMTLBuffer> albedo, Option<IMTLBuffer> normal, CancellationToken token) {
        nuint pixel = (nuint)Unsafe.SizeOf<Vector4>();
        nuint width = (nuint)extent.Width;
        nuint height = (nuint)extent.Height;
        using GCHandle<object> monitor = new(token);
        OIDNBufferImpl* buffer = NativeMethods.oidnNewSharedBufferFromMetal((OIDNDeviceImpl*)device, (void*)shared.Handle);
        OIDNBufferImpl* albedoBuffer = albedo.Case is IMTLBuffer heldAlbedo ? NativeMethods.oidnNewSharedBufferFromMetal((OIDNDeviceImpl*)device, (void*)heldAlbedo.Handle) : null;
        OIDNBufferImpl* normalBuffer = normal.Case is IMTLBuffer heldNormal ? NativeMethods.oidnNewSharedBufferFromMetal((OIDNDeviceImpl*)device, (void*)heldNormal.Handle) : null;
        fixed (byte* type = stated.Type.AsSpan(), image = stated.Image.AsSpan(), output = "output\0"u8, level = "quality\0"u8, albedoName = "albedo\0"u8, normalName = "normal\0"u8) {
            OIDNFilterImpl* filter = NativeMethods.oidnNewFilter((OIDNDeviceImpl*)device, (sbyte*)type);
            NativeMethods.oidnSetFilterImage(filter, (sbyte*)image, buffer, OIDNFormat.OIDN_FORMAT_FLOAT3, width, height, 0, pixel, width * pixel);
            if (albedoBuffer is not null)
                NativeMethods.oidnSetFilterImage(filter, (sbyte*)albedoName, albedoBuffer, OIDNFormat.OIDN_FORMAT_FLOAT3, width, height, 0, pixel, width * pixel);
            if (normalBuffer is not null)
                NativeMethods.oidnSetFilterImage(filter, (sbyte*)normalName, normalBuffer, OIDNFormat.OIDN_FORMAT_FLOAT3, width, height, 0, pixel, width * pixel);
            NativeMethods.oidnSetFilterImage(filter, (sbyte*)output, buffer, OIDNFormat.OIDN_FORMAT_FLOAT3, width, height, 0, pixel, width * pixel);
            foreach ((ImmutableArray<byte> name, bool value) in stated.Parameters) {
                fixed (byte* parameter = name.AsSpan())
                    NativeMethods.oidnSetFilterBool(filter, (sbyte*)parameter, value);
            }
            NativeMethods.oidnSetFilterInt(filter, (sbyte*)level, (int)(quality switch {
                DenoiseQuality.Default => OIDNQuality.OIDN_QUALITY_DEFAULT,
                DenoiseQuality.Fast => OIDNQuality.OIDN_QUALITY_FAST,
                DenoiseQuality.Balanced => OIDNQuality.OIDN_QUALITY_BALANCED,
                DenoiseQuality.High => OIDNQuality.OIDN_QUALITY_HIGH,
            }));
            NativeMethods.oidnSetFilterProgressMonitorFunction(filter, &Progressed, (void*)GCHandle<object>.ToIntPtr(monitor));
            NativeMethods.oidnCommitFilter(filter);
            NativeMethods.oidnExecuteFilter(filter);
            Fin<Unit> status = Status(device);
            if (filter is not null)
                NativeMethods.oidnReleaseFilter(filter);
            if (normalBuffer is not null)
                NativeMethods.oidnReleaseBuffer(normalBuffer);
            if (albedoBuffer is not null)
                NativeMethods.oidnReleaseBuffer(albedoBuffer);
            if (buffer is not null)
                NativeMethods.oidnReleaseBuffer(buffer);
            GC.KeepAlive(shared);
            GC.KeepAlive(albedo);
            GC.KeepAlive(normal);
            return status;
        }
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static bool Progressed(void* context, double _) => GCHandle<object>.FromIntPtr((nint)context).Target is not CancellationToken { IsCancellationRequested: true };
}
