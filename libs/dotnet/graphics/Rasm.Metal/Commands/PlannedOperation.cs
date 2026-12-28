using System.Collections.Generic;
using System.ComponentModel;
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

namespace Rasm.Metal.Commands;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("What stands in a role of a plan: a picture, rows or a volume of the graph, or what a pass already holds. None leaves the role empty")]
internal readonly union PlannedSource(Option<Picture>, Picture, KernelResource, Option<MPSImage>, MPSImage, Option<IMTLTexture>, IMTLResource);

internal sealed record PlannedResource(uint Role, Option<IMTLResource> Object, bool Filled) {
    internal ulong Offset { get; init; }
    internal ulong Version { get; init; }
    internal uint Passed { get; init; }
    internal scheduling_format Format { get; init; }

    internal ulong Bit => 1UL << (int)Role;
}

internal sealed record PlannedWindow(Option<int> Across, Option<int> Down, int Step, [property: Description("Pictures of a stream that decide one, as scheduling_plan counts them")] uint Earlier,
    [property: Description("Pairs a picture hands on as it got them")] ulong Carried, [property: Description("Size of the picture it was asked for")] Option<PixelExtent> Size);

internal sealed record PlannedOperation(nint Planner, Func<PinnedMemory, nint> Record, PixelExtent Size, Seq<PlannedResource> Resources) {
    internal ulong Wanted { get; init; }

    [Description("Pairs that hold the state of the frame before")]
    internal ulong Kept { get; init; }

    internal Seq<IMTLResource> Reached { get; init; }
    internal Option<GraphicsStream> Stream { get; init; }
    internal Option<GraphicsShaders> Shaders { get; init; }

    [Description("A plan with the roles its caller would fill, to ask how far it reads around a pixel and how large it makes what is wanted")]
    internal static unsafe PlannedOperation Asked<T, TRole>(string planner, Func<PinnedMemory, T> record, PixelExtent size, TRole wanted, params Seq<TRole> filled)
        where T : unmanaged where TRole : unmanaged
        => new(BundledNativeLibrary.Export(planner), pins => (nint)pins.Of<T>(new[] { record(pins) }), size, filled.Map(static role => new PlannedResource(Unsafe.BitCast<TRole, uint>(role), None, Filled: true)).Strict()) {
            Wanted = 1UL << (int)Unsafe.BitCast<TRole, uint>(wanted),
        };

    [Description("The same with no version stated, for a call that runs before the commands that fill what it reads")]
    internal PlannedOperation Undated => this with { Resources = Resources.Map(static resource => resource with { Version = 0UL }).Strict() };

    internal scheduling_request Request
        => new() {
            width = (uint)Size.Width, height = (uint)Size.Height, wanted = Wanted, kept = Kept,
            held = Resources.Filter(static resource => resource.Filled).Fold(0UL, static (held, resource) => held | resource.Bit),
        };

    internal unsafe Fin<PlannedWindow> Window() {
        delegate* unmanaged[Cdecl]<void*, scheduling_request*, void*, nuint, scheduling_refusal*, nuint> plan
            = (delegate* unmanaged[Cdecl]<void*, scheduling_request*, void*, nuint, scheduling_refusal*, nuint>)Planner;
        using PinnedMemory pins = new();
        void* record = (void*)Record(pins);
        scheduling_request request = Request;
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

    [Description("Size of the picture in the role it is asked for")]
    internal Fin<PixelExtent> Made => Window().Bind(window => window.Size.ToFin(Fault.Of(MetalReason.Missing, Wanted)));

    [Description("How far the operation reads around a pixel, refused where the whole picture decides")]
    internal Fin<EffectReach> Reach(Type subject)
        => Window().Bind(window => (window.Across, window.Down).Apply((across, down) => new EffectReach(int.Max(across, down), window.Step)).As()
            .ToFin(Fault.Of(ImagingReason.Unsupported, subject)));

    private unsafe PlannedWindow Stated(scheduling_plan* plan)
        => new(SchedulingOutcome.Counted(plan->reach[0]), SchedulingOutcome.Counted(plan->reach[1]), (int)plan->step, plan->earlier, plan->carried,
            toSeq(new ReadOnlySpan<scheduling_resource>(plan->resources, (int)plan->resource_count).ToArray())
                .Find(resource => resource.source is scheduling_source.caller && Wanted == 1UL << (int)resource.role)
                .Bind(static resource => PixelExtent.Validated((int)resource.extent[0], (int)resource.extent[1]).ToOption()));

    internal static unsafe Fault<MetalReason> Refused(scheduling_refusal refusal)
        => Optional(Marshal.PtrToStringUTF8((nint)refusal.control)).Match(
            Some: control => Fault.Of(MetalReason.Invalid, new RefusedPlace(control) {
                Row = SchedulingOutcome.Counted(refusal.row), Limits = Some((refusal.value, refusal.least, refusal.most)),
            }),
            None: static () => Fault.Of(MetalReason.OutOfMemory, nameof(scheduling_plan)));
}

internal sealed unsafe class PlannedCall(Seq<PlannedOperation> operations) : IDisposable {
    private readonly PinnedMemory _pins = new();
    private readonly List<NativeResource> _held = [];
    private readonly graphics_resource[][] _roles =
        [.. operations.Map(static operation => new graphics_resource[operation.Resources.Map(static resource => (int)resource.Role + 1).Max(0)])];

    internal nuint Count => (nuint)operations.Count;

    internal graphics_operation* Stated() => _pins.Of<graphics_operation>(operations.Map(Stated).ToArray());

    private graphics_operation Stated(PlannedOperation operation, int index) {
        graphics_resource[] roles = _roles[index];
        ignore(operation.Resources.Iter(resource => roles[resource.Role] = new graphics_resource {
            @object = (void*)resource.Object.Map(static held => (nint)held.Handle).IfNone(0),
            offset = resource.Offset, version = resource.Version, passed = resource.Passed, format = resource.Format,
        }));
        return new graphics_operation {
            planner = (delegate* unmanaged[Cdecl]<void*, scheduling_request*, void*, nuint, scheduling_refusal*, nuint>)operation.Planner,
            record = (void*)operation.Record(_pins),
            shaders = (graphics_shaders*)Held(operation.Shaders.Map(static shaders => shaders.Native)),
            request = operation.Request,
            resources = _pins.Of<graphics_resource>(roles), resource_count = (nuint)roles.Length,
            reached = (void**)_pins.Of<nint>(operation.Reached.Map(static held => (nint)held.Handle).ToArray()), reached_count = (nuint)operation.Reached.Count,
            stream = (graphics_stream*)Held(operation.Stream.Map(static stream => stream.Native)),
        };
    }

    private nint Held(Option<NativeResource> part)
        => part.Map(handle => {
            bool added = false;
            handle.DangerousAddRef(ref added);
            _held.Add(handle);
            return handle.DangerousGetHandle();
        }).IfNone(0);

    internal HashMap<(int Operation, uint Role), IMTLResource> Made()
        => toHashMap(operations.Map((operation, index) => operation.Resources
            .Filter(resource => resource is { Object.IsNone: true, Passed: 0 } && (operation.Wanted & resource.Bit) is not 0)
            .Choose(resource => Optional(Runtime.GetINativeObject<IMTLResource>((nint)_roles[index][resource.Role].@object, owns: true))
                .Map(made => ((index, resource.Role), made)))).Flatten());

    public void Dispose() {
        _held.ForEach(static handle => handle.DangerousRelease());
        _pins.Dispose();
        GC.KeepAlive(operations);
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
