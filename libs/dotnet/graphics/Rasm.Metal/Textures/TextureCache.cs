using System.Collections.Generic;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Metal;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;

namespace Rasm.Metal.Textures;

// --- [TYPES] ---------------------------------------------------------------------------

internal readonly record struct TextureKey(Type Kind, UInt128 Digest, UInt128 Content = default) {
    internal static TextureKey Pass(UInt128 digest) => new(typeof(Node), digest);
}

internal sealed record CachedTexture(TextureLease Texture, Seq<TextureKey> Ancestors, HashMap<UInt128, UInt128> Stamps) {
    internal bool Filled { get; init; }
}

internal sealed class TextureCache(TexturePool pool, Lock gate) {
    private sealed class Entry(TextureKey key, CachedTexture made, long use, long bytes) {
        internal int Holds { get; private set; }
        internal long Bytes { get; private set; } = bytes;
        internal long Use { get; private set; } = use;

        internal TextureKey Key => key;
        internal CachedTexture Made => made;

        internal void Used(long turn) => Use = turn;

        internal TextureLease Borrowed(TextureCache cache) {
            Holds++;
            return new(new ResourceHold<IMTLTexture>(made.Texture.Texture, (_, _) => cache.Returned(this)), made.Texture.Shape, made.Texture.Digest);
        }

        internal Unit Returned(TexturePool pool, bool current)
            => (--Holds, current) switch {
                (0, true) => ignore(Bytes = pool.Idled(made.Texture.Texture)),
                (0, false) => fun(made.Texture.Dispose)(),
                _ => unit,
            };
    }

    private readonly Dictionary<TextureKey, Entry> _entries = [];
    private long _uses;
    private bool _closed;

    internal long IdleBytes => _entries.Values.Where(static entry => entry.Holds is 0).Sum(static entry => entry.Bytes);

    internal Option<TextureLease> Found(TextureKey key) {
        lock (gate)
            return _entries.GetValueOrDefault(key) switch {
                null => None,
                { Holds: 0 } purged when !pool.Restored(purged.Made.Texture.Texture) => Removed(purged).Return(Option<TextureLease>.None),
                var entry => entry.Borrowed(this),
            };
    }

    internal Unit Settled(Seq<TextureKey> read, Seq<(TextureKey Key, CachedTexture Made)> made, HashMap<UInt128, UInt128> observed) {
        lock (gate) {
            long use = ++_uses;
            ILookup<bool, (TextureKey Key, CachedTexture Made)> fresh = made.ToLookup(entry => !_closed && !_entries.ContainsKey(entry.Key));
            fresh[false].AsIterable().Iter(static repeat => repeat.Made.Texture.Dispose());
            (read + read.Choose(key => Optional(_entries.GetValueOrDefault(key))).Bind(static entry => entry.Made.Ancestors)
                    + toSeq(fresh[true]).Bind(static entry => entry.Made.Ancestors)).Distinct()
                .Choose(key => Optional(_entries.GetValueOrDefault(key))).Iter(entry => entry.Used(use));
            LanguageExt.HashSet<(Type Kind, UInt128 Digest)> replaced = toHashSet(fresh[true].Select(static entry => (entry.Key.Kind, entry.Key.Digest)));
            LanguageExt.HashSet<TextureKey> stale = replaced.IsEmpty && observed.IsEmpty ? default : toHashSet(_entries.Values
                .Where(entry => replaced.Contains((entry.Key.Kind, entry.Key.Digest))
                    || entry.Made.Stamps.Exists((input, stamp) => observed.Find(input).Exists(current => current != stamp)))
                .Select(static entry => entry.Key));
            Seq<Entry> retired = stale.IsEmpty ? [] : toSeq(_entries.Values.Where(entry => stale.Contains(entry.Key) || entry.Made.Ancestors.Exists(stale.Contains))).Strict();
            retired.Iter(entry => Removed(entry));
            return fresh[true].AsIterable().Iter(entry => {
                _entries[entry.Key] = new(entry.Key, entry.Made, use, pool.Idled(entry.Made.Texture.Texture));
            });
        }
    }

    private Unit Returned(Entry entry) {
        lock (gate)
            return entry.Returned(pool, ReferenceEquals(_entries.GetValueOrDefault(entry.Key), entry));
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
}

internal sealed class StreamCache : IDisposable {
    private const int Kept = 4;

    private readonly Lock _gate = new();
    private ImmutableList<(UInt128 Digest, int Number, GraphicsStream Stream)>? _resting = [];

    internal unsafe Fin<(int Number, GraphicsStream Stream)> Taken(int number, Func<int, Option<UInt128>> named, Func<int, (uint Earlier, ulong Carried)> counted)
        => GraphicsSession.Export(nameof(Planners.scheduling_first_frame)).Bind(address => {
            using GCHandle<Func<int, (uint Earlier, ulong Carried)>> context = new(counted);
            nint state = GCHandle<Func<int, (uint Earlier, ulong Carried)>>.ToIntPtr(context);
            return toSeq((Volatile.Read(ref _resting) ?? []).Where(row => row.Number < number).OrderByDescending(static row => row.Number))
                .Find(row => named(row.Number) == Some(row.Digest) && First(row.Number) == row.Number && Removed(row)).Match(
                    Some: static row => (row.Number, row.Stream),
                    None: () => GraphicsStream.Create().Map(stream => (Number: First(0) - 1, Stream: stream)));

            int First(int held)
                => (int)((delegate* unmanaged[Cdecl]<ulong, ulong, delegate* unmanaged[Cdecl]<void*, ulong, ulong*, uint>, void*, ulong>)address)(
                    (ulong)number, (ulong)held, &Counted, (void*)state);
        });

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static unsafe uint Counted(void* context, ulong frame, ulong* carried) {
        (uint earlier, *carried) = Try.lift(() => GCHandle<Func<int, (uint Earlier, ulong Carried)>>.FromIntPtr((nint)context).Target((int)frame)).Run().IfFail(static _ => (0u, 0UL));
        return earlier;
    }

    private bool Removed((UInt128 Digest, int Number, GraphicsStream Stream) row) {
        lock (_gate) {
            ImmutableList<(UInt128 Digest, int Number, GraphicsStream Stream)>? prior = _resting;
            _resting = prior?.Remove(row);
            return !ReferenceEquals(prior, _resting);
        }
    }

    internal Unit Rested(UInt128 digest, int number, GraphicsStream stream) {
        GraphicsStream? dropped;
        lock (_gate)
            (_resting, dropped) = _resting?.Insert(0, (digest, number, stream)) switch {
                { Count: > Kept } rows => (rows.RemoveAt(Kept), rows[Kept].Stream),
                var rows => (rows, rows is null ? stream : null),
            };

        return Optional(dropped).Iter(static held => held.Dispose());
    }

    public void Dispose() {
        ImmutableList<(UInt128 Digest, int Number, GraphicsStream Stream)>? held;
        lock (_gate)
            (held, _resting) = (_resting, null);
        held?.ForEach(static row => row.Stream.Dispose());
    }
}
