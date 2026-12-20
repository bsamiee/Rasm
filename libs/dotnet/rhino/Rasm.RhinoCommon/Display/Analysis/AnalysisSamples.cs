using CommunityToolkit.HighPerformance.Buffers;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.ApplicationSettings;

namespace Rasm.RhinoCommon.Display.Analysis;

// --- [MODELS] --------------------------------------------------------------------------

[SmartEnum]
public sealed partial class CurvatureQuantity {
    public static readonly CurvatureQuantity Gaussian = new(CurvatureStyle.GaussianCurvature, static (curvature, _) => curvature.Gaussian);
    public static readonly CurvatureQuantity SignedMean = new(CurvatureStyle.None, static (curvature, flip) => flip ? -curvature.Mean : curvature.Mean);
    public static readonly CurvatureQuantity UnsignedMean = new(CurvatureStyle.MeanCurvature, static (curvature, _) => double.Abs(curvature.Mean));
    public static readonly CurvatureQuantity MinimumPrincipal = new(CurvatureStyle.None,
        static (curvature, flip) => flip ? -curvature.MaximumPrincipalCurvature : curvature.MinimumPrincipalCurvature);
    public static readonly CurvatureQuantity MaximumPrincipal = new(CurvatureStyle.None,
        static (curvature, flip) => flip ? -curvature.MinimumPrincipalCurvature : curvature.MaximumPrincipalCurvature);
    public static readonly CurvatureQuantity MinimumRadius = new(CurvatureStyle.MinimumCurvature, static (curvature, _) => curvature.MinimumRadius);
    public static readonly CurvatureQuantity MaximumRadius = new(CurvatureStyle.MaximumCurvature, static (curvature, _) => curvature.MaximumRadius);

    private CurvatureStyle Approximation { get; }
    public bool OrientationDependent => Approximation is CurvatureStyle.None;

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
        => Conversions.Known(style).Bind(static known => toSeq(Items)
            .Find(quantity => !quantity.OrientationDependent && quantity.Approximation == known)
            .ToFin(Fault.Of(RhinoReason.Unsupported, known)));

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

        if (OrientationDependent)
            return Fault.Of(RhinoReason.Unsupported, (this, count));
        if (!mesh.ComputeCurvatureApproximation((int)Approximation, out double[] raw) || raw.Length != count)
            return Fault.Of(RhinoReason.Declined, (Approximation, count));
        for (int index = 0; index < count; index++)
            destination[index] = !RhinoMath.IsValidDouble(raw[index]) ? double.NaN : this == UnsignedMean ? double.Abs(raw[index]) : raw[index];
        return unit;
    }
}

public closed record AnalysisSamples {
    public Option<LengthUnit> Units { get; init; }
    public double Scale { get; init; } = 1d;

    public sealed record Indexed(ComponentIndexType Component, ReadOnlyMemory<double> Values) : AnalysisSamples {
        public Indexed(ComponentIndexType component, Seq<Option<double>> samples) : this(component, samples.Map(static value => value.IfNone(double.NaN)).ToArray()) { }

        internal Fin<Unit> ProjectOnto(Mesh mesh, int part, Span<double> target) {
            int? expected = Component switch {
                ComponentIndexType.MeshVertex => target.Length,
                ComponentIndexType.MeshTopologyVertex => mesh.TopologyVertices.Count,
                ComponentIndexType.MeshTopologyEdge => mesh.TopologyEdges.Count,
                ComponentIndexType.MeshFace => mesh.Faces.Count,
                ComponentIndexType.MeshNgon => mesh.Ngons.Count,
                ComponentIndexType.BrepFace => Values.Length,
                _ => null,
            };
            if (expected is null)
                return Fault.Of(RhinoReason.Unsupported, Component);
            if (expected != Values.Length)
                return Fault.Of(RhinoReason.Mismatched, (Component, expected, Values.Length));
            if (Component is ComponentIndexType.BrepFace && (part < 0 || part >= Values.Length))
                return Fault.Of(RhinoReason.OutOfRange, (part, Values.Length));
            if (Component is ComponentIndexType.MeshVertex) {
                Values.Span.CopyTo(target);
                return unit;
            }

            return Project(mesh, part, type => type == Component, (_, index) => Values.Span[index], target);
        }
    }

    public sealed record Curvature(Seq<Option<SurfaceCurvature>> Values, CurvatureQuantity Quantity, bool FlipOrientation = false) : AnalysisSamples;
    public sealed record MeshCurvature(CurvatureQuantity Quantity, bool FlipOrientation = false) : AnalysisSamples;
    public sealed record Components(HashMap<ComponentIndex, Option<double>> Values) : AnalysisSamples;
    public sealed record Computed(Action<Mesh, int, Span<double>> Measure) : AnalysisSamples;

    // --- [PROJECTION]

    public Fin<Unit> Fill(Mesh mesh, int partIndex, Span<double> destination, double unitScale = 1d) {
        int count = mesh.Vertices.Count;
        if (destination.Length != count)
            return Fault.Of(RhinoReason.Mismatched, (count, destination.Length));
        double factor = Scale * unitScale;
        if (Scale <= 0d || unitScale <= 0d || !RhinoMath.IsValidDouble(factor) || factor <= 0d)
            return Fault.Of(RhinoReason.OutOfRange, (Scale, unitScale));
        if (count is 0)
            return unit;

        destination.Fill(double.NaN);
        Fin<Unit> projected = this switch {
            Indexed data => data.ProjectOnto(mesh, partIndex, destination),
            Curvature field => Vertices(field, destination),
            MeshCurvature field => field.Quantity.Measure(mesh, destination, field.FlipOrientation),
            Components field => Project(mesh, partIndex, type => field.Values.Keys.Exists(key => key.ComponentIndexType == type),
                (type, index) => field.Values.Find(new ComponentIndex(type, index)).Bind(identity).IfNone(double.NaN), destination),
            Computed field => Measured(mesh, partIndex, field.Measure, destination),
        };
        if (projected.IsSucc)
            foreach (ref double value in destination) {
                double scaled = value * factor;
                value = RhinoMath.IsValidDouble(value) && RhinoMath.IsValidDouble(scaled) ? scaled : double.NaN;
            }

        return projected;
    }

    private static Fin<Unit> Vertices(Curvature field, Span<double> target) {
        if (field.Values.Count != target.Length)
            return Fault.Of(RhinoReason.Mismatched, (field.Values.Count, target.Length));
        for (int vertex = 0; vertex < target.Length; vertex++)
            target[vertex] = field.Values[vertex].Bind(value => field.Quantity.Sample(value, field.FlipOrientation)).IfNone(double.NaN);
        return unit;
    }

    private static Fin<Unit> Faces(Mesh mesh, Func<int, double> sample, Span<double> target) {
        int count = mesh.Faces.Count;
        using SpanOwner<(double Sum, int Count)> owner = SpanOwner<(double, int)>.Allocate(target.Length, AllocationMode.Clear);
        Span<(double Sum, int Count)> totals = owner.Span;
        for (int index = 0; index < count; index++) {
            double value = sample(index);
            if (!RhinoMath.IsValidDouble(value))
                continue;
            MeshFace face = mesh.Faces[index];
            int corners = face.IsQuad ? 4 : 3;
            for (int corner = 0; corner < corners; corner++) {
                int vertex = face[corner];
                if (vertex < 0 || vertex >= totals.Length)
                    return Fault.Of(RhinoReason.OutOfRange, (index, vertex));
                totals[vertex].Sum += value;
                totals[vertex].Count++;
            }
        }

        for (int vertex = 0; vertex < target.Length; vertex++)
            if (totals[vertex] is { Count: > 0 } total)
                target[vertex] = total.Sum / total.Count;
        return unit;
    }

    private static Fin<Unit> Project(Mesh mesh, int part, Func<ComponentIndexType, bool> has, Func<ComponentIndexType, int, double> read, Span<double> target) {
        bool faces = has(ComponentIndexType.MeshFace);
        bool ngons = has(ComponentIndexType.MeshNgon);
        bool edges = has(ComponentIndexType.MeshTopologyEdge);
        bool topology = has(ComponentIndexType.MeshTopologyVertex);
        bool vertices = has(ComponentIndexType.MeshVertex);
        if (has(ComponentIndexType.BrepFace))
            target.Fill(read(ComponentIndexType.BrepFace, part));
        Fin<Unit> projected = faces || ngons ? Faces(mesh, Face, target) : unit;
        if (projected.IsFail || !(vertices || edges || topology))
            return projected;
        for (int index = 0; index < target.Length; index++) {
            double sample = vertices ? read(ComponentIndexType.MeshVertex, index) : double.NaN;
            if (!RhinoMath.IsValidDouble(sample) && (edges || topology)) {
                int shared = mesh.TopologyVertices.TopologyVertexIndex(index);
                sample = shared < 0 ? double.NaN : Shared(shared);
            }

            if (RhinoMath.IsValidDouble(sample))
                target[index] = sample;
        }

        return unit;

        double Face(int index) {
            double value = faces ? read(ComponentIndexType.MeshFace, index) : double.NaN;
            return !RhinoMath.IsValidDouble(value) && ngons && mesh.Ngons.NgonIndexFromFaceIndex(index) is >= 0 and var ngon
                ? read(ComponentIndexType.MeshNgon, ngon) : value;
        }

        double Shared(int index) {
            double value = topology ? read(ComponentIndexType.MeshTopologyVertex, index) : double.NaN;
            if (RhinoMath.IsValidDouble(value) || !edges)
                return value;
            int count = mesh.TopologyVertices.ConnectedEdgesCount(index);
            double sum = 0d;
            int valid = 0;
            for (int position = 0; position < count; position++) {
                double edge = read(ComponentIndexType.MeshTopologyEdge, mesh.TopologyVertices.ConnectedEdge(index, position));
                if (RhinoMath.IsValidDouble(edge)) {
                    sum += edge;
                    valid++;
                }
            }

            return valid is 0 ? double.NaN : sum / valid;
        }
    }

    private static Fin<Unit> Measured(Mesh mesh, int part, Action<Mesh, int, Span<double>> measure, Span<double> target) {
        using MemoryOwner<double> scratch = MemoryOwner<double>.Allocate(target.Length);
        scratch.Span.Fill(double.NaN);
        Fin<Unit> result = Try.lift(() => measure(mesh, part, scratch.Span)).Run();
        if (result.IsSucc)
            scratch.Span.CopyTo(target);
        return result;
    }

    internal Fin<double[]> ValuesFor(Mesh mesh, int part, LengthUnit units) {
        double factor = Units.Filter(source => !LengthUnit.IsNone(in source) && !LengthUnit.IsNone(in units))
            .Map(source => LengthUnit.Scale(in source, in units)).IfNone(1d);
        double[] values = GC.AllocateUninitializedArray<double>(mesh.Vertices.Count);
        return Fill(mesh, part, values, factor).Map(_ => values);
    }
}
