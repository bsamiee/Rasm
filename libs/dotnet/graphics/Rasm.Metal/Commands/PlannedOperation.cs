using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Foundation;
using Metal;
using MetalPerformanceShaders;
using ObjCRuntime;
using Rasm.ClangSharp;
using Rasm.Imaging;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Pictures;

namespace Rasm.Metal.Commands;

// --- [TYPES] ---------------------------------------------------------------------------

internal readonly union PlannedSource(Option<Picture>, Picture, KernelResource, PictureCopies, MPSImage, Option<IMTLTexture>, BufferRange, IMTLResource) {
    internal static PlannedSource Of<T>(Option<T> resource) where T : KernelResource => resource.Map(static held => new PlannedSource(held)).IfNone(new PlannedSource(Option<Picture>.None));
}

internal sealed record PictureCopies(Seq<Picture> Pictures) {
    internal bool Layered { get; init; }
    internal bool Mipmapped { get; init; }
    internal Option<int> Layer { get; init; }
    internal MTLPixelFormat Format { get; init; } = MTLPixelFormat.RGBA16Float;

    internal static PictureCopies WithMipmaps(Option<Picture> picture) => new(picture.ToSeq()) { Mipmapped = true };
}

internal readonly record struct PlannedResource(uint Role, Option<IMTLResource> Object, ulong Offset = 0, ulong Version = 0);

internal sealed record PlannedWindow(Option<int> Across, Option<int> Down, int Step, uint Earlier,
    ulong Carried, Option<PixelExtent> Size, ulong Bytes);

internal sealed record PlannedOperation(object Name, nint Planner, Func<PinnedMemory, nint> Record, Seq<uint> Written, Seq<(uint Role, PlannedSource Source)> Read) {
    internal Option<PixelExtent> Size { get; init; }
    internal bool Resizes { get; init; }
    internal Option<object> Kept { get; init; }
    internal Seq<uint> Beside { get; private init; }
    internal Seq<uint> Prepared { get; private init; }
    internal Seq<PlannedSource> Reached { get; init; }
    internal Option<string> ShaderResource { get; init; }
    internal Assembly Library { get; init; } = typeof(PlannedOperation).Assembly;

    internal static unsafe PlannedOperation Of<T, TRole>(string planner, Func<PinnedMemory, T> record, Seq<TRole> written, Seq<(TRole Role, PlannedSource Source)> read = default)
        where T : unmanaged where TRole : unmanaged, Enum
        => new(planner, GraphicsSession.Export(planner).ThrowIfFail(), pins => (nint)pins.Of<T>(record(pins)), written.Map(Number).Strict(), read.Map(static row => (Number(row.Role), row.Source)).Strict());

    internal static PlannedOperation Of<T, TRole>(string planner, Func<PinnedMemory, T> record, TRole written, Seq<(TRole Role, PlannedSource Source)> read = default)
        where T : unmanaged where TRole : unmanaged, Enum => Of(planner, record, Seq(written), read);

    internal static PlannedOperation Of<T, TRole>(string planner, T record, TRole written, Seq<(TRole Role, PlannedSource Source)> read = default)
        where T : unmanaged where TRole : unmanaged, Enum => Of(planner, _ => record, Seq(written), read);

    internal static uint Number<TRole>(TRole role) where TRole : unmanaged, Enum => Unsafe.BitCast<TRole, uint>(role);

    internal PlannedOperation Following(bool follows, object? layer = null) => this with { Kept = follows ? Some(layer ?? (Name, Written)) : None };

    internal PlannedOperation Asking<TRole>(Seq<TRole> beside = default, Seq<TRole> prepared = default) where TRole : unmanaged, Enum
        => this with { Beside = beside.Map(Number).Strict(), Prepared = prepared.Map(Number).Strict() };

    // --- [RUNS]

    internal static (nint Address, IDisposable Owner) Pinned(Func<PinnedMemory, nint> record) {
        PinnedMemory pins = new();
        try {
            return (record(pins), pins);
        } catch {
            pins.Dispose();
            throw;
        }
    }

    internal KernelRun Run(PixelExtent extent, Option<UInt128> version, params Seq<KernelOutput> outputs)
        => new(new KernelPlan(Library, Planner, extent, () => Pinned(Record)) {
            ShaderResource = ShaderResource,
            Reads = Read.Choose(static row => Resource(row.Source).Map(resource => (row.Role, resource))).Strict(), Reached = Reached.Choose(Resource).Strict(), Writes = Written, Version = version, Kept = Kept,
            Mipmapped = Read.Filter(static row => row.Source is PictureCopies { Mipmapped: true }).Map(static row => row.Role).Strict(),
        }, outputs);

    private static Option<KernelResource> Resource(PlannedSource source)
        => source switch {
            Option<Picture> picture => picture.Map(static held => (KernelResource)held),
            KernelResource resource => resource,
            PictureCopies { Pictures: [var only], Layer.IsNone: true } => only,
            PictureCopies or MPSImage or Option<IMTLTexture> or BufferRange or IMTLResource => None,
        };

    // --- [QUESTIONS]

    internal Fin<EffectReach> Reach(PixelExtent whole, Type subject)
        => Asked(Size.IfNone(whole)).Bind(window => (window.Across, window.Down).Apply((across, down) => new EffectReach(int.Max(across, down), window.Step)).As()
            .ToFin(Fault.Of(ImagingReason.Unsupported, subject)));

    internal Fin<PixelExtent> Made(PixelExtent whole) => Resizes ? Asked(Size.IfNone(whole)).Bind(window => window.Size.ToFin(Fault.Of(MetalReason.Missing, Written))) : whole;

    internal scheduling_request Request(PixelExtent size, Seq<uint> filled, ulong kept = 0UL) {
        return new() { width = (uint)size.Width, height = (uint)size.Height, kept = kept, held = Mask(filled), wanted = Mask(Written) };

        static ulong Mask(Seq<uint> roles) => roles.Fold(0UL, static (mask, role) => role < sizeof(ulong) * 8 ? mask | (1UL << (int)role) : mask);
    }

    internal unsafe Fin<PlannedWindow> Asked(PixelExtent size, ulong kept = 0UL) {
        delegate* unmanaged[Cdecl]<void*, scheduling_request*, void*, nuint, scheduling_refusal*, nuint> plan
            = (delegate* unmanaged[Cdecl]<void*, scheduling_request*, void*, nuint, scheduling_refusal*, nuint>)Planner;
        using PinnedMemory pins = new();
        void* record = (void*)Record(pins);
        Seq<uint> filled = Read.Filter(row => row.Source is not (Option<Picture> { IsNone: true } or Option<IMTLTexture> { IsNone: true } or PictureCopies { Pictures.IsEmpty: true }) && !Beside.Exists(role => role == row.Role)).Map(static row => row.Role) + Prepared;
        scheduling_request request = Request(size, filled, kept);
        scheduling_request* asked = &request;
        return SchedulingOutcome.Written<scheduling_plan, PlannedWindow>(Name, (storage, capacity, refusal) => plan(record, asked, storage, capacity, refusal), Stated);
    }

    private unsafe PlannedWindow Stated(scheduling_plan plan) {
        scheduling_resource* resources = plan.resources;
        Option<scheduling_resource> written = toSeq(Range(0, (int)plan.resource_count)).Map(index => resources[index])
            .Find(resource => resource.source is scheduling_source.caller && Written.Exists(role => role == resource.role));
        return new(SchedulingOutcome.Counted(plan.reach[0]), SchedulingOutcome.Counted(plan.reach[1]), (int)plan.step, plan.earlier, plan.carried,
            written.Bind(static resource => PixelExtent.Validated((int)resource.extent[0], (int)resource.extent[1]).ToOption()), written.Map(static resource => resource.bytes).IfNone(0UL));
    }
}

internal sealed unsafe class SchedulingInterface(object subject, Func<scheduling_status> verify) {
    private readonly Lazy<Fin<Unit>> _compatible = new(() => verify().Answered(error: null, subject), LazyThreadSafetyMode.PublicationOnly);

    internal Fin<T> Run<T>(Func<Fin<T>> call)
        => Try.lift(() => _compatible.Value.Bind(_ => call())).Run()
            .MapFail(error => error.HasException<DllNotFoundException>() || error.HasException<EntryPointNotFoundException>()
                ? Fault.Of(MetalReason.Missing, subject, inner: error) : error);
}

public sealed record RefusedPlace(object Subject) {
    public Option<int> Operation { get; init; }
    public Option<int> Role { get; init; }
    public Option<int> Row { get; init; }
    public Option<(double Value, double Least, double Most)> Limits { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class PlannedResults {
    extension(IMTLResource made) {
        internal Option<T> As<T>() where T : class, IMTLResource => Optional(made as T ?? Runtime.GetINativeObject<T>(made.Handle, owns: false));
    }
}

public static unsafe class SchedulingOutcome {
    internal delegate nuint Write(void* storage, nuint size, scheduling_refusal* refusal);

    internal static Fin<TResult> Written<T, TResult>(object subject, Write write, Func<T, TResult> read) where T : unmanaged where TResult : notnull {
        scheduling_refusal refusal = default;
        nuint size = write(storage: null, 0, &refusal);
        if (size < (nuint)sizeof(T))
            return size is 0 ? refusal.Refused(subject) : Fault.Of(MetalReason.Invalid, subject);
        void* storage = NativeMemory.AlignedAlloc(size, alignment: 16);
        try {
            return write(storage, size, &refusal) switch {
                0 => refusal.Refused(subject),
                var written when written == size => read(*(T*)storage),
                _ => Fault.Of(MetalReason.Invalid, subject),
            };
        } finally {
            NativeMemory.AlignedFree(storage);
        }
    }

    public static Fault<MetalReason> Refused(this scheduling_refusal refusal, object subject)
        => Optional(Marshal.PtrToStringUTF8((nint)refusal.control)).Match(
            Some: control => Fault.Of(MetalReason.Invalid, new RefusedPlace(control) {
                Row = Counted(refusal.row), Limits = Some((refusal.value, refusal.least, refusal.most)),
            }),
            None: () => Fault.Of(MetalReason.OutOfMemory, subject));

    extension(scheduling_status status) {
        public Fin<Unit> Answered(void* error, object subject) {
            using NSError? told = Runtime.GetNSObject<NSError>((nint)error, owns: true);
            graphics_fault fault = error is null ? default : NativeMethods.graphics_error_read(error);
            Option<Error> cause = Optional(told).Map(static held => Error.New(new NSErrorException(held)));
            object named = Optional(told?.LocalizedFailureReason).Map<object>(static control => control).IfNone(subject);
            object place = fault is { operation: 0u, role: 0u, row: 0u, limited: 0u } ? named : new RefusedPlace(named) {
                Operation = Counted(fault.operation), Role = Counted(fault.role), Row = Counted(fault.row),
                Limits = fault.limited is 0u ? None : Some((fault.value, fault.least, fault.most)),
            };
            return status switch {
                scheduling_status.done => unit,
                scheduling_status.cancelled => Errors.Cancelled,
                scheduling_status.missing => Fault.Of(MetalReason.Missing, place, inner: cause),
                scheduling_status.invalid => Fault.Of(MetalReason.Invalid, place, inner: cause),
                scheduling_status.unsupported => Fault.Of(MetalReason.Unsupported, place, inner: cause),
                scheduling_status.failed => Fault.Of(MetalReason.Failed, place, inner: cause),
                scheduling_status.diverged => Fault.Of(MetalReason.Diverged, place, inner: cause),
                scheduling_status.out_of_memory => Fault.Of(MetalReason.OutOfMemory, place, inner: cause),
                scheduling_status.timed_out => Fault.Of(MetalReason.Stalled, place, inner: cause),
                scheduling_status.interrupted => Fault.Of(MetalReason.Interrupted, place, inner: cause),
            };
        }
    }

    internal static Option<int> Counted(uint place) => place is 0u ? None : Some((int)(place - 1u));
}
