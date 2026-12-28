using Metal;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Reconstruction;
using Rasm.Metal.Commands;
using Rasm.Metal.Reconstruction;

namespace Rasm.Metal.Denoising;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed unsafe class OpenImageDenoise : IDenoiser {
    private static readonly Lazy<nint> s_interface = new(static () =>
        NativeMethods.denoising_interface_verify(NativeMethods.InterfaceDigest) is scheduling_status.done
            ? (nint)NativeMethods.denoising_interface_read()
            : throw new InvalidOperationException($"{nameof(denoising_interface)} rejected headers 0x{NativeMethods.InterfaceDigest:X16}"));

    private readonly NativeResource _filter;

    private static denoising_interface* Functions => (denoising_interface*)s_interface.Value;

    private OpenImageDenoise(nint filter) => _filter = new(filter, static held => Functions->filter_destroy((denoising_filter*)held));

    public static Fin<IDenoiser> Open(IMTLDevice device)
        => Try.lift(() => {
            using IMTLCommandQueue? queue = device.CreateCommandQueue();
            denoising_filter* made = null;
            void* error = null;
            Fin<Unit> opened = queue is null
                ? Fault.Of(MetalReason.Refused, device.Name)
                : Functions->filter_create((void*)(nint)queue.Handle, &made, &error).Answered(error, device.Name);
            nint filter = (nint)made;
            return opened.Map(IDenoiser (_) => new OpenImageDenoise(filter));
        }).Run().MapFail(static error => error.HasException<DllNotFoundException>() || error.HasException<EntryPointNotFoundException>()
            ? Fault.Of(MetalReason.Missing, nameof(OpenImageDenoise), inner: Some(error)) : error);

    // --- [EXECUTION]

    public IO<Unit> Denoise(IMTLTexture picture, DenoiseFilter<IMTLTexture> filter, Option<IMTLTexture> output = default)
        => IO.liftAsync(environment => Task.Run(() => Executed(Described(filter) with {
            image = (void*)(nint)picture.Handle,
            output = (void*)output.Map(static texture => (nint)texture.Handle).IfNone(0),
        }, filter.Kind, environment.Token), CancellationToken.None)).Bind(static outcome => IO.lift(outcome));

    private Fin<Unit> Executed(denoising_request request, DenoiseKind subject, CancellationToken cancellation)
        => _filter.Retained(filter => NativeCall.Watched(progress: null, (cancelled, share) => {
            denoising_request stated = request with { cancelled = cancelled, share = share };
            void* error = null;
            return Functions->filter_execute((denoising_filter*)filter, &stated, &error).Answered(error, subject);
        }, cancellation));

    public Fin<EffectReach> Reach(GuidePrefilter prefilter)
        => _filter.Retained(filter => {
            denoising_reach reach = default;
            void* error = null;
            Fin<Unit> read = Functions->filter_reach_read((denoising_filter*)filter, Taken(prefilter), &reach, &error).Answered(error, nameof(Reach));
            EffectReach stated = new((int)reach.pixels, (int)reach.grid);
            return read.Map(_ => stated);
        });

    private static denoising_request Described(DenoiseFilter<IMTLTexture> filter)
        => new() {
            kind = filter.Kind switch {
                DenoiseKind.Beauty => denoising_kind.beauty,
                DenoiseKind.Lightmap => denoising_kind.lightmap,
                DenoiseKind.DirectionalLightmap => denoising_kind.directional_lightmap,
                DenoiseKind.Albedo => denoising_kind.albedo,
                DenoiseKind.Normal => denoising_kind.normal,
            },
            quality = filter.Quality switch {
                DenoiseQuality.Fast => denoising_quality.fast,
                DenoiseQuality.Balanced => denoising_quality.balanced,
                DenoiseQuality.High => denoising_quality.high,
            },
            encoding = filter.Encoding switch {
                DenoiseColorEncoding.HdrLinear => denoising_encoding.hdr,
                DenoiseColorEncoding.LdrLinear => denoising_encoding.linear,
                DenoiseColorEncoding.LdrSrgb => denoising_encoding.srgb,
            },
            albedo = (void*)filter.Guides.Map(static held => (nint)held.Albedo.Handle).IfNone(0),
            normal = (void*)filter.Guides.Bind(static held => held.Normal).Map(static normal => (nint)normal.Handle).IfNone(0),
            guides = Taken(filter.Prefilter),
            input_scale = filter.InputScale,
            memory = filter.MemoryBudgetMiB.Map(static mebibytes => (ulong)mebibytes << 20).IfNone(0UL),
        };

    private static denoising_guides Taken(GuidePrefilter prefilter)
        => prefilter switch {
            GuidePrefilter.None => denoising_guides.clean,
            GuidePrefilter.Fast => denoising_guides.noisy,
            GuidePrefilter.Accurate => denoising_guides.filtered,
        };

    // --- [CLEANUP]

    public void Dispose() => _filter.Dispose();
}
