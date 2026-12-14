using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Passes;

namespace Rasm.Metal.Pipelines;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed unsafe class OidnDevice(IMTLCommandQueue queue) : IDisposable {
    private readonly Lock _gate = new();
    private Option<nint> _opened;
    private Option<Memo<Fin<Unit>>> _pending;
    private bool _disposed;

    // --- [EXECUTION]

    internal Fin<Func<Fin<Unit>>> Executed(rasm_metal_denoise_request request) {
        lock (_gate) {
            return Open().Bind(denoiser => {
                Settle();
                return Denoiser.Called(error => {
                    rasm_metal_denoise_request bound = request;
                    return (NativeMethods.rasm_metal_denoiser_execute((rasm_metal_denoiser*)denoiser, &bound, error), unit);
                }, request.kind).Map(_ => {
                    Memo<Fin<Unit>> completion = memo(() => Try.lift(() => Synchronized(denoiser, request.kind)).Run());
                    _pending = completion;
                    return (Func<Fin<Unit>>)(() => Joined(completion));
                });
            });
        }
    }

    private Fin<Unit> Joined(Memo<Fin<Unit>> completion) {
        lock (_gate) {
            Fin<Unit> result = completion.Value;
            _pending = _pending.Filter(held => !ReferenceEquals(held, completion));
            return result;
        }
    }

    private void Settle() {
        _pending.Iter(static completion => { _ = completion.Value; });
        _pending = None;
    }

    private static Fin<Unit> Synchronized(nint denoiser, rasm_metal_denoise_kind kind)
        => Denoiser.Called(error => (NativeMethods.rasm_metal_denoiser_sync((rasm_metal_denoiser*)denoiser, error), unit), kind);

    private Fin<nint> Open() {
        Fin<nint> opened = _disposed
            ? Error.New(new ObjectDisposedException(nameof(OidnDevice)))
            : _opened.Match(Fin.Succ, () => Try.lift(Created).Run()
                .MapFail(static error => error.HasException<DllNotFoundException>() ? Fault.Of(MetalReason.Missing, typeof(NativeMethods), inner: Some(error)) : error));
        opened.IfSucc(handle => _opened = handle);
        return opened;
    }

    private Fin<nint> Created()
        => Denoiser.Called(error => {
            rasm_metal_denoiser* denoiser = null;
            rasm_metal_status status = NativeMethods.rasm_metal_denoiser_create(NativeMethods.InterfaceDigest, (void*)queue.Handle, &denoiser, error);
            return (status, (nint)denoiser);
        }, queue.Device.Name);

    // --- [RELEASE]

    public void Dispose() {
        lock (_gate) {
            _disposed = true;
            Option<nint> opened = _opened;
            _opened = None;
            try {
                Settle();
            } finally {
                opened.Iter(static handle => NativeMethods.rasm_metal_denoiser_destroy((rasm_metal_denoiser*)handle));
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static unsafe class Denoiser {

    // --- [STATUS]

    internal delegate (rasm_metal_status Status, T Value) NativeCall<T>(rasm_metal_error** error);

    internal static Fin<T> Called<T>(NativeCall<T> call, object subject) {
        rasm_metal_error* error = null;
        try {
            (rasm_metal_status status, T value) = call(&error);
            return Status(status, error, subject).Map(_ => value);
        } finally {
            NativeMethods.rasm_metal_error_destroy(error);
        }
    }

    private static Fin<Unit> Status(rasm_metal_status status, rasm_metal_error* error, object subject)
        => status switch {
            rasm_metal_status.done => unit,
            rasm_metal_status.unsupported => Fault.Of(MetalReason.Missing, subject, inner: Cause(error)),
            rasm_metal_status.failed => Fault.Of(MetalReason.DenoiserFailed, subject, inner: Cause(error)),
            rasm_metal_status.out_of_memory => Fault.Of(MetalReason.OutOfMemory, subject, inner: Cause(error)),
            rasm_metal_status.invalid => Fault.Of(MetalReason.Refused, (status, subject), inner: Cause(error)),
        };

    private static Option<Error> Cause(rasm_metal_error* error)
        => error is null ? None : Optional(Marshal.PtrToStringUTF8((nint)NativeMethods.rasm_metal_error_message_read(error))).Map(static text => Error.New(text));

    // --- [EXECUTION]

    internal static IO<Unit> Denoised(CommandScope scope, PixelPass.Denoised pass, MPSImage color, MPSImage destination)
        => pass.Filter.Switch((Scope: scope, pass.Quality, Color: color, Destination: destination),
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
        CommandScope scope, rasm_metal_denoise_kind kind, rasm_metal_denoise_flags flags, DenoiseQuality quality, MPSImage source, Option<MPSImage> albedo, Option<MPSImage> normal, MPSImage destination)
        => (from extent in Plane(source)
            from written in Plane(destination)
            from matched in IO.lift(Fault.Unless(written == extent, MetalReason.Mismatch, (written, extent)))
            let row = (nuint)extent.Width * (nuint)Unsafe.SizeOf<Vector4>()
            let bytes = row * (nuint)extent.Height
            from shared in scope.Rented(bytes)
            from albedoGuide in Guided(scope, albedo, extent, bytes)
            from normalGuide in Guided(scope, normal, extent, bytes)
            from submitted in IO.lift(() => {
                using IMTLBlitCommandEncoder blit = scope.Settled().BlitCommandEncoder;
                MTLSize size = new(extent.Width, extent.Height, 1);
                (source.Texture, Buffer: shared).Cons(albedoGuide.ToSeq() + normalGuide.ToSeq())
                    .Iter(copy => blit.CopyFromTexture(copy.Texture, 0, 0, new MTLOrigin(0, 0, 0), size, copy.Buffer, 0, row, bytes));
                blit.EndEncoding();
                scope.Settled().CommitAndContinue();
                return scope.Encoder.Oidn.Executed(new rasm_metal_denoise_request {
                    image_buffer = (void*)(nint)shared.Handle,
                    output_buffer = null,
                    albedo_buffer = (void*)Address(albedoGuide),
                    normal_buffer = (void*)Address(normalGuide),
                    width = (uint)extent.Width,
                    height = (uint)extent.Height,
                    input_scale = 0f,
                    format = rasm_metal_pixel_format.float4,
                    kind = kind,
                    quality = quality.Code(),
                    flags = flags,
                    reserved = 0u,
                }).Map(scope.Settled().Awaiting);
            })
            from loaded in IO.lift(() => {
                using IMTLBlitCommandEncoder blit = scope.Settled().BlitCommandEncoder;
                blit.CopyFromBuffer(shared, 0, row, bytes, new MTLSize(extent.Width, extent.Height, 1), destination.Texture, 0, 0, new MTLOrigin(0, 0, 0));
                blit.EndEncoding();
                return unit;
            })
            select loaded).Bracket();

    private static IO<PixelExtent> Plane(MPSImage image)
        => from extent in image.Colored
           from planar in IO.lift(Fault.Unless(image.Texture.ArrayLength == 1, ImagingReason.Unsupported, image.Texture.ArrayLength))
           select extent;

    private static IO<Option<(IMTLTexture Texture, IMTLBuffer Buffer)>> Guided(CommandScope scope, Option<MPSImage> guide, PixelExtent extent, nuint bytes)
        => guide.TraverseM(image =>
            from size in Plane(image)
            from matched in IO.lift(Fault.Unless(size == extent, MetalReason.Mismatch, (size, extent)))
            from buffer in scope.Rented(bytes)
            select (image.Texture, buffer)).As();

    private static nint Address(Option<(IMTLTexture Texture, IMTLBuffer Buffer)> guide) => guide.Map(static held => (nint)held.Buffer.Handle).IfNone(0);
}
