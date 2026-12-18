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
        Some(CurvatureStyle.GaussianCurvature));

    public static readonly CurvatureQuantity SignedMean = new(
        orientationDependent: true,
        static (curvature, flip) => flip ? -curvature.Mean : curvature.Mean,
        Some(CurvatureStyle.MeanCurvature));

    public static readonly CurvatureQuantity UnsignedMean = new(
        orientationDependent: false,
        static (curvature, _) => double.Abs(curvature.Mean),
        Some(CurvatureStyle.MeanCurvature));

    public static readonly CurvatureQuantity MinimumPrincipal = new(
        orientationDependent: true,
        static (curvature, flip) => flip ? -curvature.MaximumPrincipalCurvature : curvature.MinimumPrincipalCurvature,
        None);

    public static readonly CurvatureQuantity MaximumPrincipal = new(
        orientationDependent: true,
        static (curvature, flip) => flip ? -curvature.MinimumPrincipalCurvature : curvature.MaximumPrincipalCurvature,
        None);

    public static readonly CurvatureQuantity MinimumRadius = new(
        orientationDependent: false,
        static (curvature, _) => curvature.MinimumRadius,
        Some(CurvatureStyle.MinRadiusOfCurvature));

    public static readonly CurvatureQuantity MaximumRadius = new(
        orientationDependent: false,
        static (curvature, _) => curvature.MaximumRadius,
        Some(CurvatureStyle.MaxRadiusOfCurvature));

    public bool OrientationDependent { get; }

    internal Option<CurvatureStyle> Approximation { get; }

    [UseDelegateFromConstructor]
    private partial double Read(SurfaceCurvature curvature, bool flipOrientation);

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
        => Conversions.Known(style).Map(static known => known switch {
            CurvatureStyle.GaussianCurvature => Gaussian,
            CurvatureStyle.MeanCurvature => UnsignedMean,
            CurvatureStyle.MinRadiusOfCurvature => MinimumRadius,
            CurvatureStyle.MaxRadiusOfCurvature => MaximumRadius,
        });

    internal Fin<Unit> Measure(Mesh mesh, bool flipOrientation, Span<double> destination) {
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
        return Approximation.Match(
            Some: style => {
                if (!mesh.ComputeCurvatureApproximation((int)style, out double[] raw) || raw.Length != count)
                    return Fault.Of(RhinoReason.Declined, (style, count));
                for (int index = 0; index < count; index++) {
                    double value = raw[index];
                    destination[index] = !RhinoMath.IsValidDouble(value)
                        ? double.NaN
                        : this == SignedMean ? (flipOrientation ? value : -value)
                        : this == UnsignedMean ? double.Abs(value)
                        : value;
                }
                return Fin.Succ(unit);
            },
            None: () => {
                if (!mesh.ComputeCurvatureApproximation((int)CurvatureStyle.GaussianCurvature, out double[] gaussian)
                    || !mesh.ComputeCurvatureApproximation((int)CurvatureStyle.MeanCurvature, out double[] mean)
                    || gaussian.Length != count || mean.Length != count)
                    return Fault.Of(RhinoReason.Declined, (this, count));
                bool minimum = this == MinimumPrincipal;
                for (int index = 0; index < count; index++) {
                    double k = gaussian[index];
                    double rawMean = mean[index];
                    if (!RhinoMath.IsValidDouble(k) || !RhinoMath.IsValidDouble(rawMean))
                        continue;
                    double h = flipOrientation ? rawMean : -rawMean;
                    double discriminant = double.Sqrt(double.Max(0d, h * h - k));
                    destination[index] = minimum ? h - discriminant : h + discriminant;
                }
                return Fin.Succ(unit);
            });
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
    uint DocumentSerial,
    Guid ObjectId,
    uint ObjectSerial,
    ObjectType GeometryKind,
    uint DataCrc,
    int PartCount,
    int VertexCount,
    int FaceCount,
    LengthUnit Units) {
    public static GeometryRevision Of(RhinoObject obj, Option<LengthUnit> units = default) {
        GeometryBase geometry = obj.Geometry;
        (int parts, int vertices, int faces) = Counts(geometry);
        return new(
            Conversions.Unset(Conversions.Serial(obj.Document)),
            obj.Id,
            obj.RuntimeSerialNumber,
            geometry.ObjectType,
            geometry.DataCRC(0u),
            parts,
            vertices,
            faces,
            units.IfNone(() => obj.Document?.ModelUnits ?? LengthUnit.None));
    }

    public static GeometryRevision Of(GeometryBase geometry, LengthUnit units = default) {
        (int parts, int vertices, int faces) = Counts(geometry);
        return new(0u, Guid.Empty, 0u, geometry.ObjectType, geometry.DataCRC(0u), parts, vertices, faces, units);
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
    internal static AnalysisFieldStats Of(ImmutableArray<double[]> parts) {
        int valid = 0;
        int missing = 0;
        int zeros = 0;
        double min = double.PositiveInfinity;
        double max = double.NegativeInfinity;
        foreach (double[] values in parts)
            foreach (double value in values)
                if (RhinoMath.IsValidDouble(value)) {
                    valid++;
                    if (value == 0d)
                        zeros++;
                    min = double.Min(min, value);
                    max = double.Max(max, value);
                } else
                    missing++;
        return new(valid, missing, zeros, valid > 0 ? Some(new Interval(min, max)) : None);
    }
}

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

        return this switch {
            Vertex { Values: var raw } => CopyVertices(raw.Span, destination, factor),
            VertexOptions { Values: var values } => CopyVertexOptions(values, destination, factor),
            TopologyVertex { Values: var raw } => CopyTopologyVertices(mesh, raw.Span, destination, factor),
            TopologyVertexOptions { Values: var values } => CopyTopologyVertexOptions(mesh, values, destination, factor),
            Face { Values: var raw } => ProjectFaces(mesh, raw.Length, raw.Span.Length, i => Conversions.Present(raw.Span[i]), destination, factor),
            FaceOptions { Values: var values } => ProjectFaces(mesh, values.Count, values.Count, i => values[i].Filter(RhinoMath.IsValidDouble), destination, factor),
            Curvature { Values: var values, Quantity: var quantity, FlipOrientation: var flip } => CopyCurvature(values, quantity, flip, destination, factor),
            MeshCurvature { Quantity: var quantity, FlipOrientation: var flip } => quantity.Measure(mesh, flip, destination).Map(_ => Rescale(destination, factor)),
            Components { Values: var values } => ProjectComponents(mesh, partIndex, values, destination, factor),
            Computed { Measure: var measure } => Try.lift(() => measure(mesh, partIndex, destination)).Run().Map(_ => Rescale(destination, factor)),
        };
    }

    private static Fin<Unit> CopyVertices(ReadOnlySpan<double> source, Span<double> destination, double factor) {
        if (source.Length != destination.Length)
            return Fault.Of(RhinoReason.Mismatched, (source.Length, destination.Length));
        for (int index = 0; index < destination.Length; index++)
            destination[index] = Scaled(source[index], factor);
        return unit;
    }

    private static Fin<Unit> CopyVertexOptions(Seq<Option<double>> source, Span<double> destination, double factor) {
        if (source.Count != destination.Length)
            return Fault.Of(RhinoReason.Mismatched, (source.Count, destination.Length));
        for (int index = 0; index < destination.Length; index++)
            destination[index] = source[index].Filter(RhinoMath.IsValidDouble).Map(value => value * factor).IfNone(double.NaN);
        return unit;
    }

    private static Fin<Unit> CopyTopologyVertices(Mesh mesh, ReadOnlySpan<double> source, Span<double> destination, double factor) {
        int topologyCount = mesh.TopologyVertices.Count;
        if (source.Length != topologyCount)
            return Fault.Of(RhinoReason.Mismatched, (source.Length, topologyCount));
        for (int index = 0; index < destination.Length; index++) {
            int topology = mesh.TopologyVertices.TopologyVertexIndex(index);
            destination[index] = topology >= 0 && topology < source.Length ? Scaled(source[topology], factor) : double.NaN;
        }
        return unit;
    }

    private static Fin<Unit> CopyTopologyVertexOptions(Mesh mesh, Seq<Option<double>> source, Span<double> destination, double factor) {
        int topologyCount = mesh.TopologyVertices.Count;
        if (source.Count != topologyCount)
            return Fault.Of(RhinoReason.Mismatched, (source.Count, topologyCount));
        for (int index = 0; index < destination.Length; index++) {
            int topology = mesh.TopologyVertices.TopologyVertexIndex(index);
            destination[index] = topology >= 0 && topology < source.Count
                ? source[topology].Filter(RhinoMath.IsValidDouble).Map(value => value * factor).IfNone(double.NaN)
                : double.NaN;
        }
        return unit;
    }

    private static Fin<Unit> CopyCurvature(Seq<Option<SurfaceCurvature>> source, CurvatureQuantity quantity, bool flip, Span<double> destination, double factor) {
        if (source.Count != destination.Length)
            return Fault.Of(RhinoReason.Mismatched, (source.Count, destination.Length));
        for (int index = 0; index < destination.Length; index++)
            destination[index] = source[index].Bind(curvature => quantity.Sample(curvature, flip)).Map(value => value * factor).IfNone(double.NaN);
        return unit;
    }

    private static Fin<Unit> ProjectFaces(Mesh mesh, int sourceCount, int checkedCount, Func<int, Option<double>> sample, Span<double> destination, double factor) {
        int faceCount = mesh.Faces.Count;
        if (sourceCount != faceCount || checkedCount != faceCount)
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
                destination[vertex] = counts[vertex] > 0 ? (sums[vertex] / counts[vertex]) * factor : double.NaN;
            return unit;
        } finally {
            ArrayPool<double>.Shared.Return(sums);
            ArrayPool<int>.Shared.Return(counts);
        }
    }

    private static Fin<Unit> ProjectComponents(Mesh mesh, int partIndex, HashMap<ComponentIndex, Option<double>> values, Span<double> destination, double factor) {
        int vertexCount = destination.Length;
        Option<double> partValue = values.Find(new ComponentIndex(ComponentIndexType.BrepFace, partIndex)).Bind(identity).Filter(RhinoMath.IsValidDouble);
        if (partValue.IsSome) {
            double scaled = partValue.IfNone(double.NaN) * factor;
            destination.Fill(scaled);
        }
        int faceCount = mesh.Faces.Count;
        bool hasFaces = values.Keys.Any(static key => key.ComponentIndexType is ComponentIndexType.MeshFace);
        if (hasFaces && faceCount > 0) {
            double[] sums = ArrayPool<double>.Shared.Rent(vertexCount);
            int[] counts = ArrayPool<int>.Shared.Rent(vertexCount);
            try {
                sums.AsSpan(0, vertexCount).Clear();
                counts.AsSpan(0, vertexCount).Clear();
                for (int faceIndex = 0; faceIndex < faceCount; faceIndex++)
                    if (values.Find(new ComponentIndex(ComponentIndexType.MeshFace, faceIndex)).Bind(identity).Filter(RhinoMath.IsValidDouble) is { IsSome: true } found) {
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
                        destination[vertex] = (sums[vertex] / counts[vertex]) * factor;
            } finally {
                ArrayPool<double>.Shared.Return(sums);
                ArrayPool<int>.Shared.Return(counts);
            }
        }
        bool hasTopology = values.Keys.Any(static key => key.ComponentIndexType is ComponentIndexType.MeshTopologyVertex);
        bool hasVertex = values.Keys.Any(static key => key.ComponentIndexType is ComponentIndexType.MeshVertex);
        if (hasTopology || hasVertex)
            for (int vertex = 0; vertex < vertexCount; vertex++) {
                if (hasTopology) {
                    int topology = mesh.TopologyVertices.TopologyVertexIndex(vertex);
                    if (topology >= 0
                        && values.Find(new ComponentIndex(ComponentIndexType.MeshTopologyVertex, topology)).Bind(identity).Filter(RhinoMath.IsValidDouble) is { IsSome: true } topoValue)
                        destination[vertex] = topoValue.IfNone(double.NaN) * factor;
                }
                if (hasVertex
                    && values.Find(new ComponentIndex(ComponentIndexType.MeshVertex, vertex)).Bind(identity).Filter(RhinoMath.IsValidDouble) is { IsSome: true } vertexValue)
                    destination[vertex] = vertexValue.IfNone(double.NaN) * factor;
            }
        return unit;
    }

    private static void Accumulate(double[] sums, int[] counts, int limit, int vertex, double value) {
        if ((uint)vertex < (uint)limit) {
            sums[vertex] += value;
            counts[vertex]++;
        }
    }

    private static double Scaled(double value, double factor) => RhinoMath.IsValidDouble(value) ? value * factor : double.NaN;

    private static Unit Rescale(Span<double> values, double factor) {
        for (int index = 0; index < values.Length; index++)
            values[index] = Scaled(values[index], factor);
        return unit;
    }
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

    private AnalysisMeshStorage Active => _storage ?? throw new ObjectDisposedException(nameof(AnalysisDrawLease));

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

    internal bool TryAcquire(out AnalysisDrawLease? lease) {
        lock (_gate) {
            if (_retired || _users <= 0) {
                lease = null;
                return false;
            }
            _users++;
            lease = new AnalysisDrawLease(this);
            return true;
        }
    }

    internal bool TryRecolorInPlace(ImmutableArray<double[]> scalars, AnalysisPalette palette, ColorLookup lookup, out Fin<Unit> outcome) {
        lock (_gate) {
            if (_retired || _users != 1) {
                outcome = unit;
                return false;
            }
            outcome = AnalysisMeshOps.PaintMeshes(Meshes, scalars, Buffers, lookup);
            if (outcome.IsSucc)
                Palette = palette;
            return true;
        }
    }

    internal void Retire() {
        bool dispose;
        lock (_gate) {
            if (_retired)
                return;
            _retired = true;
            _users--;
            dispose = _users == 0;
        }
        if (dispose)
            DisposeMeshes();
    }

    internal void Release() {
        bool dispose;
        lock (_gate) {
            _users--;
            dispose = _retired && _users == 0;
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

    internal ImmutableArray<double[]> Scalars { get; }

    public Fin<Unit> PaintOnto(Mesh[] targetMeshes, ColorLookup lookup) {
        if (targetMeshes.Length != Scalars.Length)
            return Fault.Of(RhinoReason.Mismatched, (targetMeshes.Length, Scalars.Length));
        for (int index = 0; index < targetMeshes.Length; index++) {
            Mesh mesh = targetMeshes[index];
            if (mesh is null)
                return Fault.Of(RhinoReason.Missing, (Key.Geometry.ObjectId, index));
            double[] values = Scalars[index];
            if (mesh.Vertices.Count != values.Length)
                return Fault.Of(RhinoReason.Mismatched, (mesh.Vertices.Count, values.Length));
            if (values.Length is 0)
                continue;
            Color[] colors = new Color[values.Length];
            Fin<Unit> painted = lookup.Paint(values, colors)
                .Bind(_ => Fault.Unless(mesh.VertexColors.SetColors(colors), RhinoReason.Declined, (Key.Geometry.ObjectId, index)));
            if (painted.IsFail)
                return painted;
        }
        return unit;
    }

    public Fin<AnalysisDrawLease> Paint(AnalysisPalette palette)
        => palette.Compile().Bind(lookup => Paint(palette, lookup));

    internal Fin<AnalysisDrawLease> Paint(AnalysisPalette palette, ColorLookup lookup)
        => BuildStorage(palette, lookup).Bind(storage => {
            if (!storage.TryAcquire(out AnalysisDrawLease? lease)) {
                storage.Retire();
                return Fault.Of(RhinoReason.Unavailable, Key);
            }
            storage.Retire();
            return Fin.Succ(lease!);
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
            int copied = 0;
            try {
                for (int index = 0; index < topology.Length; index++) {
                    Mesh? copy = topology[index].DuplicateMesh();
                    if (copy is null) {
                        AnalysisMeshOps.DisposeRange(copies, copied);
                        return Fault.Of(RhinoReason.Declined, (Key, index));
                    }
                    copies[copied++] = copy;
                    buffers[index] = new Color[Scalars[index].Length];
                }
                ImmutableArray<Mesh> owned = [.. copies];
                ImmutableArray<Color[]> colorBuffers = [.. buffers];
                return AnalysisMeshOps.PaintMeshes(owned, Scalars, colorBuffers, lookup)
                    .Map(_ => new AnalysisMeshStorage(Key, palette, owned, colorBuffers, Bounds, Stats))
                    .MapFail(error => {
                        AnalysisMeshOps.DisposeRange(copies, copied);
                        return error;
                    });
            } catch (Exception exception) {
                AnalysisMeshOps.DisposeRange(copies, copied);
                return Error.New(exception);
            }
        } finally {
            Release();
        }
    }

    internal void Retire() {
        bool dispose;
        lock (_gate) {
            if (_retired)
                return;
            _retired = true;
            _users--;
            dispose = _users == 0;
        }
        if (dispose)
            DisposeTopology();
    }

    private void Release() {
        bool dispose;
        lock (_gate) {
            _users--;
            dispose = _retired && _users == 0;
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
    private sealed class CachedEntry(AnalysisPrepared prepared) {
        public AnalysisPrepared Prepared { get; } = prepared;
        public AnalysisMeshStorage? Painted { get; set; }
        public long LastUsed { get; set; }
    }

    private readonly Lock _gate = new();
    private readonly Dictionary<AnalysisMeshKey, CachedEntry> _entries = [];
    private readonly int _capacity;
    private long _clock;
    private bool _disposed;

    public AnalysisMeshCache(int capacity = 64) {
        if (capacity < 1)
            throw new ArgumentOutOfRangeException(nameof(capacity));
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
        AnalysisMeshKey key = new(GeometryRevision.Of(obj, units), MeshingSignature.Of(meshing), request);
        return PrepareCore(key, () => AnalysisMeshOps.Tessellate(obj, meshing), sample, units, retainTopology: true);
    }

    public Fin<AnalysisDrawLease> Acquire(
        GeometryBase geometry, string request, Func<Mesh, int, Fin<AnalysisSamples>> sample, AnalysisPalette palette,
        Option<MeshingParameters> meshing = default, LengthUnit units = default)
        => Prepare(geometry, request, sample, meshing, units).Bind(prepared => Acquire(prepared, palette));

    public Fin<AnalysisDrawLease> Acquire(
        RhinoObject obj, string request, Func<Mesh, int, Fin<AnalysisSamples>> sample, AnalysisPalette palette, Option<MeshingParameters> meshing = default)
        => Prepare(obj, request, sample, meshing).Bind(prepared => Acquire(prepared, palette));

    public Fin<AnalysisDrawLease> Acquire(AnalysisPrepared prepared, AnalysisPalette palette)
        => palette.Compile().Bind(lookup => AcquireCompiled(prepared, palette, lookup));

    public Fin<Unit> PaintExisting(
        RhinoObject obj, Mesh[] targetMeshes, string request, Func<Mesh, int, Fin<AnalysisSamples>> sample, ColorLookup lookup, Option<MeshingParameters> meshing = default) {
        LengthUnit units = obj.Document?.ModelUnits ?? LengthUnit.None;
        AnalysisMeshKey key = new(GeometryRevision.Of(obj, units), MeshingSignature.Of(meshing), request);
        return PrepareCore(key, () => Fin.Succ(targetMeshes), sample, units, retainTopology: false)
            .Bind(prepared => prepared.PaintOnto(targetMeshes, lookup));
    }

    public void Invalidate(Guid objectId) => RemoveWhere(key => key.Geometry.ObjectId == objectId);

    public void InvalidateDocument(uint documentSerial) => RemoveWhere(key => key.Geometry.DocumentSerial == documentSerial);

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

    private Fin<AnalysisPrepared> PrepareCore(
        AnalysisMeshKey key, Func<Fin<Mesh[]>> buildMeshes, Func<Mesh, int, Fin<AnalysisSamples>> sample, LengthUnit units, bool retainTopology) {
        lock (_gate) {
            if (_disposed)
                return Fault.Of(RhinoReason.Unavailable, nameof(AnalysisMeshCache));
            if (_entries.TryGetValue(key, out CachedEntry? existing) && (!retainTopology || existing.Prepared.PartCount > 0)) {
                existing.LastUsed = ++_clock;
                return existing.Prepared;
            }
        }
        return buildMeshes().Bind(meshes => {
            Fin<ImmutableArray<double[]>> measured = AnalysisMeshOps.MeasureAll(meshes, sample, units);
            if (measured.IsFail) {
                if (retainTopology)
                    AnalysisMeshOps.DisposeRange(meshes, meshes.Length);
                return (Error)measured;
            }
            ImmutableArray<double[]> scalars = measured.IfFail([]);
            BoundingBox bounds = BoundingBox.Empty;
            foreach (Mesh mesh in meshes)
                if (mesh is not null)
                    bounds = BoundingBox.Union(bounds, mesh.GetBoundingBox(accurate: false));
            AnalysisPrepared created = new(
                key,
                retainTopology ? [.. meshes] : [],
                scalars,
                bounds,
                AnalysisFieldStats.Of(scalars),
                units);
            return StorePrepared(key, created);
        });
    }

    private Fin<AnalysisPrepared> StorePrepared(AnalysisMeshKey key, AnalysisPrepared created) {
        List<CachedEntry>? evicted = null;
        AnalysisPrepared returned;
        lock (_gate) {
            if (_disposed) {
                created.Retire();
                return Fault.Of(RhinoReason.Unavailable, nameof(AnalysisMeshCache));
            }
            if (_entries.TryGetValue(key, out CachedEntry? existing)) {
                existing.LastUsed = ++_clock;
                returned = existing.Prepared;
                created.Retire();
            } else {
                CachedEntry entry = new(created) { LastUsed = ++_clock };
                _entries[key] = entry;
                returned = created;
                if (_entries.Count > _capacity)
                    evicted = CollectEvictions();
            }
        }
        if (evicted is not null)
            foreach (CachedEntry drop in evicted) {
                drop.Painted?.Retire();
                drop.Prepared.Retire();
            }
        return returned;
    }

    private Fin<AnalysisDrawLease> AcquireCompiled(AnalysisPrepared prepared, AnalysisPalette palette, ColorLookup lookup) {
        AnalysisMeshStorage? stale = null;
        lock (_gate) {
            if (_disposed)
                return Fault.Of(RhinoReason.Unavailable, nameof(AnalysisMeshCache));
            if (_entries.TryGetValue(prepared.Key, out CachedEntry? entry)) {
                entry.LastUsed = ++_clock;
                if (entry.Painted is { } existing) {
                    if (existing.Palette == palette && existing.TryAcquire(out AnalysisDrawLease? reused))
                        return reused!;
                    if (existing.TryRecolorInPlace(prepared.Scalars, palette, lookup, out Fin<Unit> recolored))
                        return recolored.Bind(_ => existing.TryAcquire(out AnalysisDrawLease? lease)
                            ? Fin.Succ(lease!)
                            : Fault.Of(RhinoReason.Unavailable, prepared.Key));
                }
            }
        }
        return prepared.BuildStorage(palette, lookup).Bind(fresh => {
            AnalysisDrawLease? lease;
            lock (_gate) {
                if (_disposed) {
                    fresh.Retire();
                    return Fault.Of(RhinoReason.Unavailable, nameof(AnalysisMeshCache));
                }
                if (!fresh.TryAcquire(out lease)) {
                    fresh.Retire();
                    return Fault.Of(RhinoReason.Unavailable, prepared.Key);
                }
                if (_entries.TryGetValue(prepared.Key, out CachedEntry? entry)) {
                    stale = entry.Painted;
                    entry.Painted = fresh;
                    entry.LastUsed = ++_clock;
                } else
                    fresh.Retire();
            }
            stale?.Retire();
            return Fin.Succ(lease!);
        });
    }

    private List<CachedEntry> CollectEvictions() {
        List<CachedEntry> dropped = [];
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
            dropped.Add(_entries[oldestKey]);
            _entries.Remove(oldestKey);
        }
        return dropped;
    }

    private void RemoveWhere(Func<AnalysisMeshKey, bool> predicate) {
        List<CachedEntry> removed = [];
        lock (_gate) {
            List<AnalysisMeshKey> keys = [.. _entries.Keys.Where(predicate)];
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
    internal static Fin<Mesh[]> Tessellate(RhinoObject obj, Option<MeshingParameters> meshing) {
        if (meshing.IsNone) {
            Mesh[] existing = obj.GetMeshes(MeshType.Analysis);
            if (existing is { Length: > 0 })
                return DuplicateAll(existing, obj.Id);
        }
        using MeshingParameters? documentDefault = meshing.IsNone ? obj.Document?.GetAnalysisMeshingParameters() : null;
        return Tessellate(obj.Geometry, meshing | Optional(documentDefault));
    }

    internal static Fin<Mesh[]> Tessellate(GeometryBase geometry, Option<MeshingParameters> meshing) {
        using MeshingParameters? fallback = meshing.IsNone ? MeshingParameters.DefaultAnalysisMesh : null;
        MeshingParameters active = meshing.IfNone(() => fallback!);
        return geometry switch {
            Mesh mesh => Optional(mesh.DuplicateMesh())
                .Map(static copy => new[] { copy })
                .ToFin(Fault.Of(RhinoReason.Declined, typeof(Mesh))),
            Brep brep => Optional(Mesh.CreateFromBrep(brep, active))
                .Filter(static parts => parts.Length > 0)
                .ToFin(Fault.Of(RhinoReason.Declined, typeof(Brep))),
            Surface surface => Optional(Mesh.CreateFromSurface(surface, active))
                .Map(static built => new[] { built })
                .ToFin(Fault.Of(RhinoReason.Declined, typeof(Surface))),
            SubD subd => BuildSubD(subd, meshing),
            Extrusion extrusion => BuildExtrusion(extrusion, meshing, active),
            _ => Fault.Of(RhinoReason.Unsupported, geometry.GetType()),
        };
    }

    internal static Fin<ImmutableArray<double[]>> MeasureAll(Mesh[] meshes, Func<Mesh, int, Fin<AnalysisSamples>> sample, LengthUnit targetUnits) {
        double[][] results = new double[meshes.Length][];
        for (int index = 0; index < meshes.Length; index++) {
            Mesh mesh = meshes[index];
            if (mesh is null)
                return Fault.Of(RhinoReason.Missing, index);
            Fin<AnalysisSamples> sampled = sample(mesh, index);
            if (sampled.IsFail)
                return (Error)sampled;
            AnalysisSamples field = sampled.IfFail(new AnalysisSamples.Vertex(ReadOnlyMemory<double>.Empty));
            double unitScale = field.Units.Match(
                Some: source => !LengthUnit.IsNone(source) && !LengthUnit.IsNone(targetUnits)
                    ? LengthUnit.Scale(in source, in targetUnits)
                    : 1d,
                None: static () => 1d);
            int vertexCount = mesh.Vertices.Count;
            if (vertexCount is 0) {
                results[index] = [];
                continue;
            }
            double[] scratch = ArrayPool<double>.Shared.Rent(vertexCount);
            try {
                Span<double> span = scratch.AsSpan(0, vertexCount);
                Fin<Unit> filled = field.Fill(mesh, index, span, unitScale);
                if (filled.IsFail)
                    return (Error)filled;
                results[index] = span.ToArray();
            } finally {
                ArrayPool<double>.Shared.Return(scratch);
            }
        }
        return [.. results];
    }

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

    private static Fin<Mesh[]> DuplicateAll(Mesh[] source, Guid id) {
        Mesh[] copies = new Mesh[source.Length];
        int copied = 0;
        for (int index = 0; index < source.Length; index++) {
            Mesh? copy = source[index]?.DuplicateMesh();
            if (copy is null) {
                DisposeRange(copies, copied);
                return Fault.Of(RhinoReason.Declined, (id, index));
            }
            copies[copied++] = copy;
        }
        return copies;
    }

    private static Fin<Mesh[]> BuildSubD(SubD subd, Option<MeshingParameters> meshing) {
        Mesh? built = meshing.Match(
            Some: parameters => {
                using SubDDisplayParameters subdParameters = parameters.SubDDisplayParameters();
                return Mesh.CreateFromSubD(subd, checked((int)subdParameters.DisplayDensity(subd)));
            },
            None: () => Mesh.CreateFromSubD(subd));
        return Optional(built).Map(static mesh => new[] { mesh }).ToFin(Fault.Of(RhinoReason.Declined, typeof(SubD)));
    }

    private static Fin<Mesh[]> BuildExtrusion(Extrusion extrusion, Option<MeshingParameters> meshing, MeshingParameters active) {
        if (meshing.IsNone && extrusion.GetMesh(MeshType.Analysis) is { } existing)
            return Optional(existing.DuplicateMesh())
                .Map(static copy => new[] { copy })
                .ToFin(Fault.Of(RhinoReason.Declined, typeof(Extrusion)));
        using Brep? brep = extrusion.ToBrep(splitKinkyFaces: true);
        return brep is null
            ? Fault.Of(RhinoReason.Declined, typeof(Extrusion))
            : Optional(Mesh.CreateFromBrep(brep, active))
                .Filter(static parts => parts.Length > 0)
                .ToFin(Fault.Of(RhinoReason.Declined, typeof(Extrusion)));
    }
}
