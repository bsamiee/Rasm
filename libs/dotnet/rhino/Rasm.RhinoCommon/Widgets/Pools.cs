using System.Numerics;
using System.Runtime.InteropServices;
using SuperLinq;

namespace Rasm.RhinoCommon.Widgets;

// --- [SERVICES] ------------------------------------------------------------------------

internal abstract class Pool(rasm_rhino_display_pool kind) {
    public rasm_rhino_display_pool Kind { get; } = kind;

    public abstract rasm_rhino_span Native { get; }

    public abstract void Clear();

    public abstract bool Same(Pool other);

    public static bool Equal<T>(in T left, in T right) where T : unmanaged
        => MemoryMarshal.AsBytes(new ReadOnlySpan<T>(in left)).SequenceEqual(MemoryMarshal.AsBytes(new ReadOnlySpan<T>(in right)));
}

internal sealed class Pool<T>(rasm_rhino_display_pool kind) : Pool(kind) where T : unmanaged {

    // --- [STORAGE]

    private T[] _rows = [];
    private int _count;

    public ReadOnlySpan<T> Rows => _rows.AsSpan(0, _count);

    public ReadOnlyMemory<T> Held => _rows.AsMemory(0, _count);

    public override unsafe rasm_rhino_span Native => new() { data = _count is 0 ? null : (void*)Marshal.UnsafeAddrOfPinnedArrayElement(_rows, 0), count = (nuint)_count };

    private Span<T> Free(int count) {
        _rows = checked(_count + count) <= _rows.Length ? _rows : Grown(_count + count);
        return _rows.AsSpan(_count, count);
    }

    private T[] Grown(int needed) {
        T[] grown = GC.AllocateUninitializedArray<T>((int)BitOperations.RoundUpToPowerOf2((uint)needed), pinned: true);
        Rows.CopyTo(grown);
        return grown;
    }

    public override void Clear() => _count = 0;

    public override bool Same(Pool other) => other is Pool<T> held && MemoryMarshal.AsBytes(Rows).SequenceEqual(MemoryMarshal.AsBytes(held.Rows));

    // --- [ROWS]

    public uint Add(T row) {
        MemoryMarshal.GetReference(Free(1)) = row;
        return (uint)_count++;
    }

    public rasm_rhino_range Add(ReadOnlySpan<T> added) {
        added.CopyTo(Free(added.Length));
        _count += added.Length;
        return new() { first = (uint)(_count - added.Length), count = (uint)added.Length };
    }

    public rasm_rhino_range Rewritten(ReadOnlySpan<T> rows) {
        Clear();
        return Add(rows);
    }

    public rasm_rhino_range Add<TSource>(Seq<TSource> sources, Func<TSource, T> row) => Each(sources, source => Add(row(source)));

    public rasm_rhino_range Each<TSource>(Seq<TSource> sources, Action<TSource> add) {
        uint first = (uint)_count;
        sources.AsEnumerable().ForEach(add);
        return new() { first = first, count = (uint)_count - first };
    }

    public void Add<TState>(int count, Action<TState, Span<T>> write, TState state) {
        Span<T> target = Free(count);
        target.Clear();
        write(state, target);
        _count += count;
    }

    public void Reserve(int count) => Add(count, static (_, _) => { }, unit);
}
