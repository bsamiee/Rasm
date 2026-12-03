using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Foundation;
using Metal;
using MetalPerformanceShaders;
using ObjCRuntime;
using Rasm.Imaging;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Passes;

namespace Rasm.Metal.Pipelines;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed unsafe class OidnDevice(IMTLCommandQueue queue) : IDisposable {
    private readonly Lock gate = new();
    private Option<nint> opened;

    // --- [EXECUTION]

    internal Fin<Unit> Execute(RasmMetalDenoiseRequest request, CancellationToken token) {
        lock (gate) {
            return Open().Bind(denoiser => {
                using GCHandle<object> monitor = new(token);
                RasmMetalDenoiseRequest bound = request with { progress = &Progressed, progress_context = (void*)GCHandle<object>.ToIntPtr(monitor) };
                return Denoiser.Status(NativeMethods.rasm_metal_denoiser_execute((RasmMetalDenoiser*)denoiser, &bound), request.kind);
            });
        }
    }

    private Fin<nint> Open() {
        if (opened.Case is nint held)
            return held;
        Fin<nint> created = Try.lift(Created).Run()
            .MapFail(static error => error.HasException<DllNotFoundException>() ? Fault.Of(MetalReason.Missing, typeof(NativeMethods), inner: Some(error)) : error);
        created.IfSucc(handle => opened = handle);
        return created;
    }

    private Fin<nint> Created() {
        RasmMetalDenoiser* denoiser = null;
        RasmMetalStatus status = NativeMethods.rasm_metal_denoiser_create(NativeMethods.InterfaceDigest, (void*)queue.Handle, &denoiser);
        nint handle = (nint)denoiser;
        return Denoiser.Status(status, queue.Device.Name).Map(_ => handle);
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static byte Progressed(void* context, double _) =>
        GCHandle<object>.FromIntPtr((nint)context).Target is CancellationToken { IsCancellationRequested: true } ? (byte)0 : (byte)1;

    // --- [RELEASE]

    public void Dispose() {
        lock (gate) {
            opened.Iter(static handle => NativeMethods.rasm_metal_denoiser_destroy((RasmMetalDenoiser*)handle));
            opened = None;
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static unsafe class Denoiser {

    // --- [STATUS]

    internal static Fin<Unit> Status(RasmMetalStatus status, object subject) =>
        status switch {
            RasmMetalStatus.Done => unit,
            RasmMetalStatus.Cancelled => Errors.Cancelled,
            RasmMetalStatus.Missing or RasmMetalStatus.Unsupported => Fault.Of(MetalReason.Missing, subject),
            RasmMetalStatus.Declined or RasmMetalStatus.Invalid or RasmMetalStatus.OutOfMemory => Fault.Of(MetalReason.Refused, (status, subject)),
        };

    internal static Fin<T> Adopted<T>(RasmMetalStatus status, nint handle, object subject) where T : NSObject =>
        Status(status, subject).Bind(_ => Optional(Runtime.GetNSObject<T>(handle, owns: true)).ToFin(Fault.Of(MetalReason.Refused, subject)));

    // --- [EXECUTION]

    internal static IO<Unit> Denoised(CommandScope scope, PixelPass.Denoised pass, MPSImage color, MPSImage destination) =>
        pass.Filter.Switch((Scope: scope, pass.Quality, Color: color, Destination: destination),
            beauty: static (state, beauty) =>
                from albedo in beauty.Guides.TraverseM(guides => state.Scope.Image(guides.Albedo)).As()
                from normal in beauty.Guides.Bind(static guides => guides.Normal).TraverseM(normal => state.Scope.Image(normal)).As()
                let flags = RasmMetalDenoiseFlagBits.Hdr | (beauty.Guides.Match(Some: static guides => guides.Clean, None: static () => false) ? RasmMetalDenoiseFlagBits.CleanAux : default)
                from filtered in Filtered(state.Scope, RasmMetalDenoiseKind.Beauty, flags, state.Quality, state.Color, albedo, normal, state.Destination)
                select filtered,
            lightmap: static (state, lightmap) =>
                Filtered(state.Scope, RasmMetalDenoiseKind.Lightmap, lightmap.Directional ? RasmMetalDenoiseFlagBits.Directional : default, state.Quality, state.Color, None, None, state.Destination),
            albedo: static (state, _) =>
                Filtered(state.Scope, RasmMetalDenoiseKind.Albedo, flags: default, state.Quality, state.Color, None, None, state.Destination),
            normal: static (state, _) =>
                Filtered(state.Scope, RasmMetalDenoiseKind.Normal, flags: default, state.Quality, state.Color, None, None, state.Destination));

    private static IO<Unit> Filtered(
        CommandScope scope, RasmMetalDenoiseKind kind, RasmMetalDenoiseFlagBits flags, DenoiseQuality quality, MPSImage source, Option<MPSImage> albedo, Option<MPSImage> normal, MPSImage destination) =>
        (from extent in source.Colored
         from written in destination.Colored
         from matched in IO.lift(Fault.Unless(written == extent, MetalReason.Mismatch, (written, extent)))
         from albedoChecked in albedo.TraverseM(image => image.Colored.Bind(size => IO.lift(Fault.Unless(size == extent, MetalReason.Mismatch, (size, extent))))).As()
         from normalChecked in normal.TraverseM(image => image.Colored.Bind(size => IO.lift(Fault.Unless(size == extent, MetalReason.Mismatch, (size, extent))))).As()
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
         from executed in IO.lift(() => {
             RasmMetalDenoiseRequest request = new() {
                 color_buffer = (void*)shared.Handle,
                 albedo_buffer = albedoBuffer.Case is IMTLBuffer heldAlbedo ? (void*)heldAlbedo.Handle : null,
                 normal_buffer = normalBuffer.Case is IMTLBuffer heldNormal ? (void*)heldNormal.Handle : null,
                 output_buffer = (void*)shared.Handle,
                 width = (uint)extent.Width,
                 height = (uint)extent.Height,
                 kind = kind,
                 quality = quality,
                 flags = flags,
             };
             Fin<Unit> status = scope.Encoder.Oidn.Execute(request, token);
             GC.KeepAlive(shared);
             GC.KeepAlive(albedoBuffer);
             GC.KeepAlive(normalBuffer);
             return status;
         })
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
}
