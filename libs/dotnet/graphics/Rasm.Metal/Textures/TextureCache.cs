using System.Collections.Generic;
using System.ComponentModel;
using System.IO.Hashing;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using Metal;
using Rasm.Imaging.Color;
using Rasm.Imaging.Pixels;
using Rasm.Metal.Commands;
using Rasm.Metal.Pictures;
using Rasm.Storage.Digests;
using TinyEXR;

namespace Rasm.Metal.Textures;

// --- [TYPES] ---------------------------------------------------------------------------

internal readonly record struct TextureKey(Type Kind, UInt128 Digest, UInt128 Content = default) {
    internal static TextureKey Pass(UInt128 digest) => new(typeof(Node), digest);
}

internal sealed record CachedTexture(TextureLease Texture, Seq<TextureKey> Ancestors, HashMap<UInt128, UInt128> Stamps);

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

    internal static UInt128 PathDigest(ImageSource.File file) => FileKey(file).GetCurrentHashAsUInt128();

    internal static UInt128 Digest(ImageSource.File file, FileInfo stamp)
        => FileKey(file).Flag(stamp.Exists).Integer(stamp.LastWriteTimeUtc.Ticks).Integer(stamp.Exists ? stamp.Length : 0L).GetCurrentHashAsUInt128();

    private static XxHash128 FileKey(ImageSource.File file)
        => file.Layer.Fold(new XxHash128().Text(file.Path).Flag(file.Layer.IsSome), static (digest, layer) => digest.Text(layer))
            .Optional(file.Content, static (digest, content) => ColorMetadata.FromContent(content).AppendDigest(digest));

    internal static UInt128 Digest(PixelTable table) => Memoized(table, static held => new XxHash128().Integer(held.Width).Bytes(MemoryMarshal.AsBytes(held.Texels.AsSpan())));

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

    [Description("Takes out the stream that rests nearest before a picture. The function names an earlier picture as the caller has it now")]
    internal Option<(int Number, GraphicsStream Stream)> Taken(int before, Func<int, Option<UInt128>> named) {
        Seq<(UInt128 Digest, int Number, GraphicsStream Stream)> resting;
        lock (_gate)
            resting = _resting;
        return toSeq(resting.Filter(row => row.Number < before).OrderByDescending(static row => row.Number)).Find(row => named(row.Number) == Some(row.Digest) && Removed(row.Stream))
            .Map(static row => (row.Number, row.Stream));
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
