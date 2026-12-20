using System.Collections.Generic;
using System.Drawing;
using BitFaster.Caching;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Display.Analysis;

// --- [MODELS] --------------------------------------------------------------------------

public readonly record struct MeshingSignature {
    private readonly Option<rhino_mesh_parameters> _parameters;

    private MeshingSignature(Option<MeshingParameters> parameters) => _parameters = parameters.Map(Native.Meshing);

    public static MeshingSignature Default => default;
    public bool HasParameters => _parameters.IsSome;

    public static MeshingSignature Of(Option<MeshingParameters> parameters) => new(parameters);
}

public readonly record struct GeometryRevision(
    Option<AnalysisObjectId> Source,
    ObjectType GeometryKind,
    uint DataCrc,
    int PartCount,
    int VertexCount,
    int FaceCount,
    LengthUnit Units) {
    public static GeometryRevision Of(RhinoObject obj, Option<LengthUnit> units = default)
        => Of(obj.Geometry, units.IfNone(() => obj.Document?.ModelUnits ?? LengthUnit.None)) with {
            Source = Optional(obj.Document).Map(doc => AnalysisObjectId.Of(doc, obj)),
        };

    public static GeometryRevision Of(GeometryBase geometry, LengthUnit units = default) {
        (int parts, int vertices, int faces) = Counts(geometry);
        return new(None, geometry.ObjectType, geometry.DataCRC(0u), parts, vertices, faces, units);
    }

    private static (int Parts, int Vertices, int Faces) Counts(GeometryBase geometry)
        => geometry switch {
            Mesh mesh => (1, mesh.Vertices.Count, mesh.Faces.Count),
            Brep brep => (brep.Faces.Count, brep.Vertices.Count, brep.Faces.Count),
            SubD subd => (1, subd.Vertices.Count, subd.Faces.Count),
            Surface or Extrusion => (1, 0, 1),
            _ => (0, 0, 0),
        };
}

public sealed record AnalysisMeshKey(GeometryRevision Geometry, MeshingSignature Meshing, string Request);

public sealed record AnalysisFieldStats(int ValidCount, int MissingCount, int ZeroCount, Option<Interval> Domain) {
    internal static AnalysisFieldStats Of(ImmutableArray<double[]> values) {
        (int valid, int missing, int zeros, double min, double max) = values.SelectMany(static part => part).Aggregate(
            (Valid: 0, Missing: 0, Zeros: 0, Min: double.PositiveInfinity, Max: double.NegativeInfinity),
            static (stats, value) => RhinoMath.IsValidDouble(value)
                ? (stats.Valid + 1, stats.Missing, stats.Zeros + (value is 0d ? 1 : 0), double.Min(stats.Min, value), double.Max(stats.Max, value))
                : stats with { Missing = stats.Missing + 1 });
        return new(valid, missing, zeros, valid > 0 ? Some(new Interval(min, max)) : None);
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class AnalysisDrawLease : IDisposable {
    private Lifetime<AnalysisMeshStorage>? _lifetime;

    internal AnalysisDrawLease(Lifetime<AnalysisMeshStorage> lifetime) => _lifetime = lifetime;

    public AnalysisMeshKey Key => Active.Key;
    public AnalysisPalette Palette => Active.Palette;
    public ImmutableArray<Mesh> Meshes => Active.Meshes;
    public BoundingBox Bounds => Active.Bounds;
    public AnalysisFieldStats Stats => Active.Stats;

    private AnalysisMeshStorage Active {
        get {
            Lifetime<AnalysisMeshStorage>? lifetime = Volatile.Read(ref _lifetime);
            ObjectDisposedException.ThrowIf(lifetime is null, this);
            return lifetime.Value;
        }
    }

    public void Dispose() => Interlocked.Exchange(ref _lifetime, value: null)?.Dispose();
}

internal sealed record AnalysisMeshStorage(
    AnalysisMeshKey Key, AnalysisPalette Palette, ImmutableArray<Mesh> Meshes, BoundingBox Bounds, AnalysisFieldStats Stats) : IDisposable {
    internal long Bytes { get; } = AnalysisMesh.Estimate(Meshes);

    public void Dispose() => AnalysisMesh.Dispose(Meshes.AsSpan());
}

internal sealed record AnalysisTopology(Mesh[] Meshes) : IDisposable {
    internal long Bytes => AnalysisMesh.Estimate(Meshes);

    public void Dispose() => AnalysisMesh.Dispose(Meshes);
}

public sealed class AnalysisPrepared : IDisposable {
    private readonly Lock _gate = new();
    private Lifetime<AnalysisTopology>? _lease;
    private AnalysisField? _field;

    internal AnalysisPrepared(AnalysisField field, Lifetime<AnalysisTopology>? lease) {
        (_field, _lease) = (field, lease);
        (Key, Bounds, Stats, PartCount) = (field.Key, field.Bounds, field.Stats, field.Scalars.Length);
    }

    public AnalysisMeshKey Key { get; }
    public BoundingBox Bounds { get; }
    public AnalysisFieldStats Stats { get; }
    public LengthUnit Units => Key.Geometry.Units;
    public int PartCount { get; }

    public Fin<Unit> PaintOnto(ReadOnlySpan<Mesh> targetMeshes, ColorLookup lookup) {
        lock (_gate)
            return _field is null ? Fault.Of(RhinoReason.Unavailable, Key) : _field.PaintOnto(targetMeshes, lookup);
    }

    public Fin<AnalysisDrawLease> Paint(AnalysisPalette palette) => palette.Compile(Units).Bind(lookup => Paint(palette, lookup));

    public Fin<AnalysisDrawLease> Paint(AnalysisPalette palette, ColorLookup lookup)
        => With((field, topology) => field.Paint(topology, palette, lookup).Map(static storage => {
            using Scoped<AnalysisMeshStorage> scope = new(storage);
            return new AnalysisDrawLease(scope.CreateLifetime());
        }));

    internal Fin<T> With<T>(Func<AnalysisField, Mesh[], Fin<T>> use) {
        lock (_gate)
            return _field is null ? Fault.Of(RhinoReason.Unavailable, Key) : use(_field, _lease?.Value.Meshes ?? []);
    }

    public void Dispose() {
        lock (_gate) {
            _field = null;
            Interlocked.Exchange(ref _lease, value: null)?.Dispose();
        }
    }
}

internal sealed record AnalysisField(
    AnalysisMeshKey Key, ImmutableArray<double[]> Scalars, BoundingBox Bounds, AnalysisFieldStats Stats) {
    internal long Bytes => ((long)Stats.ValidCount + Stats.MissingCount) * sizeof(double) + (long)Key.Request.Length * sizeof(char);

    internal static Fin<AnalysisField> Measure(AnalysisMeshKey key, Mesh[] meshes, Func<Mesh, int, Fin<AnalysisSamples>> sample)
        => Try.lift(Fin<AnalysisField> () =>
            from parts in Calls.Each(toSeq(meshes), (mesh, index) => {
                using GeometryBase? snapshot = mesh?.DuplicateShallow();
                return snapshot is Mesh copy ? Values(copy, index, sample, key.Geometry.Units) : Fin.Fail<double[]>(Fault.Of(RhinoReason.Missing, index));
            })
            let scalars = parts.ToImmutableArray()
            let bounds = meshes.Aggregate(BoundingBox.Empty, static (box, mesh) => BoundingBox.Union(box, mesh.GetBoundingBox(accurate: false)))
            select new AnalysisField(key, scalars, bounds, AnalysisFieldStats.Of(scalars))).Run();

    internal static Fin<double[]> Values(Mesh? mesh, int part, Func<Mesh, int, Fin<AnalysisSamples>> sample, LengthUnit units)
        => mesh switch {
            null => Fault.Of(RhinoReason.Missing, part),
            { Vertices.Count: 0 } => System.Array.Empty<double>(),
            _ => Try.lift(Fin<double[]> () => sample(mesh, part).Bind(field => field.ValuesFor(mesh, part, units))).Run(),
        };

    internal bool Matches(ReadOnlySpan<Mesh> meshes) {
        if (meshes.Length != Scalars.Length)
            return false;
        for (int index = 0; index < meshes.Length; index++)
            if (meshes[index]?.Vertices.Count != Scalars[index].Length)
                return false;
        return true;
    }

    internal Fin<Unit> PaintOnto(ReadOnlySpan<Mesh> meshes, ColorLookup lookup) {
        if (!Matches(meshes))
            return Fault.Of(RhinoReason.Mismatched, (Key, meshes.Length));
        Seq<Error> faults = [];
        for (int index = 0; index < meshes.Length; index++) {
            Fin<Unit> painted = AnalysisMesh.Paint(meshes[index], Scalars[index], lookup, index);
            if (painted.IsFail)
                faults = faults.Add((Error)painted);
        }

        return faults.IsEmpty ? unit : Error.Many(faults);
    }

    internal Fin<AnalysisMeshStorage> Paint(Mesh[] topology, AnalysisPalette palette, ColorLookup lookup)
        => topology.Length is 0 ? Fault.Of(RhinoReason.Missing, Key)
            : AnalysisMesh.Copies(topology, Key, copies =>
                PaintOnto(copies, lookup).Map(_ => new AnalysisMeshStorage(Key, palette, [.. copies], Bounds, Stats)));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class AnalysisMesh {
    internal static long Estimate(IEnumerable<Mesh> meshes) => meshes.Sum(static mesh => checked((long)mesh.MemoryEstimate()));

    internal static Fin<T> Copies<T>(IReadOnlyList<Mesh> meshes, object subject, Func<Mesh[], Fin<T>> use) {
        Mesh[] copies = new Mesh[meshes.Count];
        return Try.lift(Fin<T> () => {
            for (int index = 0; index < copies.Length; index++) {
                if (meshes[index]?.DuplicateMesh() is not { } copy)
                    return Fault.Of(RhinoReason.Declined, subject, index);
                copies[index] = copy;
            }

            return use(copies);
        }).Run().MapFail(error => Dispose(copies).Return(error));
    }

    internal static Fin<Mesh[]> Tessellate(GeometryBase geometry, Option<MeshingParameters> meshing)
        => Try.lift(Fin<Mesh[]> () => {
            using MeshingParameters? fallback = meshing.IsNone && geometry is Brep or Surface ? MeshingParameters.DefaultAnalysisMesh : null;
            MeshingParameters? parameters = meshing.ValueUnsafe() ?? fallback;
            return geometry switch {
                Mesh mesh => One(mesh.DuplicateMesh()),
                Brep brep => Optional(Mesh.CreateFromBrep(brep, parameters)).Filter(static parts => parts.Length > 0)
                    .ToFin(Fault.Of(RhinoReason.Declined, brep.ObjectType)),
                SubD subd => One(meshing.Match(
                    Some: active => {
                        using SubDDisplayParameters display = active.SubDDisplayParameters();
                        return display.MeshLocation is SubDComponentLocation.ControlNet
                            ? Mesh.CreateFromSubDControlNetWithTextureCoordinates(subd)
                            : Mesh.CreateFromSubD(subd, checked((int)display.DisplayDensity(subd)));
                    },
                    None: () => Mesh.CreateFromSubD(subd))),
                Extrusion extrusion => One(meshing.IsNone && extrusion.GetMesh(MeshType.Analysis) is { } existing
                    ? existing.DuplicateMesh() : Mesh.CreateFromExtrusion(extrusion, parameters)),
                Surface surface => One(Mesh.CreateFromSurface(surface, parameters)),
                _ => Fault.Of(RhinoReason.Unsupported, geometry.GetType()),
            };

            Fin<Mesh[]> One(Mesh? mesh) => mesh is null ? Fault.Of(RhinoReason.Declined, geometry.ObjectType) : Fin.Succ<Mesh[]>([mesh]);
        }).Run();

    internal static Fin<Unit> Paint(Mesh mesh, double[] values, ColorLookup lookup, int part)
        => values.Length is 0 ? unit : Try.lift(Fin<Unit> () => {
            Color[] colors = GC.AllocateUninitializedArray<Color>(values.Length);
            return lookup.Paint(values, colors).Bind(_ => Fault.Unless(mesh.VertexColors.SetColors(colors), RhinoReason.Declined, mesh.ObjectType, part));
        }).Run();

    internal static Unit Dispose(ReadOnlySpan<Mesh> meshes) {
        foreach (Mesh mesh in meshes)
            mesh?.Dispose();
        return unit;
    }
}
