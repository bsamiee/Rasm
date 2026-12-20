using System.Collections.Generic;
using BitFaster.Caching;
using BitFaster.Caching.Lru;
using Rasm.RhinoCommon.Documents;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Display.Analysis;

public sealed class AnalysisMeshCache : IDisposable {
    private sealed record Entry(AnalysisField Field, Group Group) : IDisposable {
        public void Dispose() => Group.Release(Field);
    }

    private sealed class Group(AnalysisMeshCache cache) {
        private Scoped<AnalysisTopology>? _topology;
        private (AnalysisField Field, AnalysisPalette Palette, Scoped<AnalysisMeshStorage> Storage, long Bytes)? _painted;
        private int _requests;

        internal long MeshBytes { get; private set; }
        internal bool HasTopology => _topology is not null;

        internal Lifetime<AnalysisTopology>? Pin() => _topology?.CreateLifetime();

        internal void Attach(Scoped<AnalysisTopology> owner, long bytes) {
            _topology = owner;
            MeshBytes = bytes;
            cache._bytes += bytes;
        }

        internal void Retain(AnalysisField field) {
            _requests++;
            cache._bytes += field.Bytes;
            cache._entries.AddOrUpdate(field.Key, new Entry(field, this));
        }

        internal AnalysisDrawLease? Acquire(AnalysisField field, AnalysisPalette palette)
            => _painted is { } held && ReferenceEquals(held.Field, field) && held.Palette == palette ? new(held.Storage.CreateLifetime()) : null;

        internal void Remember(AnalysisField field, AnalysisMeshStorage image, Scoped<AnalysisMeshStorage> scope) {
            cache._bytes += image.Bytes - (_painted?.Bytes ?? 0L);
            _painted?.Storage.Dispose();
            _painted = (field, image.Palette, scope, image.Bytes);
        }

        internal void Release(AnalysisField field) {
            cache._bytes -= field.Bytes;
            if (_painted is { } image && ReferenceEquals(image.Field, field)) {
                cache._bytes -= image.Bytes;
                _painted = null;
                image.Storage.Dispose();
            }
            if (--_requests is 0) {
                _ = cache._groups.Remove((field.Key.Geometry, field.Key.Meshing));
                cache._bytes -= MeshBytes;
                _topology?.Dispose();
            }
        }
    }

    private readonly Lock _gate = new();
    private readonly Dictionary<(GeometryRevision Geometry, MeshingSignature Meshing), Group> _groups = [];
    private readonly ClassicLru<AnalysisMeshKey, Entry> _entries;
    private readonly int _capacity;
    private readonly long _budget;
    private long _bytes;
    private long _revision;
    private bool _disposed;

    public AnalysisMeshCache(int capacity = 64, Option<long> byteBudget = default) {
        ArgumentOutOfRangeException.ThrowIfLessThan(capacity, 1);
        _capacity = capacity;
        _entries = new(int.Max(3, capacity));
        _budget = byteBudget.Match(Some: static bytes => long.Max(bytes, 0L), None: static () => {
            GCMemoryInfo memory = GC.GetGCMemoryInfo();
            long threshold = memory.HighMemoryLoadThresholdBytes;
            long total = memory.TotalAvailableMemoryBytes;
            return threshold > 0L && threshold < total
                ? long.Clamp(threshold - memory.MemoryLoadBytes, 0L, total - threshold)
                : total;
        });
    }

    private void Trim() {
        while (_entries.Count > 0 && (_bytes > _budget || _entries.Count > _capacity))
            _entries.Trim(1);
    }

    // --- [PREPARATION]

    public Fin<AnalysisPrepared> Prepare(
        GeometryBase geometry, string request, Func<Mesh, int, Fin<AnalysisSamples>> sample, Option<MeshingParameters> meshing = default, LengthUnit units = default)
        => Build(revision => Prepare(revision, new AnalysisMeshKey(GeometryRevision.Of(geometry, units), MeshingSignature.Of(meshing), request),
            () => AnalysisMesh.Tessellate(geometry, meshing), sample, own: true));

    public Fin<AnalysisPrepared> Prepare(
        RhinoObject obj, string request, Func<Mesh, int, Fin<AnalysisSamples>> sample, Option<MeshingParameters> meshing = default)
        => Build(revision => {
            using MeshingParameters? defaults = meshing.IsNone ? obj.Document?.GetAnalysisMeshingParameters() : null;
            Option<MeshingParameters> active = meshing | Optional(defaults);
            Mesh[]? existing = meshing.IsNone ? obj.GetMeshes(MeshType.Analysis) : null;
            return existing is { Length: > 0 }
                ? Prepare(revision, Key(obj, existing, request, active), () => Copies(existing, obj.Id), sample, own: true, existing)
                : Prepare(revision, new AnalysisMeshKey(GeometryRevision.Of(obj), MeshingSignature.Of(active), request),
                    () => AnalysisMesh.Tessellate(obj.Geometry, active), sample, own: true);
        });

    private static Fin<Mesh[]> Copies(Mesh[] meshes, object subject) => AnalysisMesh.Copies<Mesh[]>(meshes, subject, static copies => copies);

    private static AnalysisMeshKey Key(RhinoObject obj, Mesh[] meshes, string request, Option<MeshingParameters> meshing) {
        GeometryRevision source = GeometryRevision.Of(obj);
        GeometryRevision revision = meshes.Aggregate(source with { PartCount = meshes.Length, VertexCount = 0, FaceCount = 0 },
            static (current, mesh) => mesh is null ? current : current with {
                VertexCount = current.VertexCount + mesh.Vertices.Count,
                FaceCount = current.FaceCount + mesh.Faces.Count,
                DataCrc = mesh.DataCRC(current.DataCrc),
            });
        return new(revision, MeshingSignature.Of(meshing), request);
    }

    private Fin<T> Build<T>(Func<long, Fin<T>> build) {
        long revision;
        lock (_gate) {
            if (_disposed)
                return Fault.Of(RhinoReason.Unavailable, nameof(AnalysisMeshCache));
            revision = _revision;
        }
        return Try.lift(Fin<T> () => build(revision)).Run();
    }

    private Fin<AnalysisPrepared> Prepare(long revision, AnalysisMeshKey key, Func<Fin<Mesh[]>> make, Func<Mesh, int, Fin<AnalysisSamples>> sample, bool own, Mesh[]? expected = null) {
        (GeometryRevision, MeshingSignature) shape = (key.Geometry, key.Meshing);
        AnalysisPrepared? Cached(Entry? entry) => entry is not null && (!own || entry.Group.HasTopology) && (expected is null || entry.Field.Matches(expected))
            ? new AnalysisPrepared(entry.Field, own ? entry.Group.Pin() : null) : null;
        Entry? prior;
        Lifetime<AnalysisTopology>? pin;
        lock (_gate) {
            if (_disposed)
                return Fault.Of(RhinoReason.Unavailable, key);
            _ = _entries.TryGet(key, out prior);
            if (Cached(prior) is { } ready)
                return ready;
            pin = own ? _groups.GetValueOrDefault(shape)?.Pin() : null;
        }

        Scoped<AnalysisTopology>? fresh = null;
        try {
            return pin is null ? make().Bind(Measure) : Measure(pin.Value.Meshes);
        } finally {
            pin?.Dispose();
            fresh?.Dispose();
        }

        Fin<AnalysisPrepared> Measure(Mesh[] meshes) {
            if (own && pin is null) {
                fresh = new(new AnalysisTopology(meshes));
                pin = fresh.CreateLifetime();
            }
            long bytes = fresh is null ? 0L : pin?.Value.Bytes ?? 0L;
            return prior is not null && prior.Field.Matches(meshes)
                ? Publish(prior.Field, bytes)
                : AnalysisField.Measure(key, meshes, sample).Bind(field => Publish(field, bytes));
        }

        Fin<AnalysisPrepared> Publish(AnalysisField field, long bytes) {
            lock (_gate) {
                if (_disposed)
                    return Fault.Of(RhinoReason.Unavailable, key);
                _ = _entries.TryGet(key, out Entry? held);
                if (Cached(held) is { } ready)
                    return ready;
                Group? group = _groups.GetValueOrDefault(shape);
                if (revision != _revision || long.Max(bytes, group?.MeshBytes ?? 0L) + field.Bytes > _budget
                    || (own && fresh is null && group is not { HasTopology: true }) || (held is not null && expected is not null && !held.Field.Matches(expected)))
                    return new AnalysisPrepared(field, Interlocked.Exchange(ref pin, value: null));
                if (group is null)
                    _groups.Add(shape, group = new Group(this));
                if (fresh is not null && !group.HasTopology) {
                    group.Attach(fresh, bytes);
                    fresh = null;
                }
                if (held is null)
                    group.Retain(field);
                AnalysisPrepared prepared = new(held?.Field ?? field, own ? group.Pin() : null);
                Trim();
                return prepared;
            }
        }
    }

    // --- [PAINTING]

    public Fin<AnalysisDrawLease> Acquire(
        GeometryBase geometry, string request, Func<Mesh, int, Fin<AnalysisSamples>> sample, AnalysisPalette palette,
        Option<MeshingParameters> meshing = default, LengthUnit units = default)
        => Acquired(Prepare(geometry, request, sample, meshing, units), palette);

    public Fin<AnalysisDrawLease> Acquire(
        RhinoObject obj, string request, Func<Mesh, int, Fin<AnalysisSamples>> sample, AnalysisPalette palette, Option<MeshingParameters> meshing = default)
        => Acquired(Prepare(obj, request, sample, meshing), palette);

    private Fin<AnalysisDrawLease> Acquired(Fin<AnalysisPrepared> prepared, AnalysisPalette palette)
        => prepared.Bind(held => {
            using (held)
                return Acquire(held, palette);
        });

    public Fin<AnalysisDrawLease> Acquire(AnalysisPrepared prepared, AnalysisPalette palette)
        => prepared.With((field, meshes) => {
            AnalysisMeshKey key = field.Key;
            Group? Current() => _entries.TryGet(key, out Entry? entry) && ReferenceEquals(entry.Field, field) ? entry.Group : null;
            lock (_gate) {
                if (_disposed)
                    return Fin.Fail<AnalysisDrawLease>(Fault.Of(RhinoReason.Unavailable, key));
                if (Current()?.Acquire(field, palette) is { } held)
                    return Fin.Succ(held);
            }

            return palette.Compile(prepared.Units).Bind(lookup => field.Paint(meshes, palette, lookup)).Bind(Fin<AnalysisDrawLease> (image) => {
                lock (_gate) {
                    Group? group = Current();
                    AnalysisDrawLease? cached = group?.Acquire(field, palette);
                    if (_disposed || cached is not null) {
                        image.Dispose();
                        return cached is null ? Fault.Of(RhinoReason.Unavailable, key) : cached;
                    }

                    Scoped<AnalysisMeshStorage> scope = new(image);
                    AnalysisDrawLease lease = new(scope.CreateLifetime());
                    if (group is null || group.MeshBytes + field.Bytes + image.Bytes > _budget)
                        scope.Dispose();
                    else {
                        group.Remember(field, image, scope);
                        Trim();
                    }
                    return lease;
                }
            });
        });

    public Fin<Unit> PaintExisting(RhinoObject obj, Mesh[] targetMeshes, string request, Func<Mesh, int, Fin<AnalysisSamples>> sample,
        ColorLookup lookup, Option<MeshingParameters> meshing = default)
        => Build(revision => {
            using MeshingParameters? defaults = meshing.IsNone ? obj.Document?.GetAnalysisMeshingParameters() : null;
            AnalysisMeshKey key = Key(obj, targetMeshes, request, meshing | Optional(defaults));
            return Prepare(revision, key, () => targetMeshes, sample, own: false, targetMeshes).Bind(prepared => {
                using (prepared)
                    return prepared.PaintOnto(targetMeshes, lookup);
            });
        });

    // --- [RETIREMENT]

    public void Invalidate(Guid objectId) => Remove(key => key.Source.Exists(source => source.ObjectId == objectId));

    public void InvalidateDocument(uint documentSerial) => Remove(key => key.Source.Exists(source => source.DocumentSerial == documentSerial));

    private void Remove(Func<GeometryRevision, bool> predicate) {
        lock (_gate) {
            _revision++;
            foreach (AnalysisMeshKey key in _entries.Keys.Where(key => predicate(key.Geometry)))
                _ = _entries.TryRemove(key);
        }
    }

    public void Clear() {
        lock (_gate) {
            _revision++;
            _entries.Clear();
        }
    }

    public void Dispose() {
        lock (_gate) {
            _disposed = true;
            _entries.Clear();
        }
    }
}
