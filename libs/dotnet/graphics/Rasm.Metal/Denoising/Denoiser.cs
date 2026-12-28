using System.Runtime.InteropServices;
using Metal;
using MetalPerformanceShaders;
using Rasm.Imaging;
using Rasm.Imaging.Filtering;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Textures;

namespace Rasm.Metal.Denoising;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed unsafe class OidnDevice(IMTLCommandQueue queue) : IDisposable {
    private readonly Lock _gate = new();
    private Option<nint> _opened;
    private Option<Func<Fin<Unit>>> _pending;
    private bool _disposed;

    internal Fin<Unit> Executed(CommandStream stream, metal_denoise_request request) {
        lock (_gate)
            return from drained in _pending.Filter(held => !stream.Awaits(held)).Match(Some: static pending => pending(), None: static Fin<Unit> () => unit)
                   from denoiser in Open()
                   from executed in Denoiser.Called(error => {
                       metal_denoise_request bound = request;
                       return (Denoiser.Table->execute((metal_denoiser*)denoiser, &bound, error), unit);
                   }, request.kind)
                   select _pending.IsSome ? unit : Pending(stream, denoiser);
    }

    private Unit Pending(CommandStream stream, nint denoiser) {
        Lazy<Fin<Unit>> completion = new(() => {
            _pending = None;
            return Try.lift(() => Denoiser.Called(error =>
                (Denoiser.Table->sync((metal_denoiser*)denoiser, error), unit), queue.Device.Name)).Run();
        });
        _pending = Some(Joined);
        return stream.Awaiting(Joined);

        Fin<Unit> Joined() {
            lock (_gate)
                return completion.Value;
        }
    }

    private Fin<nint> Open() {
        Fin<nint> opened = _disposed
            ? Error.New(new ObjectDisposedException(nameof(OidnDevice)))
            : _opened.Match(Fin.Succ, () => Try.lift(Created).Run()
                .MapFail(static error => error.HasException<DllNotFoundException>() || error.HasException<EntryPointNotFoundException>()
                    ? Fault.Of(MetalReason.Missing, typeof(NativeMethods), inner: Some(error)) : error));
        opened.IfSucc(handle => _opened = handle);
        return opened;
    }

    private Fin<nint> Created()
        => Denoiser.Called(error => {
            metal_denoiser* denoiser = null;
            metal_status status = Denoiser.Table->create(NativeMethods.InterfaceDigest, (void*)queue.Handle, &denoiser, error);
            return (status, (nint)denoiser);
        }, queue.Device.Name);

    public void Dispose() {
        lock (_gate) {
            _disposed = true;
            Option<nint> opened = _opened;
            _opened = None;
            try {
                _pending.IfSome(static pending => pending().ThrowIfFail());
            } finally {
                opened.Iter(static handle => Denoiser.Table->destroy((metal_denoiser*)handle));
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static unsafe class Denoiser {
    private static readonly Lazy<nint> s_interface = new(static () => {
        metal_denoiser_interface* table = NativeMethods.metal_denoiser_interface_resolve(NativeMethods.InterfaceDigest);
        return table is null ? throw new InvalidOperationException($"{nameof(metal_denoiser_interface)} rejected headers 0x{NativeMethods.InterfaceDigest:X16}") : (nint)table;
    });

    internal static metal_denoiser_interface* Table => (metal_denoiser_interface*)s_interface.Value;

    private readonly record struct Transfer(IMTLTexture Texture, IMTLBuffer Buffer, nuint Offset, nuint RowBytes, bool RequiresCopy) {
        internal metal_denoise_plane Plane
            => new() {
                buffer = (void*)(nint)Buffer.Handle, byte_offset = Offset, row_bytes = RowBytes,
                format = Texture.PixelFormat is MTLPixelFormat.RGBA16Float ? metal_pixel_format.half4 : metal_pixel_format.float4,
            };

        internal static Option<Transfer> Borrowed(IMTLTexture texture)
            => texture is {
                ParentTexture: null,
                TextureType: MTLTextureType.k2D,
                Buffer: { HazardTrackingMode: MTLHazardTrackingMode.Tracked, StorageMode: MTLStorageMode.Private or MTLStorageMode.Shared } buffer,
                BufferBytesPerRow: > 0 and var row,
            } ? Some(new Transfer(texture, buffer, texture.BufferOffset, row, RequiresCopy: false)) : None;

        internal static IO<Transfer> Staged(CommandScope scope, IMTLTexture texture, PixelExtent extent) {
            int scalar = texture.PixelFormat is MTLPixelFormat.RGBA16Float ? sizeof(Half) : sizeof(float);
            nuint row = (nuint)extent.Width * 4u * (nuint)scalar;
            return scope.Rented(row * (nuint)extent.Height).Map(buffer => new Transfer(texture, buffer, 0, row, RequiresCopy: true));
        }
    }

    internal delegate (metal_status Status, T Value) NativeCall<T>(metal_error** error);

    // --- [STATUS]

    internal static Fin<T> Called<T>(NativeCall<T> call, object subject) {
        metal_denoiser_interface* table = Table;
        metal_error* error = null;
        try {
            (metal_status status, T value) = call(&error);
            return Status(status, error, subject).Map(_ => value);
        } finally {
            table->error_destroy(error);
        }
    }

    private static Fin<Unit> Status(metal_status status, metal_error* error, object subject)
        => status switch {
            metal_status.done => unit,
            metal_status.unsupported => Fault.Of(MetalReason.Unsupported, subject, inner: Cause(error)),
            metal_status.failed => Fault.Of(MetalReason.DenoiserFailed, subject, inner: Cause(error)),
            metal_status.out_of_memory => Fault.Of(MetalReason.OutOfMemory, subject, inner: Cause(error)),
            metal_status.endless => Fault.Of(MetalReason.Stalled, subject, inner: Cause(error)),
            metal_status.invalid => Fault.Of(MetalReason.Invalid, subject, inner: Cause(error)),
        };

    private static Option<Error> Cause(metal_error* error)
        => error is null ? None : Optional(Marshal.PtrToStringUTF8((nint)Table->error_message_read(error))).Map(static text => Error.New(text));

    // --- [EXECUTION]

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
                let sharesFormat = color.PixelFormat == destination.PixelFormat
                from output in (sharesFormat, main.RequiresCopy) switch {
                    (true, true) => IO.pure(main),
                    (true, false) => Transfer.Staged(scope, color.Texture, extent),
                    (false, _) => Transfer.Staged(scope, destination.Texture, extent),
                }
                from initialized in sharesFormat ? IO.pure(unit) : IO.lift(() => scope.Stream.Transfer(
                    color.Texture, destination.Texture, None, None)).Bind(static transfer => transfer)
                from copied in scope.Stream.Blit(blit => (Seq(main, output) + albedo.ToSeq() + normal.ToSeq()).Distinct()
                    .Filter(static transfer => transfer.RequiresCopy)
                    .Iter(copy => blit.CopyFromTexture(copy.Texture, 0, 0, default, size, copy.Buffer, copy.Offset, copy.RowBytes, 0)))
                from committed in IO.lift(scope.Stream.CommitAndContinue)
                from submitted in IO.lift(() => scope.Renderer.Oidn.Executed(scope.Stream, new metal_denoise_request {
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
                    memory_budget_mib = pass.MemoryBudgetMiB.IfNone(uint.MaxValue),
                }))
                from loaded in scope.Stream.Blit(blit => blit.CopyFromBuffer(output.Buffer, output.Offset, output.RowBytes, 0, size, destination.Texture, 0, 0, default))
                select loaded).Bracket();
    }

    private static metal_denoise_flags Encoding(DenoiseColorEncoding encoding)
        => encoding switch {
            DenoiseColorEncoding.HdrLinear => metal_denoise_flags.none,
            DenoiseColorEncoding.LdrLinear => metal_denoise_flags.ldr_linear,
            DenoiseColorEncoding.LdrSrgb => metal_denoise_flags.ldr_srgb,
        };

    private static IO<PixelExtent> Plane(MPSImage image) {
        IMTLTexture texture = image.Texture;
        return IO.lift(Fault.Unless(
                texture is { TextureType: MTLTextureType.k2D, PixelFormat: MTLPixelFormat.RGBA16Float or MTLPixelFormat.RGBA32Float },
                ImagingReason.Unsupported, (texture.TextureType, texture.PixelFormat)))
            .Bind(_ => IO.lift(image.Dimensions));
    }

    private static IO<Transfer> Read(CommandScope scope, MPSImage image, PixelExtent extent)
        => from size in Plane(image)
           from matched in IO.lift(Fault.Unless(size == extent, MetalReason.Mismatch, (size, extent)))
           from plane in Transfer.Borrowed(image.Texture).Match(Some: IO.pure, None: () => Transfer.Staged(scope, image.Texture, extent))
           select plane;
}
