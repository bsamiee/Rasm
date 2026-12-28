using System.Collections.Generic;
using System.ComponentModel;
using System.IO.Hashing;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Metal;
using Rasm.ClangSharp;
using Rasm.Imaging.Color;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Storage.Digests;
using TinyEXR;

namespace Rasm.Metal.Textures;

// --- [TYPES] ---------------------------------------------------------------------------

internal readonly record struct TextureKey(Type Kind, UInt128 Digest, UInt128 Content = default) {
    internal static TextureKey Pass(UInt128 digest) => new(typeof(Node), digest);
}

internal sealed record CachedTexture(TextureLease Texture, Seq<TextureKey> Ancestors, HashMap<UInt128, UInt128> Stamps) {
    internal bool Filled { get; init; }
}

internal sealed class TextureCache(TexturePool pool, Lock gate) {
    private sealed class Entry(TextureKey key, CachedTexture made) {
        internal TextureKey Key => key;
        internal CachedTexture Made => made;
        internal int Holds { get; set; }
        internal long Bytes { get; set; }
        internal long Use { get; set; }
    }

    private static readonly ConditionalWeakTable<object, StrongBox<UInt128>> s_memo = [];

    private readonly Dictionary<TextureKey, Entry> _entries = [];
    private long _uses;
    private bool _closed;

    internal long IdleBytes => _entries.Values.Where(static entry => entry.Holds is 0).Sum(static entry => entry.Bytes);

    // --- [ENTRIES]

    internal Option<TextureLease> Found(TextureKey key) {
        lock (gate)
            return _entries.GetValueOrDefault(key) switch {
                null => None,
                { Holds: 0 } purged when !pool.Restored(purged.Made.Texture.Texture) => Removed(purged).Return(Option<TextureLease>.None),
                var entry => Held(entry),
            };
    }

    private TextureLease Held(Entry entry) {
        TextureLease texture = entry.Made.Texture;
        entry.Holds++;
        return new TextureLease(new ResourceHold<IMTLTexture>(texture.Texture, (_, _) => Returned(entry)), texture.Shape, texture.Digest);
    }

    internal Unit Settled(Seq<TextureKey> read, Seq<(TextureKey Key, CachedTexture Made)> made, HashMap<UInt128, UInt128> observed) {
        lock (gate) {
            long use = ++_uses;
            ILookup<bool, (TextureKey Key, CachedTexture Made)> fresh = made.ToLookup(entry => !_closed && !_entries.ContainsKey(entry.Key));
            fresh[false].AsIterable().Iter(static repeat => repeat.Made.Texture.Dispose());
            (read + read.Choose(key => Optional(_entries.GetValueOrDefault(key))).Bind(static entry => entry.Made.Ancestors)
                    + toSeq(fresh[true]).Bind(static entry => entry.Made.Ancestors)).Distinct()
                .Choose(key => Optional(_entries.GetValueOrDefault(key))).Iter(entry => ignore(entry.Use = use));
            LanguageExt.HashSet<(Type Kind, UInt128 Digest)> replaced = toHashSet(fresh[true].Select(static entry => (entry.Key.Kind, entry.Key.Digest)));
            LanguageExt.HashSet<TextureKey> stale = replaced.IsEmpty && observed.IsEmpty ? default : toHashSet(_entries.Values
                .Where(entry => replaced.Contains((entry.Key.Kind, entry.Key.Digest))
                    || entry.Made.Stamps.Exists((input, stamp) => observed.Find(input).Exists(current => current != stamp)))
                .Select(static entry => entry.Key));
            Seq<Entry> retired = stale.IsEmpty ? [] : toSeq(_entries.Values.Where(entry => stale.Contains(entry.Key) || entry.Made.Ancestors.Exists(stale.Contains))).Strict();
            retired.Iter(entry => Removed(entry));
            return fresh[true].AsIterable().Iter(entry => {
                Entry kept = new(entry.Key, entry.Made) { Use = use, Bytes = pool.Idled(entry.Made.Texture.Texture) };
                _entries[entry.Key] = kept;
            });
        }
    }

    private Unit Returned(Entry entry) {
        lock (gate) {
            entry.Holds--;
            return (entry.Holds, ReferenceEquals(_entries.GetValueOrDefault(entry.Key), entry)) switch {
                (0, true) => ignore(entry.Bytes = pool.Idled(entry.Made.Texture.Texture)),
                (0, false) => fun(entry.Made.Texture.Dispose)(),
                _ => unit,
            };
        }
    }

    private Unit Removed(Entry entry) => _entries.Remove(entry.Key) && entry.Holds is 0 ? fun(entry.Made.Texture.Dispose)() : unit;

    internal Unit Shed(long bytes)
        => toSeq(_entries.Values.Where(static entry => entry.Holds is 0)
                .OrderBy(static entry => entry.Use).ThenByDescending(static entry => entry.Made.Ancestors.Count))
            .FoldWhile(
                (Needed: bytes, Idle: Seq<Entry>()),
                static (state, entry) => (state.Needed - entry.Bytes, state.Idle.Add(entry)),
                static step => step.State.Needed > 0L).Idle
            .Iter(entry => {
                _ = entry.Made.Texture.Detached();
                ignore(Removed(entry));
            });

    internal Unit Close() {
        _closed = true;
        return toSeq(_entries.Values).Strict().Iter(entry => Removed(entry));
    }

    // --- [DIGESTS]

    internal static UInt128 Digest(Lut3D table)
        => Memoized(table, static held => new XxHash128().Integer(held.Size)
            .Vector(held.DomainMinimum).Vector(held.DomainMaximum).Bytes(MemoryMarshal.AsBytes(held.Data)));

    internal static UInt128 Digest(Lut1D table)
        => Memoized(table, static held => new XxHash128().Integer(held.Length).Flag(held.HalfDomain)
            .Vector(held.DomainMinimum).Vector(held.DomainMaximum).Bytes(MemoryMarshal.AsBytes(held.Data)));

    private static UInt128 Memoized<T>(T value, Func<T, XxHash128> fields) where T : class
        => s_memo.GetOrAdd(value, static (held, fields) => new StrongBox<UInt128>(fields((T)held).GetCurrentHashAsUInt128()), fields).Value;
}

[Description("Streams at rest, each after a picture its digest names, so the picture that follows goes on from there")]
internal sealed class StreamCache : IDisposable {
    private const int Kept = 4;

    private readonly Lock _gate = new();
    private Seq<(UInt128 Digest, int Number, GraphicsStream Stream)> _resting = [];
    private bool _disposed;

    [Description("Stream to go on with toward a picture, and the last number it has seen: the one that rests nearest before it, or a new one where a later start shows the same. The functions name an earlier picture as the caller has it now, and count those that decide it")]
    internal Fin<(int Number, GraphicsStream Stream)> Taken(int number, Func<int, Option<UInt128>> named, Func<int, (uint Earlier, ulong Carried)> counted) {
        Seq<(UInt128 Digest, int Number, GraphicsStream Stream)> resting;
        lock (_gate)
            resting = _resting;
        return toSeq(resting.Filter(row => row.Number < number).OrderByDescending(static row => row.Number))
            .Find(row => named(row.Number) == Some(row.Digest) && First(number, row.Number, counted) == row.Number && Removed(row.Stream)).Match(
                Some: static row => Fin.Succ((row.Number, row.Stream)),
                None: () => GraphicsStream.Create().Map(stream => (Number: First(number, held: 0, counted) - 1, Stream: stream)));
    }

    private static unsafe int First(int number, int held, Func<int, (uint Earlier, ulong Carried)> counted) {
        using GCHandle<Func<int, (uint Earlier, ulong Carried)>> context = new(counted);
        return (int)((delegate* unmanaged<ulong, ulong, delegate* unmanaged[Cdecl]<void*, ulong, ulong*, uint>, void*, ulong>)BundledNativeLibrary.Export(nameof(SchedulingTypes.scheduling_first_frame)))(
            (ulong)number, (ulong)held, &Counted, (void*)GCHandle<Func<int, (uint Earlier, ulong Carried)>>.ToIntPtr(context));
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static unsafe uint Counted(void* context, ulong frame, ulong* carried) {
        Func<int, (uint Earlier, ulong Carried)> counted = GCHandle<Func<int, (uint Earlier, ulong Carried)>>.FromIntPtr((nint)context).Target;
        (uint earlier, *carried) = Try.lift(() => counted((int)frame)).Run().IfFail(static _ => (0u, 0UL));
        return earlier;
    }

    private bool Removed(GraphicsStream stream) {
        lock (_gate) {
            int held = _resting.Count;
            _resting = _resting.Filter(row => !ReferenceEquals(row.Stream, stream)).Strict();
            return _resting.Count < held;
        }
    }

    internal Unit Rested(UInt128 digest, int number, GraphicsStream stream) {
        Seq<GraphicsStream> dropped;
        lock (_gate) {
            Seq<(UInt128 Digest, int Number, GraphicsStream Stream)> rows = (digest, number, stream).Cons(_resting);
            (_resting, dropped) = (rows.Take(_disposed ? 0 : Kept).Strict(), rows.Skip(_disposed ? 0 : Kept).Map(static row => row.Stream).Strict());
        }

        return dropped.Iter(static held => held.Dispose());
    }

    public void Dispose() {
        Seq<GraphicsStream> held;
        lock (_gate)
            (held, _resting, _disposed) = (_resting.Map(static row => row.Stream).Strict(), [], true);
        held.Iter(static stream => stream.Dispose());
    }
}
