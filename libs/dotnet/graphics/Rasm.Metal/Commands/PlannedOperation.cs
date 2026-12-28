using System.Collections.Generic;
using System.ComponentModel;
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

[Description("What stands in a role of a plan: a picture, rows or a volume of the graph, pictures copied for it, or what a pass already holds. None leaves the role empty")]
internal readonly union PlannedSource(Option<Picture>, Picture, KernelResource, PictureCopies, MPSImage, Option<IMTLTexture>, BufferRange, IMTLResource) {
    internal static PlannedSource Of<T>(Option<T> resource) where T : KernelResource => resource.Map(static held => new PlannedSource((KernelResource)held)).IfNone(new PlannedSource(Option<Picture>.None));
}

[Description("Copies of pictures of one size, as a plan reads them. An empty list leaves the role empty")]
internal sealed record PictureCopies(Seq<Picture> Pictures) {
    [Description("Layers of one array, also where there is one picture")] internal bool Layered { get; init; }
    [Description("Each with its smaller copies")] internal bool Mipmapped { get; init; }
    [Description("Alone the layer of this number, of a picture that has several")] internal Option<int> Layer { get; init; }
    internal MTLPixelFormat Format { get; init; } = MTLPixelFormat.RGBA16Float;

    [Description("One picture with its smaller copies. One that has them stays as it is")]
    internal static PictureCopies WithMipmaps(Option<Picture> picture) => new(picture.ToSeq()) { Mipmapped = true };
}

[Description("A resource a plan reads or fills. The library makes one that is asked for and has none")]
internal sealed record PlannedResource(uint Role, Option<IMTLResource> Object, bool Filled) {
    internal ulong Offset { get; init; }
    internal ulong Version { get; init; }

    internal ulong Bit => 1UL << (int)Role;
}

internal sealed record PlannedWindow(Option<int> Across, Option<int> Down, int Step, [property: Description("Pictures of a stream that decide one, as scheduling_plan counts them")] uint Earlier,
    [property: Description("Pairs a picture hands on as it got them")] ulong Carried, [property: Description("Size of the picture it was asked for")] Option<PixelExtent> Size, [property: Description("Length of the buffer it was asked for")] ulong Bytes);

[Description("An operation of the native library: its plan, its record, the roles it writes and what stands in the roles it reads. Stated once, it draws, runs for a caller, and says how far it reads and how large its result is")]
internal sealed record PlannedOperation(object Name, nint Planner, Func<PinnedMemory, nint> Record, Seq<uint> Written, Seq<(uint Role, PlannedSource Source)> Read) {
    [Description("Size of the work, where it is not that of the picture it is drawn over or into")] internal Option<PixelExtent> Size { get; init; }
    [Description("Whether its plan decides how large the result is")] internal bool Resizes { get; init; }
    [Description("Names what goes on from the frame before")] internal Option<object> Kept { get; init; }
    [Description("Roles left out where it is asked how far it reads, as what stands there is read at each pixel alone or is no part of the picture")] internal Seq<uint> Beside { get; private init; }
    [Description("Roles of what the library prepares once, which count as filled where it is asked")] internal Seq<uint> Prepared { get; private init; }
    [Description("What the record or the rows it reads name by address or handle alone, as the buffers of a mesh")] internal Seq<PlannedSource> Reached { get; init; }
    [Description("Library whose shaders the plan names")] internal Assembly Library { get; init; } = typeof(PlannedOperation).Assembly;

    internal static unsafe PlannedOperation Of<T, TRole>(string planner, Func<PinnedMemory, T> record, Seq<TRole> written, Seq<(TRole Role, PlannedSource Source)> read = default)
        where T : unmanaged where TRole : unmanaged, Enum
        => new(planner, BundledNativeLibrary.Export(planner), pins => (nint)pins.Of<T>(new[] { record(pins) }), written.Map(Number).Strict(), read.Map(static row => (Number(row.Role), row.Source)).Strict());

    internal static PlannedOperation Of<T, TRole>(string planner, Func<PinnedMemory, T> record, TRole written, Seq<(TRole Role, PlannedSource Source)> read = default)
        where T : unmanaged where TRole : unmanaged, Enum => Of(planner, record, Seq(written), read);

    internal static PlannedOperation Of<T, TRole>(string planner, T record, TRole written, Seq<(TRole Role, PlannedSource Source)> read = default)
        where T : unmanaged where TRole : unmanaged, Enum => Of(planner, _ => record, Seq(written), read);

    internal static uint Number<TRole>(TRole role) where TRole : unmanaged, Enum => Unsafe.BitCast<TRole, uint>(role);

    [Description("The operation as one that goes on from the frame before, told from others of its kind by its layer")]
    internal PlannedOperation Following(bool follows, object? layer = null) => this with { Kept = follows ? Some(layer ?? (Name, Written)) : None };

    internal PlannedOperation Asking<TRole>(Seq<TRole> beside = default, Seq<TRole> prepared = default) where TRole : unmanaged, Enum
        => this with { Beside = beside.Map(Number).Strict(), Prepared = prepared.Map(Number).Strict() };

    // --- [RUNS]

    [Description("The operation as a run of the graph. A version names what its record holds, so what it makes is kept for reuse")]
    internal KernelRun Run(PixelExtent extent, Option<UInt128> version, params Seq<KernelOutput> outputs)
        => new(new KernelPlan(Library, Planner, extent, () => {
            PinnedMemory pins = new();
            return (Record(pins), pins);
        }) {
            Reads = Read.Choose(static row => Resource(row.Source).Map(resource => (row.Role, resource))).Strict(), Reached = Reached.Choose(Resource).Strict(), Writes = Written, Version = version, Kept = Kept,
            Mipmapped = Read.Filter(static row => row.Source is PictureCopies { Mipmapped: true }).Map(static row => row.Role).Strict(),
        }, outputs);

    private static Option<KernelResource> Resource(PlannedSource source)
        => source switch {
            Option<Picture> picture => picture.Map(static held => (KernelResource)held),
            Picture picture => picture,
            KernelResource resource => resource,
            PictureCopies { Pictures: [var only], Layer.IsNone: true } => only,
            PictureCopies or MPSImage or Option<IMTLTexture> or BufferRange or IMTLResource => None,
        };

    // --- [QUESTIONS]

    [Description("How far the operation reads around a pixel of a picture this large, refused where all of it decides")]
    internal Fin<EffectReach> Reach(PixelExtent whole, Type subject)
        => Asked(Size.IfNone(whole)).Bind(window => (window.Across, window.Down).Apply((across, down) => new EffectReach(int.Max(across, down), window.Step)).As()
            .ToFin(Fault.Of(ImagingReason.Unsupported, subject)));

    [Description("Size of its result over a picture this large")]
    internal Fin<PixelExtent> Made(PixelExtent whole) => Resizes ? Asked(Size.IfNone(whole)).Bind(window => window.Size.ToFin(Fault.Of(MetalReason.Missing, Written))) : whole;

    internal static scheduling_request Request(PixelExtent size, Seq<PlannedResource> resources)
        => resources.Fold(new scheduling_request { width = (uint)size.Width, height = (uint)size.Height }, static (held, resource) => resource.Filled
            ? held with { held = held.held | resource.Bit } : held with { wanted = held.wanted | resource.Bit });

    [Description("What the plan answers for a size, with the pairs a stream holds")]
    internal unsafe Fin<PlannedWindow> Asked(PixelExtent size, ulong kept = 0UL) {
        delegate* unmanaged[Cdecl]<void*, scheduling_request*, void*, nuint, scheduling_refusal*, nuint> plan
            = (delegate* unmanaged[Cdecl]<void*, scheduling_request*, void*, nuint, scheduling_refusal*, nuint>)Planner;
        using PinnedMemory pins = new();
        void* record = (void*)Record(pins);
        Seq<uint> filled = Read.Filter(row => row.Source is not (Option<Picture> { IsNone: true } or Option<IMTLTexture> { IsNone: true } or PictureCopies { Pictures.IsEmpty: true }) && !Beside.Exists(role => role == row.Role)).Map(static row => row.Role) + Prepared;
        scheduling_request request = Request(size, filled.Map(static role => new PlannedResource(role, None, Filled: true)) + Written.Map(static role => new PlannedResource(role, None, Filled: false))) with { kept = kept };
        scheduling_refusal refusal = default;
        nuint bytes = plan(record, &request, null, 0, &refusal);
        void* storage = NativeMemory.AlignedAlloc(bytes, alignment: 16);
        try {
            return bytes is not 0 && plan(record, &request, storage, bytes, &refusal) is not 0
                ? Stated((scheduling_plan*)storage)
                : Refused(refusal);
        } finally {
            NativeMemory.AlignedFree(storage);
        }
    }

    private unsafe PlannedWindow Stated(scheduling_plan* plan) {
        Option<scheduling_resource> written = toSeq(new ReadOnlySpan<scheduling_resource>(plan->resources, (int)plan->resource_count).ToArray())
            .Find(resource => resource.source is scheduling_source.caller && Written.Exists(role => role == resource.role));
        return new(SchedulingOutcome.Counted(plan->reach[0]), SchedulingOutcome.Counted(plan->reach[1]), (int)plan->step, plan->earlier, plan->carried,
            written.Bind(static resource => PixelExtent.Validated((int)resource.extent[0], (int)resource.extent[1]).ToOption()), written.Map(static resource => resource.bytes).IfNone(0UL));
    }

    internal static unsafe Fault<MetalReason> Refused(scheduling_refusal refusal)
        => Optional(Marshal.PtrToStringUTF8((nint)refusal.control)).Match(
            Some: control => Fault.Of(MetalReason.Invalid, new RefusedPlace(control) {
                Row = SchedulingOutcome.Counted(refusal.row), Limits = Some((refusal.value, refusal.least, refusal.most)),
            }),
            None: static () => Fault.Of(MetalReason.OutOfMemory, nameof(scheduling_plan)));
}

internal sealed unsafe class PlannedCall(PlannedOperation operation, PixelExtent size, Seq<PlannedResource> resources) : IDisposable {
    private readonly PinnedMemory _pins = new();
    private readonly List<NativeResource> _held = [];
    private readonly graphics_resource[] _roles = new graphics_resource[resources.Map(static resource => (int)resource.Role + 1).Max(0)];

    internal Seq<IMTLResource> Reached { get; init; }
    internal Option<GraphicsStream> Stream { get; init; }
    internal Option<GraphicsShaders> Shaders { get; init; }

    [Description("The call, told no version where it runs ahead of the commands that fill what it reads")]
    internal graphics_operation* Stated(bool dated = true) {
        ignore(resources.Iter(resource => _roles[resource.Role] = new graphics_resource {
            @object = (void*)resource.Object.Map(static held => (nint)held.Handle).IfNone(0), offset = resource.Offset, version = dated ? resource.Version : 0UL,
        }));
        return _pins.Of<graphics_operation>(new[] {
            new graphics_operation {
                planner = (delegate* unmanaged[Cdecl]<void*, scheduling_request*, void*, nuint, scheduling_refusal*, nuint>)operation.Planner,
                record = (void*)operation.Record(_pins),
                shaders = (graphics_shaders*)Held(Shaders.Map(static shaders => shaders.Native)),
                request = PlannedOperation.Request(size, resources),
                resources = _pins.Of<graphics_resource>(_roles), resource_count = (nuint)_roles.Length,
                reached = (void**)_pins.Of<nint>(Reached.Map(static held => (nint)held.Handle).ToArray()), reached_count = (nuint)Reached.Count,
                stream = (graphics_stream*)Held(Stream.Map(static stream => stream.Native)),
            },
        });
    }

    private nint Held(Option<NativeResource> part)
        => part.Map(handle => {
            bool added = false;
            handle.DangerousAddRef(ref added);
            _held.Add(handle);
            return handle.DangerousGetHandle();
        }).IfNone(0);

    [Description("What the library made for the roles its caller left empty")]
    internal HashMap<uint, IMTLResource> Made()
        => toHashMap(resources.Filter(static resource => resource is { Object.IsNone: true, Filled: false })
            .Choose(resource => Optional(Runtime.GetINativeObject<IMTLResource>((nint)_roles[resource.Role].@object, owns: true)).Map(made => (resource.Role, made))));

    public void Dispose() {
        _held.ForEach(static handle => handle.DangerousRelease());
        _pins.Dispose();
        GC.KeepAlive(resources);
    }
}

[Description("What a native library refused, with its place in the call")]
public sealed record RefusedPlace(object Subject) {
    [Description("Operation of the call, counted from 0")]
    public Option<int> Operation { get; init; }

    [Description("Value of the role in the enumeration of that operation")]
    public Option<int> Role { get; init; }

    [Description("Row of the array the refused control lies in, counted from 0")]
    public Option<int> Row { get; init; }

    public Option<(double Value, double Least, double Most)> Limits { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class PlannedResults {
    extension(IMTLResource made) {
        [Description("A resource by its kind, as one the library made comes back as any")]
        internal Option<T> As<T>() where T : class, IMTLResource => Optional(made as T ?? Runtime.GetINativeObject<T>(made.Handle, owns: false));
    }
}

internal static unsafe class PinnedOptions {
    extension(PinnedMemory pins) {
        [Description("A record that can be left out, null without it")]
        internal T* Of<T>(Option<T> record) where T : unmanaged => pins.Of(record.Map(static held => (ReadOnlyMemory<T>)new[] { held }).IfNone(default(ReadOnlyMemory<T>)));
    }
}

public static unsafe class SchedulingOutcome {
    extension(scheduling_status status) {
        [Description("Result of a native call. Its error is released here, and the control it refused stands in for the subject")]
        public Fin<Unit> Answered(void* error, object subject) {
            graphics_fault fault = error is null ? default : NativeMethods.graphics_error_read(error);
            using NSError? told = Runtime.GetNSObject<NSError>((nint)error, owns: true);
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
