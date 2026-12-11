using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Passes;

namespace Rasm.Metal.Pipelines;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed unsafe class OidnDevice(IMTLCommandQueue queue) : IDisposable {
    private readonly Lock _gate = new();
    private Option<nint> _opened;
    private Option<(long Ticket, rasm_metal_denoise_kind Kind)> _pending;
    private HashMap<long, Error> _failed = [];
    private long _issued;
    private bool _disposed;

    // --- [EXECUTION]

    internal Fin<Func<Fin<Unit>>> Executed(rasm_metal_denoise_request request) {
        lock (_gate) {
            return Open().Bind(denoiser => {
                Settle(denoiser);
                rasm_metal_denoise_request bound = request;
                rasm_metal_error* error = null;
                try {
                    rasm_metal_status status = NativeMethods.rasm_metal_denoiser_execute((rasm_metal_denoiser*)denoiser, &bound, &error);
                    return Denoiser.Status(status, error, request.kind).Map(_ => {
                        long ticket = ++_issued;
                        _pending = (ticket, request.kind);
                        return (Func<Fin<Unit>>)(() => Joined(ticket));
                    });
                } finally {
                    NativeMethods.rasm_metal_error_destroy(error);
                }
            });
        }
    }

    private Fin<Unit> Joined(long ticket) {
        lock (_gate) {
            if (_pending.Exists(run => run.Ticket == ticket))
                _opened.Iter(Settle);
            Option<Error> failure = _failed.Find(ticket);
            _failed = _failed.Remove(ticket);
            return failure.Match<Fin<Unit>>(Some: static error => error, None: static () => unit);
        }
    }

    private void Settle(nint denoiser) {
        _pending.Iter(run => {
            rasm_metal_error* error = null;
            try {
                rasm_metal_status status = NativeMethods.rasm_metal_denoiser_sync((rasm_metal_denoiser*)denoiser, &error);
                Denoiser.Status(status, error, run.Kind).IfFail(failure => { _failed = _failed.Add(run.Ticket, failure); });
            } finally {
                NativeMethods.rasm_metal_error_destroy(error);
            }
        });
        _pending = None;
    }

    private Fin<nint> Open() {
        Fin<nint> opened = (_disposed, _opened.Case) switch {
            (true, _) => Error.New(new ObjectDisposedException(nameof(OidnDevice))),
            (false, nint held) => held,
            _ => Try.lift(Created).Run()
                .MapFail(static error => error.HasException<DllNotFoundException>() ? Fault.Of(MetalReason.Missing, typeof(NativeMethods), inner: Some(error)) : error),
        };
        opened.IfSucc(handle => _opened = handle);
        return opened;
    }

    private Fin<nint> Created() {
        rasm_metal_denoiser* denoiser = null;
        rasm_metal_error* error = null;
        try {
            rasm_metal_status status = NativeMethods.rasm_metal_denoiser_create(NativeMethods.InterfaceDigest, (void*)queue.Handle, &denoiser, &error);
            nint handle = (nint)denoiser;
            return Denoiser.Status(status, error, queue.Device.Name).Map(_ => handle);
        } finally {
            NativeMethods.rasm_metal_error_destroy(error);
        }
    }

    // --- [RELEASE]

    public void Dispose() {
        lock (_gate) {
            _disposed = true;
            if (_opened.Case is not nint handle)
                return;
            _opened = None;
            try {
                Settle(handle);
            } finally {
                NativeMethods.rasm_metal_denoiser_destroy((rasm_metal_denoiser*)handle);
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static unsafe class Denoiser {

    // --- [STATUS]

    internal static Fin<Unit> Status(rasm_metal_status status, rasm_metal_error* error, object subject) =>
        status switch {
            rasm_metal_status.done => unit,
            rasm_metal_status.unsupported => Fault.Of(MetalReason.Missing, subject, inner: Cause(error)),
            rasm_metal_status.failed => Fault.Of(MetalReason.DenoiserFailed, subject, inner: Cause(error)),
            rasm_metal_status.out_of_memory => Fault.Of(MetalReason.OutOfMemory, subject, inner: Cause(error)),
            rasm_metal_status.invalid => Fault.Of(MetalReason.Refused, (status, subject), inner: Cause(error)),
        };

    private static Option<Error> Cause(rasm_metal_error* error) =>
        error is null ? None : Optional(Marshal.PtrToStringUTF8((nint)NativeMethods.rasm_metal_error_message_read(error))).Map(static text => Error.New(text));

    // --- [EXECUTION]

    internal static IO<Unit> Denoised(CommandScope scope, PixelPass.Denoised pass, MPSImage color, MPSImage destination) =>
        pass.Filter.Switch((Scope: scope, pass.Quality, Color: color, Destination: destination),
            beauty: static (state, beauty) =>
                from albedo in beauty.Guides.TraverseM(guides => state.Scope.Image(guides.Albedo)).As()
                from normal in beauty.Guides.Bind(static guides => guides.Normal).TraverseM(normal => state.Scope.Image(normal)).As()
                let flags = beauty.Guides.Exists(static guides => guides.Clean) ? rasm_metal_denoise_flags.clean_aux : rasm_metal_denoise_flags.none
                from filtered in Filtered(state.Scope, rasm_metal_denoise_kind.beauty, flags, state.Quality, state.Color, albedo, normal, state.Destination)
                select filtered,
            lightmap: static (state, lightmap) =>
                Filtered(state.Scope, rasm_metal_denoise_kind.lightmap, lightmap.Directional ? rasm_metal_denoise_flags.directional : rasm_metal_denoise_flags.none, state.Quality, state.Color, None, None, state.Destination),
            albedo: static (state, _) =>
                Filtered(state.Scope, rasm_metal_denoise_kind.albedo, rasm_metal_denoise_flags.none, state.Quality, state.Color, None, None, state.Destination),
            normal: static (state, _) =>
                Filtered(state.Scope, rasm_metal_denoise_kind.normal, rasm_metal_denoise_flags.none, state.Quality, state.Color, None, None, state.Destination));

    private static IO<Unit> Filtered(
        CommandScope scope, rasm_metal_denoise_kind kind, rasm_metal_denoise_flags flags, DenoiseQuality quality, MPSImage source, Option<MPSImage> albedo, Option<MPSImage> normal, MPSImage destination) =>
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
         from completion in IO.lift(scope.Encoder.Oidn.Executed(new rasm_metal_denoise_request {
             image_buffer = (void*)shared.Handle,
             output_buffer = null,
             albedo_buffer = albedoBuffer.Case is IMTLBuffer heldAlbedo ? (void*)heldAlbedo.Handle : null,
             normal_buffer = normalBuffer.Case is IMTLBuffer heldNormal ? (void*)heldNormal.Handle : null,
             width = (uint)extent.Width,
             height = (uint)extent.Height,
             input_scale = 0f,
             format = rasm_metal_pixel_format.float4,
             kind = kind,
             quality = quality.Code(),
             flags = flags,
             reserved = 0u,
         }))
         from awaited in IO.lift(() => scope.Buffer.Awaiting(completion))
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
