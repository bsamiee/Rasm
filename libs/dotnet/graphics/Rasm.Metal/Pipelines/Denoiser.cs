using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Pipelines;

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed unsafe class OidnDevice(IMTLCommandQueue queue) : IDisposable {
    private readonly Lock _gate = new();
    private Option<nint> _opened;
    private Option<Memo<Fin<Unit>>> _pending;
    private bool _disposed;

    // --- [EXECUTION]

    internal Fin<Func<Fin<Unit>>> Executed(metal_denoise_request request) {
        lock (_gate) {
            return Open().Bind(denoiser => {
                Settle();
                return Denoiser.Called(error => {
                    metal_denoise_request bound = request;
                    return (NativeMethods.metal_denoiser_execute((metal_denoiser*)denoiser, &bound, error), unit);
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

    private static Fin<Unit> Synchronized(nint denoiser, metal_denoise_kind kind) => Denoiser.Called(error => (NativeMethods.metal_denoiser_sync((metal_denoiser*)denoiser, error), unit), kind);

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
            metal_denoiser* denoiser = null;
            metal_status status = NativeMethods.metal_denoiser_create(NativeMethods.InterfaceDigest, (void*)queue.Handle, &denoiser, error);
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
                opened.Iter(static handle => NativeMethods.metal_denoiser_destroy((metal_denoiser*)handle));
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static unsafe class Denoiser {
    private readonly record struct Transfer(IMTLTexture Texture, IMTLBuffer Buffer, nuint Offset) {
        internal metal_denoise_plane Plane(nuint row)
            => new() { buffer = (void*)(nint)Buffer.Handle, byte_offset = Offset, row_bytes = row, format = metal_pixel_format.float4 };
    }

    // --- [STATUS]

    internal delegate (metal_status Status, T Value) NativeCall<T>(metal_error** error);

    internal static Fin<T> Called<T>(NativeCall<T> call, object subject) {
        metal_error* error = null;
        try {
            (metal_status status, T value) = call(&error);
            return Status(status, error, subject).Map(_ => value);
        } finally {
            NativeMethods.metal_error_destroy(error);
        }
    }

    private static Fin<Unit> Status(metal_status status, metal_error* error, object subject)
        => status switch {
            metal_status.done => unit,
            metal_status.unsupported => Fault.Of(MetalReason.Missing, subject, inner: Cause(error)),
            metal_status.failed => Fault.Of(MetalReason.DenoiserFailed, subject, inner: Cause(error)),
            metal_status.out_of_memory => Fault.Of(MetalReason.OutOfMemory, subject, inner: Cause(error)),
            metal_status.invalid => Fault.Of(MetalReason.Refused, (status, subject), inner: Cause(error)),
        };

    private static Option<Error> Cause(metal_error* error)
        => error is null ? None : Optional(Marshal.PtrToStringUTF8((nint)NativeMethods.metal_error_message_read(error))).Map(static text => Error.New(text));

    // --- [EXECUTION]

    internal static IO<Unit> Denoised(CommandScope scope, PixelPass.Denoised pass, MPSImage color, MPSImage destination)
        => pass.Filter switch {
            DenoiseFilter.Beauty beauty => from albedo in beauty.Guides.TraverseM(guides => scope.Image(guides.Albedo)).As()
                                           from normal in beauty.Guides.Bind(static guides => guides.Normal).TraverseM(scope.Image).As()
                                           let flags = (beauty.Guides.Exists(static guides => guides.Clean) ? metal_denoise_flags.clean_aux : metal_denoise_flags.none) | Encoding(beauty.Encoding)
                                           from filtered in Filtered(scope, pass, metal_denoise_kind.beauty, flags, color, albedo, normal, destination, beauty.InputScale)
                                           select filtered,
            DenoiseFilter.Lightmap lightmap => Filtered(
                scope, pass, metal_denoise_kind.lightmap, lightmap.Directional ? metal_denoise_flags.directional : metal_denoise_flags.none,
                color, None, None, destination, lightmap.InputScale),
            DenoiseFilter.Albedo => Filtered(scope, pass, metal_denoise_kind.albedo, metal_denoise_flags.none, color, None, None, destination),
            DenoiseFilter.Normal => Filtered(scope, pass, metal_denoise_kind.normal, metal_denoise_flags.none, color, None, None, destination),
        };

    private static metal_denoise_flags Encoding(DenoiseColorEncoding encoding)
        => encoding switch {
            DenoiseColorEncoding.HdrLinear => metal_denoise_flags.none,
            DenoiseColorEncoding.LdrLinear => metal_denoise_flags.ldr_linear,
            DenoiseColorEncoding.LdrSrgb => metal_denoise_flags.ldr_srgb,
        };

    private static IO<Unit> Filtered(
        CommandScope scope, PixelPass.Denoised pass, metal_denoise_kind kind, metal_denoise_flags flags, MPSImage source,
        Option<MPSImage> albedo, Option<MPSImage> normal, MPSImage destination, float inputScale = 0f)
        => (from extent in Plane(source)
            from written in Plane(destination)
            from matched in IO.lift(Fault.Unless(written == extent, MetalReason.Mismatch, (written, extent)))
            let row = (nuint)extent.Width * (nuint)Unsafe.SizeOf<Vector4>()
            let bytes = row * (nuint)extent.Height
            let size = new MTLSize(extent.Width, extent.Height, 1)
            from albedoGuide in Guide(albedo, extent)
            from normalGuide in Guide(normal, extent)
            from buffers in Transfers(scope, source.Texture, albedoGuide, normalGuide, bytes)
            from copied in scope.Stream.Blit(blit => buffers.Main.Cons(buffers.Albedo.ToSeq() + buffers.Normal.ToSeq())
                .Iter(copy => blit.CopyFromTexture(copy.Texture, 0, 0, default, size, copy.Buffer, copy.Offset, row, 0)))
            from committed in IO.lift(scope.Stream.CommitAndContinue)
            from submitted in IO.lift(() => scope.Encoder.Oidn.Executed(new metal_denoise_request {
                image = buffers.Main.Plane(row),
                albedo = buffers.Albedo.Map(copy => copy.Plane(row)).IfNone(default(metal_denoise_plane)),
                normal = buffers.Normal.Map(copy => copy.Plane(row)).IfNone(default(metal_denoise_plane)),
                width = (uint)extent.Width,
                height = (uint)extent.Height,
                input_scale = inputScale,
                kind = kind,
                quality = pass.Quality.Code(),
                flags = flags,
                memory_budget_mib = pass.MemoryBudgetMiB,
            }).Map(scope.Stream.Awaiting))
            from loaded in scope.Stream.Blit(blit => blit.CopyFromBuffer(buffers.Main.Buffer, buffers.Main.Offset, row, 0, size, destination.Texture, 0, 0, default))
            select loaded).Bracket();

    private static IO<PixelExtent> Plane(MPSImage image)
        => from extent in image.Colored
           from planar in IO.lift(Fault.Unless(image.Texture.ArrayLength == 1, ImagingReason.Unsupported, image.Texture.ArrayLength))
           select extent;

    private static IO<Option<IMTLTexture>> Guide(Option<MPSImage> guide, PixelExtent extent)
        => guide.TraverseM(image =>
            from size in Plane(image)
            from matched in IO.lift(Fault.Unless(size == extent, MetalReason.Mismatch, (size, extent)))
            select image.Texture).As();

    private static IO<(Transfer Main, Option<Transfer> Albedo, Option<Transfer> Normal)> Transfers(
        CommandScope scope, IMTLTexture image, Option<IMTLTexture> albedo, Option<IMTLTexture> normal, nuint bytes) {
        nuint normalStart = albedo.IsSome ? bytes * 2U : bytes;
        nuint required = normalStart + (normal.IsSome ? bytes : 0U);
        IO<Transfer> Separate(IMTLTexture texture) => scope.Rented(bytes).Map(buffer => new Transfer(texture, buffer, 0U));
        return required <= scope.Encoder.Device.MaxBufferLength
            ? scope.Rented(required).Map(buffer => (Main: new Transfer(image, buffer, 0U),
                Albedo: albedo.Map(texture => new Transfer(texture, buffer, bytes)), Normal: normal.Map(texture => new Transfer(texture, buffer, normalStart))))
            : from main in Separate(image)
              from albedoPlane in albedo.TraverseM(Separate).As()
              from normalPlane in normal.TraverseM(Separate).As()
              select (Main: main, Albedo: albedoPlane, Normal: normalPlane);
    }
}
