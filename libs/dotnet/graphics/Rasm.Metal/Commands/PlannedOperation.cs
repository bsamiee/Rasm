using System.Collections.Generic;
using System.Runtime.InteropServices;
using Metal;
using ObjCRuntime;
using Rasm.ClangSharp;
using Rasm.Imaging.Pixels;

namespace Rasm.Metal.Commands;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record PlannedResource(uint Role, Option<IMTLResource> Object, bool Filled) {
    internal ulong Offset { get; init; }
    internal ulong Version { get; init; }
    internal uint Passed { get; init; }
    internal scheduling_format Format { get; init; }

    internal ulong Bit => 1UL << (int)Role;
}

internal sealed record PlannedWindow(Option<int> Across, Option<int> Down, int Step);

internal sealed record PlannedOperation(nint Planner, Func<PinnedMemory, nint> Record, PixelExtent Size, Seq<PlannedResource> Resources) {
    internal ulong Wanted { get; init; }
    internal Seq<IMTLResource> Reached { get; init; }
    internal Option<GraphicsStream> Stream { get; init; }
    internal Option<GraphicsShaders> Shaders { get; init; }

    internal scheduling_request Request
        => new() {
            width = (uint)Size.Width, height = (uint)Size.Height, wanted = Wanted,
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

    private static unsafe PlannedWindow Stated(scheduling_plan* plan)
        => new(SchedulingOutcome.Counted(plan->reach[0]), SchedulingOutcome.Counted(plan->reach[1]), (int)plan->step);

    private static unsafe Fault<MetalReason> Refused(scheduling_refusal refusal)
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
