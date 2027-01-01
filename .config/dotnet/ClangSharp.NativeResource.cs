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
        _owner = IsInvalid ? null : owner?.Counted();
    }

    internal NativeResource Counted() {
        bool held = false;
        DangerousAddRef(ref held);
        return this;
    }

    internal T Retained<T>(Func<nint, T> use) {
        NativeResource held = Counted();
        try {
            return use(held.handle);
        } finally {
            held.DangerousRelease();
        }
    }

    internal void Follow(NativeResource? owner)
        => Retained(_ => Interlocked.Exchange(ref _owner, owner?.Counted()))?.DangerousRelease();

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

    internal T* Of<T>(T? value) where T : unmanaged => value is { } held ? Of<T>(new[] { held }) : null;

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
        (uint Cancelled, double Share)[] signal = [default];
        using CancellationTokenRegistration registration = cancellation.UnsafeRegister(_ => Volatile.Write(ref signal[0].Cancelled, 1U), state: null);
        using Timer? reports = progress is null ? null : new(_ => Volatile.Read(ref progress)?.Report(Volatile.Read(ref signal[0].Share)), state: null, s_reports, s_reports);
        try {
            fixed ((uint Cancelled, double Share)* state = signal)
                return call(&state->Cancelled, &state->Share);
        } finally {
            Volatile.Write(ref progress, null);
        }
    }

    internal static UnmanagedMemoryStream Shaders(Assembly assembly, string? resource = null) {
        string name = $"{resource ?? assembly.GetName().Name}.metallib";
        return assembly.GetManifestResourceStream(name) as UnmanagedMemoryStream ?? throw new MissingManifestResourceException(name);
    }
}
