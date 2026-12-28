using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;

namespace Rasm.Geometry.Meshes;

// --- [TYPES] ---------------------------------------------------------------------------

public abstract unsafe class MeshHandle : SafeHandleZeroOrMinusOneIsInvalid {
    private protected delegate T Watching<T>(uint* cancelled, double* share);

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

    private protected static T Watched<T>(CancellationToken token, Option<IProgress<double>> progress, Watching<T> call) {
        uint[] stopped = Rows<uint>(1);
        double[] share = Rows<double>(1);
        (stopped[0], share[0]) = (token.IsCancellationRequested ? 1u : 0u, 0d);
        using CancellationTokenRegistration registration = token.UnsafeRegister(static state => Volatile.Write(ref ((uint[])state!)[0], 1u), stopped);
        using Timer reporting = new(_ => progress.Iter(watcher => watcher.Report(Volatile.Read(ref share[0]))), null,
            progress.IsSome ? TimeSpan.FromMilliseconds(100) : Timeout.InfiniteTimeSpan, TimeSpan.FromMilliseconds(100));
        return call(First(stopped), First(share));
    }
}
