using System.Buffers;
using System.Collections.Generic;
using System.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.ApplicationSettings;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Display.Analysis;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class CurvatureQuantity {
    public static readonly CurvatureQuantity Gaussian = new(
        orientationDependent: false,
        static (curvature, _) => curvature.Gaussian,
        static (mesh, _, destination) => ApproximateSingle(mesh, CurvatureStyle.GaussianCurvature, destination, static value => value));

    public static readonly CurvatureQuantity SignedMean = new(
        orientationDependent: true,
        static (curvature, flip) => flip ? -curvature.Mean : curvature.Mean,
        static (mesh, _, _) => Fault.Of(RhinoReason.Unsupported, (nameof(SignedMean), mesh.Vertices.Count)));

    public static readonly CurvatureQuantity UnsignedMean = new(
        orientationDependent: false,
        static (curvature, _) => double.Abs(curvature.Mean),
        static (mesh, _, destination) => ApproximateSingle(mesh, CurvatureStyle.MeanCurvature, destination, double.Abs));

    public static readonly CurvatureQuantity MinimumPrincipal = new(
        orientationDependent: true,
        static (curvature, flip) => flip ? -curvature.MaximumPrincipalCurvature : curvature.MinimumPrincipalCurvature,
        static (mesh, _, _) => Fault.Of(RhinoReason.Unsupported, (nameof(MinimumPrincipal), mesh.Vertices.Count)));

    public static readonly CurvatureQuantity MaximumPrincipal = new(
        orientationDependent: true,
        static (curvature, flip) => flip ? -curvature.MinimumPrincipalCurvature : curvature.MaximumPrincipalCurvature,
        static (mesh, _, _) => Fault.Of(RhinoReason.Unsupported, (nameof(MaximumPrincipal), mesh.Vertices.Count)));

    public static readonly CurvatureQuantity MinimumRadius = new(
        orientationDependent: false,
        static (curvature, _) => curvature.MinimumRadius,
        static (mesh, _, destination) => ApproximateSingle(mesh, CurvatureStyle.MinimumCurvature, destination, static value => value));

    public static readonly CurvatureQuantity MaximumRadius = new(
        orientationDependent: false,
        static (curvature, _) => curvature.MaximumRadius,
        static (mesh, _, destination) => ApproximateSingle(mesh, CurvatureStyle.MaximumCurvature, destination, static value => value));

    public bool OrientationDependent { get; }

    [UseDelegateFromConstructor]
    private partial double Read(SurfaceCurvature curvature, bool flipOrientation);

    [UseDelegateFromConstructor]
    private partial Fin<Unit> Approximate(Mesh mesh, bool flipOrientation, Span<double> destination);

    public Option<double> Sample(SurfaceCurvature curvature, bool flipOrientation = false)
        => curvature.IsSet ? Conversions.Present(Read(curvature, flipOrientation)) : None;

    public static Fin<CurvatureQuantity> FromSettings(CurvatureAnalysisSettings.CurvatureStyle style)
        => Conversions.Known(style).Map(static known => known switch {
            CurvatureAnalysisSettings.CurvatureStyle.Gaussian => Gaussian,
            CurvatureAnalysisSettings.CurvatureStyle.Mean => UnsignedMean,
            CurvatureAnalysisSettings.CurvatureStyle.MinRadius => MinimumRadius,
            CurvatureAnalysisSettings.CurvatureStyle.MaxRadius => MaximumRadius,
        });

    public static Fin<CurvatureQuantity> FromGeometry(CurvatureStyle style)
        => Conversions.Known(style).Bind(static Fin<CurvatureQuantity> (known) => known switch {
            CurvatureStyle.GaussianCurvature => Gaussian,
            CurvatureStyle.MeanCurvature => UnsignedMean,
            CurvatureStyle.MinimumCurvature => MinimumRadius,
            CurvatureStyle.MaximumCurvature => MaximumRadius,
            CurvatureStyle.None => Fault.Of(RhinoReason.Unsupported, known),
        });

    public Fin<Unit> Measure(Mesh mesh, Span<double> destination, bool flipOrientation = false) {
        int count = mesh.Vertices.Count;
        if (destination.Length != count)
            return Fault.Of(RhinoReason.Mismatched, (count, destination.Length));
        destination.Fill(double.NaN);
        if (count is 0)
            return unit;
        if (mesh.HasPrincipalCurvatures && mesh.PrincipalCurvatures.Count == count) {
            for (int index = 0; index < count; index++) {
                using SurfaceCurvature? stored = mesh.PrincipalCurvatures[index];
                destination[index] = stored is null ? double.NaN : Sample(stored, flipOrientation).IfNone(double.NaN);
            }

            return unit;
        }

        return Approximate(mesh, flipOrientation, destination);
    }

    private static Fin<Unit> ApproximateSingle(Mesh mesh, CurvatureStyle style, Span<double> destination, Func<double, double> map) {
        int count = destination.Length;
        if (!mesh.ComputeCurvatureApproximation((int)style, out double[] raw) || raw.Length != count)
            return Fault.Of(RhinoReason.Declined, (style, count));
        for (int index = 0; index < count; index++) {
            double value = raw[index];
            destination[index] = RhinoMath.IsValidDouble(value) ? map(value) : double.NaN;
        }

        return unit;
    }
}

public readonly record struct MeshingSignature(
    bool HasParameters,
    double Tolerance,
    double RelativeTolerance,
    double MinimumTolerance,
    double MinimumEdgeLength,
    double MaximumEdgeLength,
    double GridAspectRatio,
    double GridAngle,
    double GridAmplification,
    double RefineAngle,
    int GridMinCount,
    int GridMaxCount,
    uint TextureRange,
    uint SubDDensity,
    byte SubDLocation,
    bool SubDAbsolute,
    bool JaggedSeams,
    bool RefineGrid,
    bool SimplePlanes,
    bool ComputeCurvature,
    bool ClosedObjectPostProcess,
    bool DoublePrecision) {
    public static MeshingSignature Default => default;

    public static MeshingSignature Of(Option<MeshingParameters> parameters)
        => parameters.Match(
            Some: static held => {
                using SubDDisplayParameters subd = held.SubDDisplayParameters();
                return new MeshingSignature(
                    HasParameters: true,
                    held.Tolerance,
                    held.RelativeTolerance,
                    held.MinimumTolerance,
                    held.MinimumEdgeLength,
                    held.MaximumEdgeLength,
                    held.GridAspectRatio,
                    held.GridAngle,
                    held.GridAmplification,
                    held.RefineAngle,
                    held.GridMinCount,
                    held.GridMaxCount,
                    (uint)held.TextureRange,
                    subd.DisplayDensity(SubD.Empty),
                    checked((byte)subd.MeshLocation),
                    subd.DisplayDensityIsAbsolute,
                    held.JaggedSeams,
                    held.RefineGrid,
                    held.SimplePlanes,
                    held.ComputeCurvature,
                    held.ClosedObjectPostProcess,
                    held.DoublePrecision);
            },
            None: static () => Default);
}

public readonly record struct GeometryRevision(
    Option<AnalysisObjectId> Source,
    ObjectType GeometryKind,
    uint DataCrc,
    int PartCount,
    int VertexCount,
    int FaceCount,
    LengthUnit Units) {
    public static GeometryRevision Of(RhinoObject obj, Option<LengthUnit> units = default) {
        GeometryBase geometry = obj.Geometry;
        (int parts, int vertices, int faces) = Counts(geometry);
        Option<AnalysisObjectId> source = Optional(obj.Document).Map(doc => AnalysisObjectId.Of(doc, obj));
        return new(
            source,
            geometry.ObjectType,
            geometry.DataCRC(0u),
            parts,
            vertices,
            faces,
            units.IfNone(() => obj.Document?.ModelUnits ?? LengthUnit.None));
    }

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

public sealed record AnalysisFieldStats(int ValidCount, int MissingCount, int ZeroCount, Option<Interval> Domain);

public closed record AnalysisSamples {
    public Option<LengthUnit> Units { get; init; }
    public double Scale { get; init; } = 1d;

    public sealed record Vertex(ReadOnlyMemory<double> Values) : AnalysisSamples;
    public sealed record VertexOptions(Seq<Option<double>> Values) : AnalysisSamples;
    public sealed record TopologyVertex(ReadOnlyMemory<double> Values) : AnalysisSamples;
    public sealed record TopologyVertexOptions(Seq<Option<double>> Values) : AnalysisSamples;
    public sealed record Face(ReadOnlyMemory<double> Values) : AnalysisSamples;
    public sealed record FaceOptions(Seq<Option<double>> Values) : AnalysisSamples;
    public sealed record Curvature(Seq<Option<SurfaceCurvature>> Values, CurvatureQuantity Quantity, bool FlipOrientation = false) : AnalysisSamples;
    public sealed record MeshCurvature(CurvatureQuantity Quantity, bool FlipOrientation = false) : AnalysisSamples;
    public sealed record Components(HashMap<ComponentIndex, Option<double>> Values) : AnalysisSamples;
    public sealed record Computed(Action<Mesh, int, Span<double>> Measure) : AnalysisSamples;

    public Fin<Unit> Fill(Mesh mesh, int partIndex, Span<double> destination, double unitScale = 1d) {
        int vertexCount = mesh.Vertices.Count;
        if (destination.Length != vertexCount)
            return Fault.Of(RhinoReason.Mismatched, (vertexCount, destination.Length));
        if (!RhinoMath.IsValidDouble(Scale) || Scale <= 0d)
            return Fault.Of(RhinoReason.OutOfRange, Scale);
        if (!RhinoMath.IsValidDouble(unitScale) || unitScale <= 0d)
            return Fault.Of(RhinoReason.OutOfRange, unitScale);
        double factor = Scale * unitScale;
        destination.Fill(double.NaN);
        if (vertexCount is 0)
            return unit;

        static Fin<Unit> FromVertices(ReadOnlySpan<double> source, Span<double> target, double scale) {
            if (source.Length != target.Length)
                return Fault.Of(RhinoReason.Mismatched, (source.Length, target.Length));
            for (int index = 0; index < target.Length; index++)
                target[index] = Scaled(source[index], scale);
            return unit;
        }

        static Fin<Unit> FromVertexOptions(Seq<Option<double>> values, Span<double> target, double scale) {
            if (values.Count != target.Length)
                return Fault.Of(RhinoReason.Mismatched, (values.Count, target.Length));
            for (int index = 0; index < target.Length; index++)
                target[index] = values[index].Filter(RhinoMath.IsValidDouble).Map(value => value * scale).IfNone(double.NaN);
            return unit;
        }

        static Fin<Unit> FromTopology(Mesh sourceMesh, ReadOnlySpan<double> source, Span<double> target, double scale) {
            int topologyCount = sourceMesh.TopologyVertices.Count;
            if (source.Length != topologyCount)
                return Fault.Of(RhinoReason.Mismatched, (source.Length, topologyCount));
            for (int index = 0; index < target.Length; index++) {
                int topology = sourceMesh.TopologyVertices.TopologyVertexIndex(index);
                target[index] = topology >= 0 && topology < source.Length ? Scaled(source[topology], scale) : double.NaN;
            }

            return unit;
        }

        static Fin<Unit> FromTopologyOptions(Mesh sourceMesh, Seq<Option<double>> values, Span<double> target, double scale) {
            int topologyCount = sourceMesh.TopologyVertices.Count;
            if (values.Count != topologyCount)
                return Fault.Of(RhinoReason.Mismatched, (values.Count, topologyCount));
            for (int index = 0; index < target.Length; index++) {
                int topology = sourceMesh.TopologyVertices.TopologyVertexIndex(index);
                target[index] = topology >= 0 && topology < values.Count
                    ? values[topology].Filter(RhinoMath.IsValidDouble).Map(value => value * scale).IfNone(double.NaN)
                    : double.NaN;
            }

            return unit;
        }

        static Fin<Unit> FromCurvature(Seq<Option<SurfaceCurvature>> values, CurvatureQuantity quantity, bool flip, Span<double> target, double scale) {
            if (values.Count != target.Length)
                return Fault.Of(RhinoReason.Mismatched, (values.Count, target.Length));
            for (int index = 0; index < target.Length; index++)
                target[index] = values[index].Bind(curvature => quantity.Sample(curvature, flip)).Map(value => value * scale).IfNone(double.NaN);
            return unit;
        }

        static Fin<Unit> FromMeshCurvature(Mesh sourceMesh, CurvatureQuantity quantity, bool flip, Span<double> target, double scale) {
            Fin<Unit> measured = quantity.Measure(sourceMesh, target, flip);
            if (measured.IsSucc)
                for (int index = 0; index < target.Length; index++)
                    target[index] = Scaled(target[index], scale);
            return measured;
        }

        static Fin<Unit> FromComponents(Mesh sourceMesh, int part, HashMap<ComponentIndex, Option<double>> values, Span<double> target, double scale) {
            Option<double> partValue = values.Find(new ComponentIndex(ComponentIndexType.BrepFace, part)).Bind(identity).Filter(RhinoMath.IsValidDouble);
            if (partValue.IsSome)
                target.Fill(partValue.IfNone(double.NaN) * scale);
            if (values.Keys.Exists(static key => key.ComponentIndexType is ComponentIndexType.MeshFace) && sourceMesh.Faces.Count > 0) {
                Fin<Unit> faces = ProjectFaces(
                    sourceMesh,
                    sourceMesh.Faces.Count,
                    faceIndex => values.Find(new ComponentIndex(ComponentIndexType.MeshFace, faceIndex)).Bind(identity).Filter(RhinoMath.IsValidDouble),
                    target,
                    scale,
                    preserveMissing: true);
                if (faces.IsFail)
                    return faces;
            }

            bool hasTopology = values.Keys.Exists(static key => key.ComponentIndexType is ComponentIndexType.MeshTopologyVertex);
            bool hasVertex = values.Keys.Exists(static key => key.ComponentIndexType is ComponentIndexType.MeshVertex);
            if (hasTopology || hasVertex)
                for (int vertex = 0; vertex < target.Length; vertex++) {
                    if (hasTopology) {
                        int topology = sourceMesh.TopologyVertices.TopologyVertexIndex(vertex);
                        if (topology >= 0
                            && values.Find(new ComponentIndex(ComponentIndexType.MeshTopologyVertex, topology)).Bind(identity).Filter(RhinoMath.IsValidDouble) is { IsSome: true } topoValue)
                            target[vertex] = topoValue.IfNone(double.NaN) * scale;
                    }

                    if (hasVertex
                        && values.Find(new ComponentIndex(ComponentIndexType.MeshVertex, vertex)).Bind(identity).Filter(RhinoMath.IsValidDouble) is { IsSome: true } vertexValue)
                        target[vertex] = vertexValue.IfNone(double.NaN) * scale;
                }

            return unit;
        }

        static Fin<Unit> FromComputed(Mesh sourceMesh, int part, Action<Mesh, int, Span<double>> measure, Span<double> target, double scale) {
            int count = target.Length;
            double[] scratch = ArrayPool<double>.Shared.Rent(count);
            try {
                scratch.AsSpan(0, count).Fill(double.NaN);
                Fin<Unit> outcome = Try.lift(() => measure(sourceMesh, part, scratch.AsSpan(0, count))).Run();
                if (outcome.IsFail)
                    return outcome;
                for (int index = 0; index < count; index++)
                    target[index] = Scaled(scratch[index], scale);
                return unit;
            } finally {
                ArrayPool<double>.Shared.Return(scratch);
            }
        }

        return this switch {
            Vertex { Values: var raw } => FromVertices(raw.Span, destination, factor),
            VertexOptions { Values: var values } => FromVertexOptions(values, destination, factor),
            TopologyVertex { Values: var raw } => FromTopology(mesh, raw.Span, destination, factor),
            TopologyVertexOptions { Values: var values } => FromTopologyOptions(mesh, values, destination, factor),
            Face { Values: var raw } => ProjectFaces(mesh, raw.Length, faceIndex => Conversions.Present(raw.Span[faceIndex]), destination, factor, preserveMissing: false),
            FaceOptions { Values: var values } => ProjectFaces(mesh, values.Count, faceIndex => values[faceIndex].Filter(RhinoMath.IsValidDouble), destination, factor, preserveMissing: false),
            Curvature { Values: var values, Quantity: var quantity, FlipOrientation: var flip } => FromCurvature(values, quantity, flip, destination, factor),
            MeshCurvature { Quantity: var quantity, FlipOrientation: var flip } => FromMeshCurvature(mesh, quantity, flip, destination, factor),
            Components { Values: var values } => FromComponents(mesh, partIndex, values, destination, factor),
            Computed { Measure: var measure } => FromComputed(mesh, partIndex, measure, destination, factor),
        };
    }

    private static Fin<Unit> ProjectFaces(Mesh mesh, int sourceCount, Func<int, Option<double>> sample, Span<double> destination, double factor, bool preserveMissing) {
        int faceCount = mesh.Faces.Count;
        if (sourceCount != faceCount)
            return Fault.Of(RhinoReason.Mismatched, (sourceCount, faceCount));
        if (faceCount is 0)
            return unit;
        int vertexCount = destination.Length;
        double[] sums = ArrayPool<double>.Shared.Rent(vertexCount);
        int[] counts = ArrayPool<int>.Shared.Rent(vertexCount);
        try {
            sums.AsSpan(0, vertexCount).Clear();
            counts.AsSpan(0, vertexCount).Clear();
            for (int faceIndex = 0; faceIndex < faceCount; faceIndex++)
                if (sample(faceIndex) is { IsSome: true } found) {
                    double value = found.IfNone(double.NaN);
                    MeshFace face = mesh.Faces[faceIndex];
                    Accumulate(sums, counts, vertexCount, face.A, value);
                    Accumulate(sums, counts, vertexCount, face.B, value);
                    Accumulate(sums, counts, vertexCount, face.C, value);
                    if (face.IsQuad)
                        Accumulate(sums, counts, vertexCount, face.D, value);
                }

            for (int vertex = 0; vertex < vertexCount; vertex++)
                if (counts[vertex] > 0)
                    destination[vertex] = sums[vertex] / counts[vertex] * factor;
                else if (!preserveMissing)
                    destination[vertex] = double.NaN;
            return unit;
        } finally {
            ArrayPool<double>.Shared.Return(sums);
            ArrayPool<int>.Shared.Return(counts);
        }
    }

    private static void Accumulate(double[] sums, int[] counts, int limit, int vertex, double value) {
        if (vertex >= 0 && vertex < limit) {
            sums[vertex] += value;
            counts[vertex]++;
        }
    }

    private static double Scaled(double value, double factor) => RhinoMath.IsValidDouble(value) ? value * factor : double.NaN;
}

// --- [SERVICES] ------------------------------------------------------------------------

public sealed class AnalysisDrawLease : IDisposable {
    private AnalysisMeshStorage? _storage;

    internal AnalysisDrawLease(AnalysisMeshStorage storage) => _storage = storage;

    public AnalysisMeshKey Key => Active.Key;
    public AnalysisPalette Palette => Active.Palette;
    public ImmutableArray<Mesh> Meshes => Active.Meshes;
    public BoundingBox Bounds => Active.Bounds;
    public AnalysisFieldStats Stats => Active.Stats;

    private AnalysisMeshStorage Active {
        get {
            AnalysisMeshStorage? storage = Volatile.Read(ref _storage);
            ObjectDisposedException.ThrowIf(storage is null, this);
            return storage;
        }
    }

    public void Dispose() => Interlocked.Exchange(ref _storage, value: null)?.Release();
}

internal sealed class AnalysisMeshStorage {
    private readonly Lock _gate = new();
    private int _users = 1;
    private bool _retired;

    internal AnalysisMeshStorage(
        AnalysisMeshKey key, AnalysisPalette palette, ImmutableArray<Mesh> meshes, ImmutableArray<Color[]> buffers, BoundingBox bounds, AnalysisFieldStats stats) {
        Key = key;
        Palette = palette;
        Meshes = meshes;
        Buffers = buffers;
        Bounds = bounds;
        Stats = stats;
    }

    internal AnalysisMeshKey Key { get; }
    internal AnalysisPalette Palette { get; private set; }
    internal ImmutableArray<Mesh> Meshes { get; }
    internal ImmutableArray<Color[]> Buffers { get; }
    internal BoundingBox Bounds { get; }
    internal AnalysisFieldStats Stats { get; }

    internal Option<AnalysisDrawLease> TryAcquire() {
        lock (_gate) {
            if (_retired || _users <= 0)
                return None;
            _users++;
            return new AnalysisDrawLease(this);
        }
    }

    internal Option<Fin<AnalysisDrawLease>> TryRecolorAndAcquire(ImmutableArray<double[]> scalars, AnalysisPalette palette, ColorLookup lookup) {
        lock (_gate) {
            if (_retired || _users is not 1)
                return None;
            Fin<Unit> painted = AnalysisMeshOps.PaintMeshes(Meshes, scalars, Buffers, lookup);
            if (painted.IsFail)
                return Some<Fin<AnalysisDrawLease>>((Error)painted);
            Palette = palette;
            _users++;
            return Some<Fin<AnalysisDrawLease>>(new AnalysisDrawLease(this));
        }
    }

    internal void Retire() {
        bool dispose;
        lock (_gate) {
            if (_retired)
                return;
            _retired = true;
            _users--;
            dispose = _users is 0;
        }

        if (dispose)
            DisposeMeshes();
    }

    internal void Release() {
        bool dispose;
        lock (_gate) {
            _users--;
            dispose = _retired && _users is 0;
        }

        if (dispose)
            DisposeMeshes();
    }

    private void DisposeMeshes() {
        foreach (Mesh mesh in Meshes)
            mesh.Dispose();
    }
}

public sealed class AnalysisPrepared {
    private readonly Lock _gate = new();
    private readonly ImmutableArray<Mesh> _topology;
    private int _users = 1;
    private bool _retired;

    internal AnalysisPrepared(
        AnalysisMeshKey key, ImmutableArray<Mesh> topology, ImmutableArray<double[]> scalars, BoundingBox bounds, AnalysisFieldStats stats, LengthUnit units) {
        Key = key;
        _topology = topology;
        Scalars = scalars;
        Bounds = bounds;
        Stats = stats;
        Units = units;
    }

    public AnalysisMeshKey Key { get; }
    public BoundingBox Bounds { get; }
    public AnalysisFieldStats Stats { get; }
    public LengthUnit Units { get; }
    public int PartCount => Scalars.Length;

    internal bool HasTopology => !_topology.IsDefaultOrEmpty;
    internal ImmutableArray<double[]> Scalars { get; }

    internal bool MatchesMeshes(ReadOnlySpan<Mesh> targetMeshes) {
        if (targetMeshes.Length != Scalars.Length)
            return false;
        for (int index = 0; index < targetMeshes.Length; index++)
            if (targetMeshes[index] is not { } mesh || mesh.Vertices.Count != Scalars[index].Length)
                return false;
        return true;
    }

    public Fin<Unit> PaintOnto(ReadOnlySpan<Mesh> targetMeshes, ColorLookup lookup) {
        if (targetMeshes.Length != Scalars.Length)
            return Fault.Of(RhinoReason.Mismatched, (targetMeshes.Length, Scalars.Length));
        for (int index = 0; index < targetMeshes.Length; index++) {
            Mesh mesh = targetMeshes[index];
            if (mesh is null)
                return Fault.Of(RhinoReason.Missing, (Key.Geometry.Source, index));
            double[] values = Scalars[index];
            if (mesh.Vertices.Count != values.Length)
                return Fault.Of(RhinoReason.Mismatched, (mesh.Vertices.Count, values.Length));
            if (values.Length is 0)
                continue;
            Color[] colors = new Color[values.Length];
            Fin<Unit> painted = lookup.Paint(values, colors)
                .Bind(_ => Fault.Unless(mesh.VertexColors.SetColors(colors), RhinoReason.Declined, (Key.Geometry.Source, index)));
            if (painted.IsFail)
                return painted;
        }

        return unit;
    }

    public Fin<AnalysisDrawLease> Paint(AnalysisPalette palette) => palette.Compile().Bind(lookup => Paint(palette, lookup));

    public Fin<AnalysisDrawLease> Paint(AnalysisPalette palette, ColorLookup lookup)
        => BuildStorage(palette, lookup).Bind(storage => {
            Option<AnalysisDrawLease> lease = storage.TryAcquire();
            storage.Retire();
            return lease.ToFin(Fault.Of(RhinoReason.Unavailable, Key));
        });

    internal Fin<AnalysisMeshStorage> BuildStorage(AnalysisPalette palette, ColorLookup lookup) {
        ImmutableArray<Mesh> topology;
        lock (_gate) {
            if (_retired || _users <= 0)
                return Fault.Of(RhinoReason.Unavailable, Key);
            _users++;
            topology = _topology;
        }

        try {
            if (topology.IsDefaultOrEmpty)
                return Fault.Of(RhinoReason.Missing, Key);
            Mesh[] copies = new Mesh[topology.Length];
            Color[][] buffers = new Color[topology.Length][];
            return Try.lift(Fin<AnalysisMeshStorage> () => {
                for (int index = 0; index < topology.Length; index++) {
                    Mesh? copy = topology[index].DuplicateMesh();
                    if (copy is null)
                        return Fault.Of(RhinoReason.Declined, (Key, index));
                    copies[index] = copy;
                    buffers[index] = new Color[Scalars[index].Length];
                }

                ImmutableArray<Mesh> owned = [.. copies];
                ImmutableArray<Color[]> colorBuffers = [.. buffers];
                return AnalysisMeshOps.PaintMeshes(owned, Scalars, colorBuffers, lookup)
                    .Map(_ => new AnalysisMeshStorage(Key, palette, owned, colorBuffers, Bounds, Stats));
            }).Run().MapFail(error => {
                AnalysisMeshOps.DisposeRange(copies, copies.Length);
                return error;
            });
        } finally {
            bool dispose;
            lock (_gate) {
                _users--;
                dispose = _retired && _users is 0;
            }

            if (dispose)
                DisposeTopology();
        }
    }

    internal void Retire() {
        bool dispose;
        lock (_gate) {
            if (_retired)
                return;
            _retired = true;
            _users--;
            dispose = _users is 0;
        }

        if (dispose)
            DisposeTopology();
    }

    private void DisposeTopology() {
        foreach (Mesh mesh in _topology)
            mesh.Dispose();
    }
}

public sealed class AnalysisMeshCache : IDisposable {
    private sealed class CachedEntry(AnalysisPrepared prepared, long lastUsed) {
        public AnalysisPrepared Prepared { get; } = prepared;
        public AnalysisMeshStorage? Painted { get; private set; }
        public long LastUsed { get; private set; } = lastUsed;

        public void Touch(long tick) => LastUsed = tick;

        public AnalysisMeshStorage? ReplacePainted(AnalysisMeshStorage next, long tick) {
            AnalysisMeshStorage? prior = Painted;
            Painted = next;
            LastUsed = tick;
            return prior;
        }
    }

    private readonly Lock _gate = new();
    private readonly Dictionary<AnalysisMeshKey, CachedEntry> _entries = [];
    private readonly int _capacity;
    private long _clock;
    private bool _disposed;

    public AnalysisMeshCache(int capacity = 64) {
        ArgumentOutOfRangeException.ThrowIfLessThan(capacity, 1);
        _capacity = capacity;
    }

    public Fin<AnalysisPrepared> Prepare(
        GeometryBase geometry, string request, Func<Mesh, int, Fin<AnalysisSamples>> sample, Option<MeshingParameters> meshing = default, LengthUnit units = default) {
        AnalysisMeshKey key = new(GeometryRevision.Of(geometry, units), MeshingSignature.Of(meshing), request);
        return PrepareCore(key, () => AnalysisMeshOps.Tessellate(geometry, meshing), sample, units, retainTopology: true);
    }

    public Fin<AnalysisPrepared> Prepare(
        RhinoObject obj, string request, Func<Mesh, int, Fin<AnalysisSamples>> sample, Option<MeshingParameters> meshing = default) {
        LengthUnit units = obj.Document?.ModelUnits ?? LengthUnit.None;
        if (meshing.IsSome) {
            AnalysisMeshKey explicitKey = new(GeometryRevision.Of(obj, units), MeshingSignature.Of(meshing), request);
            return PrepareCore(explicitKey, () => AnalysisMeshOps.Tessellate(obj.Geometry, meshing), sample, units, retainTopology: true);
        }

        using MeshingParameters? documentDefault = obj.Document?.GetAnalysisMeshingParameters();
        Option<MeshingParameters> effectiveMeshing = Optional(documentDefault);
        Mesh[] existing = obj.GetMeshes(MeshType.Analysis);
        GeometryRevision revision = existing is { Length: > 0 }
            ? RevisionFor(obj, existing, units)
            : GeometryRevision.Of(obj, units);
        AnalysisMeshKey key = new(revision, MeshingSignature.Of(effectiveMeshing), request);
        return PrepareCore(key, () => {
            if (existing is { Length: > 0 }) {
                Mesh[] copies = new Mesh[existing.Length];
                for (int index = 0; index < existing.Length; index++) {
                    Mesh? copy = existing[index]?.DuplicateMesh();
                    if (copy is null) {
                        AnalysisMeshOps.DisposeRange(copies, index);
                        return Fault.Of(RhinoReason.Declined, (obj.Id, index));
                    }

                    copies[index] = copy;
                }

                return copies;
            }

            return AnalysisMeshOps.Tessellate(obj.Geometry, effectiveMeshing);
        }, sample, units, retainTopology: true, existing is { Length: > 0 } ? existing : null);
    }

    public Fin<AnalysisDrawLease> Acquire(
        GeometryBase geometry, string request, Func<Mesh, int, Fin<AnalysisSamples>> sample, AnalysisPalette palette,
        Option<MeshingParameters> meshing = default, LengthUnit units = default)
        => Prepare(geometry, request, sample, meshing, units).Bind(prepared => Acquire(prepared, palette));

    public Fin<AnalysisDrawLease> Acquire(
        RhinoObject obj, string request, Func<Mesh, int, Fin<AnalysisSamples>> sample, AnalysisPalette palette, Option<MeshingParameters> meshing = default)
        => Prepare(obj, request, sample, meshing).Bind(prepared => Acquire(prepared, palette));

    public Fin<AnalysisDrawLease> Acquire(AnalysisPrepared prepared, AnalysisPalette palette)
        => palette.Compile().Bind(lookup => {
            Option<Fin<AnalysisDrawLease>> hit = None;
            lock (_gate) {
                if (_disposed)
                    return Fault.Of(RhinoReason.Unavailable, nameof(AnalysisMeshCache));
                if (_entries.TryGetValue(prepared.Key, out CachedEntry? entry)) {
                    entry.Touch(++_clock);
                    if (entry.Painted is { } existing)
                        hit = (existing.Palette == palette ? existing.TryAcquire().Map(static Fin<AnalysisDrawLease> (lease) => lease) : None)
                            | existing.TryRecolorAndAcquire(prepared.Scalars, palette, lookup);
                }
            }

            return hit.IfNone(() => prepared.BuildStorage(palette, lookup).Bind(fresh => {
                AnalysisMeshStorage? stale = null;
                Option<AnalysisDrawLease> lease;
                lock (_gate) {
                    if (_disposed) {
                        fresh.Retire();
                        return Fault.Of(RhinoReason.Unavailable, nameof(AnalysisMeshCache));
                    }

                    lease = fresh.TryAcquire();
                    if (lease.IsNone) {
                        fresh.Retire();
                        return Fault.Of(RhinoReason.Unavailable, prepared.Key);
                    }

                    if (_entries.TryGetValue(prepared.Key, out CachedEntry? entry))
                        stale = entry.ReplacePainted(fresh, ++_clock);
                    else
                        fresh.Retire();
                }

                stale?.Retire();
                return lease.ToFin(Fault.Of(RhinoReason.Unavailable, prepared.Key));
            }));
        });

    public Fin<Unit> PaintExisting(
        RhinoObject obj, Mesh[] targetMeshes, string request, Func<Mesh, int, Fin<AnalysisSamples>> sample, ColorLookup lookup, Option<MeshingParameters> meshing = default) {
        LengthUnit units = obj.Document?.ModelUnits ?? LengthUnit.None;
        using MeshingParameters? documentDefault = meshing.IsNone ? obj.Document?.GetAnalysisMeshingParameters() : null;
        Option<MeshingParameters> effectiveMeshing = meshing.IsSome ? meshing : Optional(documentDefault);
        AnalysisMeshKey key = new(RevisionFor(obj, targetMeshes, units), MeshingSignature.Of(effectiveMeshing), request);
        return PrepareCore(key, () => targetMeshes, sample, units, retainTopology: false, targetMeshes)
            .Bind(prepared => prepared.PaintOnto(targetMeshes, lookup));
    }

    public void Invalidate(Guid objectId) => RemoveWhere(key => key.Geometry.Source.Exists(source => source.ObjectId == objectId));

    public void InvalidateDocument(uint documentSerial) => RemoveWhere(key => key.Geometry.Source.Exists(source => source.DocumentSerial == documentSerial));

    public void Clear() => RemoveWhere(static _ => true);

    public void Dispose() {
        List<CachedEntry> retired;
        lock (_gate) {
            if (_disposed)
                return;
            _disposed = true;
            retired = [.. _entries.Values];
            _entries.Clear();
        }

        foreach (CachedEntry entry in retired) {
            entry.Painted?.Retire();
            entry.Prepared.Retire();
        }
    }

    private static GeometryRevision RevisionFor(RhinoObject obj, Mesh[] meshes, LengthUnit units) {
        GeometryRevision baseRevision = GeometryRevision.Of(obj, units);
        int vertices = 0;
        int faces = 0;
        uint meshCrc = baseRevision.DataCrc;
        for (int index = 0; index < meshes.Length; index++)
            if (meshes[index] is { } mesh) {
                vertices += mesh.Vertices.Count;
                faces += mesh.Faces.Count;
                meshCrc = mesh.DataCRC(meshCrc);
            }

        return baseRevision with { DataCrc = meshCrc, PartCount = meshes.Length, VertexCount = vertices, FaceCount = faces };
    }

    private Fin<AnalysisPrepared> PrepareCore(
        AnalysisMeshKey key, Func<Fin<Mesh[]>> buildMeshes, Func<Mesh, int, Fin<AnalysisSamples>> sample, LengthUnit units, bool retainTopology, Mesh[]? expectedMeshes = null) {
        lock (_gate) {
            if (_disposed)
                return Fault.Of(RhinoReason.Unavailable, nameof(AnalysisMeshCache));
            if (_entries.TryGetValue(key, out CachedEntry? existing)
                && (!retainTopology || existing.Prepared.HasTopology)
                && (expectedMeshes is null || existing.Prepared.MatchesMeshes(expectedMeshes))) {
                existing.Touch(++_clock);
                return existing.Prepared;
            }
        }

        return buildMeshes().Bind<AnalysisPrepared>(meshes => {
            double[][] results = new double[meshes.Length][];
            for (int index = 0; index < meshes.Length; index++) {
                Mesh mesh = meshes[index];
                if (mesh is null) {
                    if (retainTopology)
                        AnalysisMeshOps.DisposeRange(meshes, meshes.Length);
                    return Fault.Of(RhinoReason.Missing, index);
                }

                Fin<double[]> measuredPart = sample(mesh, index).Bind(Fin<double[]> (field) => {
                    double unitScale = field.Units
                        .Filter(source => !LengthUnit.IsNone(in source) && !LengthUnit.IsNone(in units))
                        .Map(source => LengthUnit.Scale(in source, in units))
                        .IfNone(1d);
                    int vertexCount = mesh.Vertices.Count;
                    if (vertexCount is 0)
                        return System.Array.Empty<double>();

                    double[] scratch = ArrayPool<double>.Shared.Rent(vertexCount);
                    try {
                        return field.Fill(mesh, index, scratch.AsSpan(0, vertexCount), unitScale)
                            .Map(_ => scratch.AsSpan(0, vertexCount).ToArray());
                    } finally {
                        ArrayPool<double>.Shared.Return(scratch);
                    }
                });
                if (measuredPart.IsFail) {
                    if (retainTopology)
                        AnalysisMeshOps.DisposeRange(meshes, meshes.Length);
                    return (Error)measuredPart;
                }

                results[index] = measuredPart.IfFail(static _ => []);
            }

            ImmutableArray<double[]> scalars = [.. results];
            BoundingBox bounds = BoundingBox.Empty;
            foreach (Mesh mesh in meshes)
                bounds = BoundingBox.Union(bounds, mesh.GetBoundingBox(accurate: false));
            (int valid, int missing, int zeros, double min, double max) = scalars.SelectMany(static values => values).Aggregate(
                (Valid: 0, Missing: 0, Zeros: 0, Min: double.PositiveInfinity, Max: double.NegativeInfinity),
                static (stats, value) => RhinoMath.IsValidDouble(value)
                    ? (stats.Valid + 1, stats.Missing, stats.Zeros + (value is 0d ? 1 : 0), double.Min(stats.Min, value), double.Max(stats.Max, value))
                    : stats with { Missing = stats.Missing + 1 });
            AnalysisFieldStats stats = new(valid, missing, zeros, valid > 0 ? Some(new Interval(min, max)) : None);
            AnalysisPrepared created = new(key, retainTopology ? [.. meshes] : [], scalars, bounds, stats, units);
            List<CachedEntry> retired = [];
            AnalysisPrepared returned;
            lock (_gate) {
                if (_disposed) {
                    created.Retire();
                    return Fault.Of(RhinoReason.Unavailable, nameof(AnalysisMeshCache));
                }

                if (_entries.TryGetValue(key, out CachedEntry? existing)
                    && (!created.HasTopology || existing.Prepared.HasTopology)
                    && (expectedMeshes is null || existing.Prepared.MatchesMeshes(expectedMeshes))) {
                    existing.Touch(++_clock);
                    returned = existing.Prepared;
                    created.Retire();
                } else {
                    if (_entries.TryGetValue(key, out CachedEntry? replaced))
                        retired.Add(replaced);
                    _entries[key] = new(created, ++_clock);
                    returned = created;
                    while (_entries.Count > _capacity) {
                        AnalysisMeshKey? oldestKey = null;
                        long oldestUse = long.MaxValue;
                        foreach (KeyValuePair<AnalysisMeshKey, CachedEntry> pair in _entries)
                            if (pair.Value.LastUsed < oldestUse) {
                                oldestUse = pair.Value.LastUsed;
                                oldestKey = pair.Key;
                            }

                        if (oldestKey is null)
                            break;
                        retired.Add(_entries[oldestKey]);
                        _entries.Remove(oldestKey);
                    }
                }
            }

            foreach (CachedEntry drop in retired) {
                drop.Painted?.Retire();
                drop.Prepared.Retire();
            }

            return returned;
        });
    }

    private void RemoveWhere(Func<AnalysisMeshKey, bool> predicate) {
        List<CachedEntry> removed = [];
        lock (_gate) {
            AnalysisMeshKey[] keys = [.. _entries.Keys.Where(predicate)];
            foreach (AnalysisMeshKey key in keys) {
                removed.Add(_entries[key]);
                _entries.Remove(key);
            }
        }

        foreach (CachedEntry entry in removed) {
            entry.Painted?.Retire();
            entry.Prepared.Retire();
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class AnalysisMeshOps {
    internal static Fin<Mesh[]> Tessellate(GeometryBase geometry, Option<MeshingParameters> meshing)
        => geometry switch {
            Mesh mesh => Optional(mesh.DuplicateMesh())
                .Map(static Mesh[] (copy) => [copy])
                .ToFin(Fault.Of(RhinoReason.Declined, typeof(Mesh))),
            Brep brep => meshing.Match(
                    Some: active => Optional(Mesh.CreateFromBrep(brep, active)),
                    None: () => {
                        using MeshingParameters active = MeshingParameters.DefaultAnalysisMesh;
                        return Optional(Mesh.CreateFromBrep(brep, active));
                    })
                .Filter(static parts => parts.Length > 0)
                .ToFin(Fault.Of(RhinoReason.Declined, typeof(Brep))),
            SubD subd => Optional(meshing.Match(
                    Some: parameters => {
                        using SubDDisplayParameters subdParameters = parameters.SubDDisplayParameters();
                        return Mesh.CreateFromSubD(subd, checked((int)subdParameters.DisplayDensity(subd)));
                    },
                    None: () => Mesh.CreateFromSubD(subd)))
                .Map(static Mesh[] (mesh) => [mesh])
                .ToFin(Fault.Of(RhinoReason.Declined, typeof(SubD))),
            Extrusion extrusion => meshing.IsNone && extrusion.GetMesh(MeshType.Analysis) is { } existing
                ? Optional(existing.DuplicateMesh())
                    .Map(static Mesh[] (copy) => [copy])
                    .ToFin(Fault.Of(RhinoReason.Declined, typeof(Extrusion)))
                : Optional(extrusion.ToBrep(splitKinkyFaces: true))
                    .Bind(brep => {
                        using (brep)
                            return meshing.Match(
                                Some: active => Optional(Mesh.CreateFromBrep(brep, active)),
                                None: () => {
                                    using MeshingParameters active = MeshingParameters.DefaultAnalysisMesh;
                                    return Optional(Mesh.CreateFromBrep(brep, active));
                                });
                    })
                    .Filter(static parts => parts.Length > 0)
                    .ToFin(Fault.Of(RhinoReason.Declined, typeof(Extrusion))),
            Surface surface => meshing.Match(
                    Some: active => Optional(Mesh.CreateFromSurface(surface, active)),
                    None: () => {
                        using MeshingParameters active = MeshingParameters.DefaultAnalysisMesh;
                        return Optional(Mesh.CreateFromSurface(surface, active));
                    })
                .Map(static Mesh[] (built) => [built])
                .ToFin(Fault.Of(RhinoReason.Declined, typeof(Surface))),
            _ => Fault.Of(RhinoReason.Unsupported, geometry.GetType()),
        };

    internal static Fin<Unit> PaintMeshes(ImmutableArray<Mesh> meshes, ImmutableArray<double[]> scalars, ImmutableArray<Color[]> buffers, ColorLookup lookup) {
        if (meshes.Length != scalars.Length || meshes.Length != buffers.Length)
            return Fault.Of(RhinoReason.Mismatched, (meshes.Length, scalars.Length, buffers.Length));
        for (int index = 0; index < meshes.Length; index++) {
            double[] values = scalars[index];
            if (values.Length is 0)
                continue;
            Color[] colors = buffers[index];
            Fin<Unit> painted = lookup.Paint(values, colors)
                .Bind(_ => Fault.Unless(meshes[index].VertexColors.SetColors(colors), RhinoReason.Declined, index));
            if (painted.IsFail)
                return painted;
        }

        return unit;
    }

    internal static void DisposeRange(Mesh[] meshes, int count) {
        for (int index = 0; index < count; index++)
            meshes[index]?.Dispose();
    }
}
