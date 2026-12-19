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
    private Option<(WeakReference<CommandStream> Stream, Memo<Fin<Unit>> Drained)> _pending;
    private bool _disposed;

    // --- [EXECUTION]

    internal Fin<Unit> Executed(CommandStream stream, metal_denoise_request request) {
        lock (_gate) {
            return Open().Bind(denoiser => {
                Settle(held => !held.TryGetTarget(out CommandStream? owner) || !ReferenceEquals(owner, stream));
                return Denoiser.Called(error => {
                    metal_denoise_request bound = request;
                    return (NativeMethods.metal_denoiser_execute((metal_denoiser*)denoiser, &bound, error), unit);
                }, request.kind).Map(_ => _pending.IsSome ? unit : Pending(stream, denoiser));
            });
        }
    }

    private Unit Pending(CommandStream stream, nint denoiser) {
        Memo<Fin<Unit>> drained = memo(() => Try.lift(() =>
            Denoiser.Called(error => (NativeMethods.metal_denoiser_sync((metal_denoiser*)denoiser, error), unit), queue.Device.Name)).Run());
        _pending = Some((new WeakReference<CommandStream>(stream), drained));
        return stream.Awaiting(() => Joined(drained));
    }

    private Fin<Unit> Joined(Memo<Fin<Unit>> drained) {
        lock (_gate) {
            Fin<Unit> result = drained.Value;
            _pending = _pending.Filter(held => !ReferenceEquals(held.Drained, drained));
            return result;
        }
    }

    private void Settle(Func<WeakReference<CommandStream>, bool> settles) {
        _pending.Filter(held => settles(held.Stream)).Iter(static held => { _ = held.Drained.Value; });
        _pending = _pending.Filter(held => !settles(held.Stream));
    }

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
                Settle(static _ => true);
            } finally {
                opened.Iter(static handle => NativeMethods.metal_denoiser_destroy((metal_denoiser*)handle));
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static unsafe class Denoiser {
    private readonly record struct Transfer(IMTLTexture Texture, IMTLBuffer Buffer, nuint Offset, nuint RowBytes) {
        internal metal_denoise_plane Plane
            => new() { buffer = (void*)(nint)Buffer.Handle, byte_offset = Offset, row_bytes = RowBytes, format = metal_pixel_format.float4 };

        internal bool RequiresCopy => Texture.Buffer?.Handle != Buffer.Handle;

        internal static Option<Transfer> Borrowed(IMTLTexture texture)
            => texture is {
                ParentTexture: null,
                TextureType: MTLTextureType.k2D,
                Buffer: { HazardTrackingMode: MTLHazardTrackingMode.Tracked, StorageMode: MTLStorageMode.Private or MTLStorageMode.Shared } buffer,
                BufferBytesPerRow: > 0 and var row,
            } ? Some(new Transfer(texture, buffer, texture.BufferOffset, row)) : None;

        internal static IO<Transfer> Staged(CommandScope scope, IMTLTexture texture, PixelExtent extent) {
            nuint row = (nuint)extent.Width * (nuint)Unsafe.SizeOf<Vector4>();
            return scope.Rented(row * (nuint)extent.Height).Map(buffer => new Transfer(texture, buffer, 0, row));
        }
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

    private static metal_denoise_flags Encoding(DenoiseColorEncoding encoding)
        => encoding switch {
            DenoiseColorEncoding.HdrLinear => metal_denoise_flags.none,
            DenoiseColorEncoding.LdrLinear => metal_denoise_flags.ldr_linear,
            DenoiseColorEncoding.LdrSrgb => metal_denoise_flags.ldr_srgb,
        };

    internal static IO<Unit> Denoised(CommandScope scope, PixelPass.Denoised pass, MPSImage color, MPSImage destination) {
        (metal_denoise_kind kind, metal_denoise_flags flags, float inputScale, Option<DenoiseGuides> guides) = pass.Filter switch {
            DenoiseFilter.Beauty beauty => (metal_denoise_kind.beauty, Encoding(beauty.Encoding)
                | (beauty.Guides.Exists(static guide => guide.Clean) ? metal_denoise_flags.clean_aux : metal_denoise_flags.none), beauty.InputScale, beauty.Guides),
            DenoiseFilter.Lightmap lightmap => (metal_denoise_kind.lightmap,
                lightmap.Directional ? metal_denoise_flags.directional : metal_denoise_flags.none, lightmap.InputScale, None),
            DenoiseFilter.Albedo => (metal_denoise_kind.albedo, metal_denoise_flags.none, 0f, None),
            DenoiseFilter.Normal => (metal_denoise_kind.normal, metal_denoise_flags.none, 0f, None),
        };
        return (from extent in Plane(destination)
                let size = new MTLSize(extent.Width, extent.Height, 1)
                from main in Read(scope, color, extent)
                from albedo in guides.TraverseM(guide => scope.Image(guide.Albedo).Bind(image => Read(scope, image, extent))).As()
                from normal in guides.Bind(static guide => guide.Normal).TraverseM(guide => scope.Image(guide).Bind(image => Read(scope, image, extent))).As()
                from output in main.RequiresCopy ? IO.pure(main) : Transfer.Staged(scope, destination.Texture, extent)
                from copied in scope.Stream.Blit(blit => main.Cons(albedo.ToSeq() + normal.ToSeq())
                    .Filter(static transfer => transfer.RequiresCopy)
                    .Iter(copy => blit.CopyFromTexture(copy.Texture, 0, 0, default, size, copy.Buffer, copy.Offset, copy.RowBytes, 0)))
                from committed in IO.lift(scope.Stream.CommitAndContinue)
                from submitted in IO.lift(() => scope.Encoder.Oidn.Executed(scope.Stream, new metal_denoise_request {
                    image = main.Plane,
                    output = output.Plane,
                    albedo = albedo.Map(static transfer => transfer.Plane).IfNone(default(metal_denoise_plane)),
                    normal = normal.Map(static transfer => transfer.Plane).IfNone(default(metal_denoise_plane)),
                    width = (uint)extent.Width,
                    height = (uint)extent.Height,
                    input_scale = inputScale,
                    kind = kind,
                    quality = pass.Quality.Code(),
                    flags = flags,
                    memory_budget_mib = pass.MemoryBudgetMiB,
                }))
                from loaded in scope.Stream.Blit(blit => blit.CopyFromBuffer(output.Buffer, output.Offset, output.RowBytes, 0, size, destination.Texture, 0, 0, default))
                select loaded).Bracket();
    }

    private static IO<PixelExtent> Plane(MPSImage image)
        => from extent in image.Colored
           from planar in IO.lift(Fault.Unless(image.Texture.ArrayLength == 1, ImagingReason.Unsupported, image.Texture.ArrayLength))
           select extent;

    private static IO<Transfer> Read(CommandScope scope, MPSImage image, PixelExtent extent)
        => from size in Plane(image)
           from matched in IO.lift(Fault.Unless(size == extent, MetalReason.Mismatch, (size, extent)))
           from plane in Transfer.Borrowed(image.Texture).Match(Some: IO.pure<Transfer>, None: () => Transfer.Staged(scope, image.Texture, extent))
           select plane;
}
