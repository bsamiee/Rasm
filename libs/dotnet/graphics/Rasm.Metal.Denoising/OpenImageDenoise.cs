using System.Runtime.InteropServices;
using Metal;
using Rasm.Imaging.Reconstruction;
using Rasm.Metal.Reconstruction;

namespace Rasm.Metal.Denoising;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed unsafe class OpenImageDenoise : IDenoiser {
    private delegate (metal_status Status, T Value) NativeCall<T>(metal_error** error);

    private static readonly Lazy<nint> s_interface = new(static () => {
        metal_denoiser_interface* table = NativeMethods.metal_denoiser_interface_resolve(NativeMethods.InterfaceDigest);
        return table is null ? throw new InvalidOperationException($"{nameof(metal_denoiser_interface)} rejected headers 0x{NativeMethods.InterfaceDigest:X16}") : (nint)table;
    });

    private readonly Lock _gate = new();
    private Option<nint> _opened;
    private Lazy<Fin<Unit>> _queued = new(static () => unit);

    private static metal_denoiser_interface* Table => (metal_denoiser_interface*)s_interface.Value;

    private OpenImageDenoise(nint denoiser) => _opened = denoiser;

    public static Fin<IDenoiser> Open(MetalRenderer renderer)
        => Try.lift(() => Called(error => {
            metal_denoiser* made = null;
            metal_status status = Table->create(NativeMethods.InterfaceDigest, (void*)(nint)renderer.Queue.Handle, &made, error);
            return (status, (nint)made);
        }, renderer.Device.Name)).Run()
            .Map(static IDenoiser (denoiser) => new OpenImageDenoise(denoiser))
            .MapFail(static error => error.HasException<DllNotFoundException>() || error.HasException<EntryPointNotFoundException>()
                ? Fault.Of(MetalReason.Missing, nameof(OpenImageDenoise), inner: Some(error)) : error);

    // --- [EXECUTION]

    public Fin<IO<Unit>> Denoise(DenoiseRequest request) {
        (metal_denoise_kind kind, metal_denoise_flags flags, float scale, Option<DenoiseGuides<IMTLTexture>> guides) = Configured(request.Filter);
        lock (_gate) {
            ignore(_queued.Value);
            return from denoiser in _opened.ToFin(Error.New(new ObjectDisposedException(nameof(OpenImageDenoise))))
                   from picture in Plane(request.Picture)
                   from albedo in guides.Traverse(static held => Plane(held.Albedo)).As()
                   from normal in guides.Bind(static held => held.Normal).Traverse(Plane).As()
                   from queued in Called(error => {
                       metal_denoise_request native = new() {
                           image = picture,
                           albedo = albedo.IfNone(default(metal_denoise_plane)),
                           normal = normal.IfNone(default(metal_denoise_plane)),
                           width = (uint)request.Picture.Width,
                           height = (uint)request.Picture.Height,
                           input_scale = scale,
                           kind = kind,
                           quality = request.Quality switch {
                               DenoiseQuality.Fast => metal_denoise_quality.fast,
                               DenoiseQuality.Balanced => metal_denoise_quality.balanced,
                               DenoiseQuality.High => metal_denoise_quality.high,
                           },
                           flags = flags,
                           memory_budget_mib = request.MemoryBudgetMiB.IfNone(uint.MaxValue),
                       };
                       return (Table->execute((metal_denoiser*)denoiser, &native, error), unit);
                   }, kind)
                   select Outcome(denoiser);
        }
    }

    private IO<Unit> Outcome(nint denoiser) {
        Lazy<Fin<Unit>> queued = _queued = new(() => Called(error => (Table->sync((metal_denoiser*)denoiser, error), unit), nameof(OpenImageDenoise)));
        return IO.lift(() => {
            lock (_gate)
                return queued.Value;
        });
    }

    private static (metal_denoise_kind Kind, metal_denoise_flags Flags, float Scale, Option<DenoiseGuides<IMTLTexture>> Guides) Configured(DenoiseFilter<IMTLTexture> filter)
        => filter switch {
            DenoiseFilter<IMTLTexture>.Beauty { Encoding: var encoding, Guides: var guides, InputScale: var scale } => (metal_denoise_kind.beauty, encoding switch {
                DenoiseColorEncoding.HdrLinear => metal_denoise_flags.none,
                DenoiseColorEncoding.LdrLinear => metal_denoise_flags.ldr_linear,
                DenoiseColorEncoding.LdrSrgb => metal_denoise_flags.ldr_srgb,
            } | (guides.Exists(static held => held.Clean) ? metal_denoise_flags.clean_aux : metal_denoise_flags.none), scale, guides),
            DenoiseFilter<IMTLTexture>.Lightmap { Directional: var directional, InputScale: var scale }
                => (metal_denoise_kind.lightmap, directional ? metal_denoise_flags.directional : metal_denoise_flags.none, scale, None),
            DenoiseFilter<IMTLTexture>.Albedo => (metal_denoise_kind.albedo, metal_denoise_flags.none, 0f, None),
            DenoiseFilter<IMTLTexture>.Normal => (metal_denoise_kind.normal, metal_denoise_flags.none, 0f, None),
        };

    private static Fin<metal_denoise_plane> Plane(IMTLTexture texture)
        => texture is {
            ParentTexture: null, TextureType: MTLTextureType.k2D, BufferBytesPerRow: > 0 and var row, PixelFormat: MTLPixelFormat.RGBA16Float or MTLPixelFormat.RGBA32Float,
            Buffer: { HazardTrackingMode: MTLHazardTrackingMode.Tracked } buffer,
        } ? new metal_denoise_plane {
            buffer = (void*)(nint)buffer.Handle, byte_offset = texture.BufferOffset, row_bytes = row,
            format = texture.PixelFormat is MTLPixelFormat.RGBA16Float ? metal_pixel_format.half4 : metal_pixel_format.float4,
        } : Fault.Of(MetalReason.Unsupported, (texture.Label, texture.TextureType, texture.PixelFormat));

    // --- [STATUS]

    private static Fin<T> Called<T>(NativeCall<T> call, object subject) {
        metal_error* error = null;
        try {
            (metal_status status, T value) = call(&error);
            Option<Error> cause = error is null ? None : Optional(Marshal.PtrToStringUTF8((nint)Table->error_message_read(error))).Map(static text => Error.New(text));
            return status switch {
                metal_status.done => value,
                metal_status.failed => Fault.Of(MetalReason.DenoiserFailed, subject, inner: cause),
                metal_status.invalid => Fault.Of(MetalReason.Invalid, subject, inner: cause),
                metal_status.unsupported => Fault.Of(MetalReason.Unsupported, subject, inner: cause),
                metal_status.out_of_memory => Fault.Of(MetalReason.OutOfMemory, subject, inner: cause),
                metal_status.endless => Fault.Of(MetalReason.Stalled, subject, inner: cause),
            };
        } finally {
            Table->error_destroy(error);
        }
    }

    // --- [CLEANUP]

    public void Dispose() {
        lock (_gate) {
            ignore(_queued.Value);
            _opened.Iter(static denoiser => Table->destroy((metal_denoiser*)denoiser));
            _opened = None;
        }
    }
}
