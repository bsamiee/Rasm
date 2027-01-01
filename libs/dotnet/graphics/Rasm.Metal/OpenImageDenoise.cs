using Metal;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Reconstruction;
using Rasm.Metal.Commands;
using Rasm.Metal.Pipelines;
using Rasm.Metal.Reconstruction;

namespace Rasm.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed unsafe class OpenImageDenoise : IDenoiser {
    private static readonly SchedulingInterface s_interface = new(nameof(OpenImageDenoise), static () => DenoisingNative.denoising_interface_verify(DenoisingNative.InterfaceDigest));
    private static readonly Lazy<nint> s_functions = new(static () => (nint)DenoisingNative.denoising_interface_read());

    private readonly NativeResource _filter;

    private OpenImageDenoise(nint filter) => _filter = new(filter, static held => Functions->filter_destroy((denoising_filter*)held));

    private static denoising_interface* Functions => (denoising_interface*)s_functions.Value;

    public static Fin<IDenoiser> Open(IMTLDevice device)
        => s_interface.Run(() => {
            using IMTLCommandQueue? queue = device.CreateCommandQueue();
            denoising_filter* made = null;
            void* error = null;
            Fin<Unit> opened = queue is null
                ? Fault.Of(MetalReason.Refused, device.Name)
                : Functions->filter_create((void*)(nint)queue.Handle, &made, &error).Answered(error, device.Name);
            nint filter = (nint)made;
            return opened.Map(IDenoiser (_) => new OpenImageDenoise(filter));
        });

    public IO<Unit> Denoise(IMTLTexture picture, DenoiseFilter<IMTLTexture> filter, Option<IMTLTexture> output = default)
        => IO.liftAsync(environment => Task.Run(() => _filter.Retained(address => NativeCall.Watched(progress: null, (cancelled, share) => {
            denoising_request request = Described(filter) with {
                image = (void*)(nint)picture.Handle,
                output = (void*)output.Map(static texture => (nint)texture.Handle).IfNone(0),
                cancelled = cancelled,
                share = share,
            };
            void* error = null;
            scheduling_status status = Functions->filter_execute((denoising_filter*)address, &request, &error);
            GC.KeepAlive(picture);
            GC.KeepAlive(filter);
            GC.KeepAlive(output);
            return status.Answered(error, filter.Kind);
        }, environment.Token)), CancellationToken.None)).Bind(static outcome => IO.lift(outcome));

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
            kind = filter.Kind.Code(),
            quality = filter.Quality.Code(),
            encoding = filter.Encoding.Code(),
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

    public void Dispose() => _filter.Dispose();
}
