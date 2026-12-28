using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
using Rasm.ClangSharp;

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

    private protected delegate mesh_status Listing<T>(T* rows, nuint capacity, nuint* count) where T : unmanaged;

    private protected static Fin<ReadOnlyMemory<T>> Listed<T>(Listing<T> call, object subject) where T : unmanaged {
        nuint count = 0;
        return Checked(call(null, 0, &count), subject).Bind(_ => Filled((int)count));

        Fin<ReadOnlyMemory<T>> Filled(int found) {
            T[] rows = Rows<T>(found);
            nuint written = 0;
            return Checked(call(First(rows), (nuint)found, &written), subject).Map(_ => (ReadOnlyMemory<T>)rows);
        }
    }

    private protected static Error Absent(Error error)
        => error.HasException<DllNotFoundException>() ? Fault.Of(MeshReason.Missing, typeof(NativeMethods), inner: error) : error;

    private protected static T Watched<T>(CancellationToken token, Option<IProgress<double>> progress, NativeCall.Watching<T> call)
        => NativeCall.Watched(token, progress.ValueUnsafe(), call);
}
