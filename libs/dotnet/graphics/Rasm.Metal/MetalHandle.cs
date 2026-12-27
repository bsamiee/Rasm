using System.Buffers;
using System.Collections.Generic;
using System.Resources;
using System.Text;
using Microsoft.Win32.SafeHandles;

namespace Rasm.Metal;

// --- [TYPES] ---------------------------------------------------------------------------

public abstract class MetalHandle : SafeHandleZeroOrMinusOneIsInvalid {
    private readonly MetalHandle? _owner;

    protected MetalHandle(nint value, MetalHandle? owner = null) : base(ownsHandle: true) {
        SetHandle(value);
        bool held = false;
        (base.IsInvalid ? null : owner)?.DangerousAddRef(ref held);
        _owner = held ? owner : null;
    }

    public TResult Retained<TResult>(Func<TResult> action) {
        bool held = false;
        DangerousAddRef(ref held);
        try {
            return action();
        } finally {
            DangerousRelease();
        }
    }

    protected abstract void Destroy(nint value);

    protected sealed override bool ReleaseHandle()
        => Try.lift(() => {
            try {
                Destroy(handle);
            } finally {
                _owner?.DangerousRelease();
            }
        }).Run().IsSucc;

    protected static UnmanagedMemoryStream Embedded<TLibrary>() where TLibrary : MetalHandle {
        string name = $"{typeof(TLibrary).Assembly.GetName().Name}.metallib";
        return typeof(TLibrary).Assembly.GetManifestResourceStream(name) switch {
            UnmanagedMemoryStream shaders => shaders,
            _ => throw new MissingManifestResourceException(name),
        };
    }
}

public sealed unsafe class PinnedMemory : IDisposable {
    private readonly List<MemoryHandle> _held = [];

    public T* Of<T>(ReadOnlyMemory<T> values) where T : unmanaged {
        MemoryHandle pin = values.Pin();
        _held.Add(pin);
        return (T*)pin.Pointer;
    }

    public sbyte* Text(string text) {
        byte[] bytes = new byte[Encoding.UTF8.GetByteCount(text) + 1];
        _ = Encoding.UTF8.GetBytes(text, bytes);
        return (sbyte*)Of<byte>(bytes);
    }

    public void Dispose() {
        _held.ForEach(static pin => pin.Dispose());
        _held.Clear();
    }
}
