using System.Buffers;
using System.Collections.Generic;
using System.Reflection;
using System.Resources;
using System.Text;
using Microsoft.Win32.SafeHandles;

namespace Rasm.ClangSharp;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class NativeResource : SafeHandleZeroOrMinusOneIsInvalid {
    private readonly Action<nint> _destroy;
    private NativeResource? _owner;

    internal NativeResource(nint address, Action<nint> destroy, NativeResource? owner = null) : base(ownsHandle: true) {
        _destroy = destroy;
        SetHandle(address);
        Follow(IsInvalid ? null : owner);
    }

    internal T Retained<T>(Func<nint, T> use) {
        bool held = false;
        DangerousAddRef(ref held);
        try {
            return use(handle);
        } finally {
            DangerousRelease();
        }
    }

    internal void Follow(NativeResource? owner)
        => Retained(_ => {
            bool held = false;
            owner?.DangerousAddRef(ref held);
            Interlocked.Exchange(ref _owner, owner)?.DangerousRelease();
            return held;
        });

    protected override bool ReleaseHandle() {
        try {
            _destroy(handle);
            return true;
        } finally {
            Interlocked.Exchange(ref _owner, value: null)?.DangerousRelease();
        }
    }
}

internal sealed unsafe class PinnedMemory : IDisposable {
    private readonly List<MemoryHandle> _held = [];

    internal T* Of<T>(ReadOnlyMemory<T> values) where T : unmanaged {
        MemoryHandle pin = values.Pin();
        _held.Add(pin);
        return (T*)pin.Pointer;
    }

    internal sbyte* Text(string text) {
        byte[] bytes = new byte[Encoding.UTF8.GetByteCount(text) + 1];
        _ = Encoding.UTF8.GetBytes(text, bytes);
        return (sbyte*)Of<byte>(bytes);
    }

    public void Dispose() {
        _held.ForEach(static pin => pin.Dispose());
        _held.Clear();
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static unsafe class NativeCall {
    internal delegate T Watching<T>(uint* cancelled, double* share);

    private static readonly TimeSpan s_reports = TimeSpan.FromMilliseconds(100);

    internal static T Watched<T>(IProgress<double>? progress, Watching<T> call, CancellationToken cancellation) {
        uint[] cancelled = GC.AllocateArray<uint>(1, pinned: true);
        double[] share = GC.AllocateArray<double>(1, pinned: true);
        using CancellationTokenRegistration registration = cancellation.UnsafeRegister(static state => Volatile.Write(ref ((uint[])state!)[0], 1U), cancelled);
        using Timer reports = new(_ => progress?.Report(Volatile.Read(ref share[0])), state: null, progress is null ? Timeout.InfiniteTimeSpan : s_reports, s_reports);
        fixed (uint* stop = cancelled)
        fixed (double* done = share)
            return call(stop, done);
    }

    internal static UnmanagedMemoryStream Shaders(Assembly assembly, string? resource = null) {
        string name = $"{resource ?? assembly.GetName().Name}.metallib";
        return assembly.GetManifestResourceStream(name) as UnmanagedMemoryStream ?? throw new MissingManifestResourceException(name);
    }
}
