using System.Collections.Generic;
using Metal;
using ObjCRuntime;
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

internal sealed record PlannedOperation(nint Planner, Func<PinnedMemory, nint> Record, PixelExtent Size, Seq<PlannedResource> Resources) {
    internal ulong Wanted { get; init; }
    internal Option<GraphicsStream> Stream { get; init; }
    internal Option<GraphicsShaders> Shaders { get; init; }
}

internal sealed unsafe class PlannedCall(Seq<PlannedOperation> operations) : IDisposable {
    private readonly PinnedMemory _pins = new();
    private readonly List<MetalHandle> _held = [];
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
            shaders = (graphics_shaders*)Held(operation.Shaders),
            request = new scheduling_request {
                width = (uint)operation.Size.Width, height = (uint)operation.Size.Height, wanted = operation.Wanted,
                held = operation.Resources.Filter(static resource => resource.Filled).Fold(0UL, static (held, resource) => held | resource.Bit),
            },
            resources = _pins.Of<graphics_resource>(roles), resource_count = (nuint)roles.Length,
            stream = (graphics_stream*)Held(operation.Stream),
        };
    }

    private nint Held<T>(Option<T> part) where T : MetalHandle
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
