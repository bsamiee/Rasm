using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace Rasm.Geometry.Meshes;

// --- [TYPES] ---------------------------------------------------------------------------

public abstract unsafe class MeshHandle : SafeHandleZeroOrMinusOneIsInvalid {
    private protected MeshHandle(nint value) : base(ownsHandle: true) => SetHandle(value);

    private protected abstract void Destroy(nint value);

    protected sealed override bool ReleaseHandle() => Try.lift(() => Destroy(handle)).Run().IsSucc;

    internal nint Acquired() {
        bool held = false;
        DangerousAddRef(ref held);
        return handle;
    }

    internal T Retained<T>(Func<nint, T> use) {
        nint held = Acquired();
        try {
            return use(held);
        } finally {
            DangerousRelease();
        }
    }

    // --- [CALLS]

    private protected static T[] Rows<T>(int count) where T : unmanaged => GC.AllocateUninitializedArray<T>(count, pinned: true);

    private protected static T* First<T>(T[] pinned) where T : unmanaged => (T*)Marshal.UnsafeAddrOfPinnedArrayElement(pinned, 0);

    private protected static Fin<Unit> Checked(mesh_status status, object subject, Option<int> index = default)
        => status switch {
            mesh_status.done => unit,
            mesh_status.cancelled => Errors.Cancelled,
            mesh_status.invalid => Fault.Of(MeshReason.Invalid, subject, index),
            mesh_status.missing => Fault.Of(MeshReason.Missing, subject),
            mesh_status.out_of_memory => Fault.Of(MeshReason.OutOfMemory, subject),
            mesh_status.failed => Fault.Of(MeshReason.Failed, subject),
        };

    private protected static Error Absent(Error error)
        => error.HasException<DllNotFoundException>() ? Fault.Of(MeshReason.Missing, typeof(NativeMethods), inner: error) : error;

    private protected static T Cancelable<T>(CancellationToken token, Func<mesh_cancellation, T> call) {
        using GCHandle<object> held = new(token);
        return call(new() { context = (void*)GCHandle<object>.ToIntPtr(held), requested = &Requested });
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static bool Requested(void* context) => GCHandle<object>.FromIntPtr((nint)context).Target is CancellationToken { IsCancellationRequested: true };
}
