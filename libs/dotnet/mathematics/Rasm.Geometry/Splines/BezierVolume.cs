using Rasm.Geometry.Fields;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;

namespace Rasm.Geometry.Splines;

// --- [TYPES] ---------------------------------------------------------------------------

[ComplexValueObject(SkipFactoryMethods = true)]
public sealed partial class BezierVolume {
    public int UDegree { get; }
    public int VDegree { get; }
    public int WDegree { get; }
    public Seq<Vector3D<double>> Controls { get; }

    public Vector3D<double> this[int u, int v, int w] => Controls.AsSpan().AsSpan2D(WDegree + 1, (VDegree + 1) * (UDegree + 1)).GetRowSpan(w).AsSpan2D(VDegree + 1, UDegree + 1)[v, u];

    public Bounds Bounds => Bounds.FiniteExtent(Controls);

    public Vector3D<double> At(Vector3D<double> uvw) {
        int line = UDegree + 1;
        int sheet = line * (VDegree + 1);
        int scratchCount = sheet + line + 1;
        using SpanOwner<Vector3D<double>> rented = scratchCount > 64 ? SpanOwner<Vector3D<double>>.Allocate(scratchCount) : SpanOwner<Vector3D<double>>.Empty;
        Span<Vector3D<double>> scratch = scratchCount > 64 ? rented.Span : stackalloc Vector3D<double>[scratchCount];
        int maxWeights = int.Max(UDegree, int.Max(VDegree, WDegree)) + 1;
        using SpanOwner<double> rentedWeights = maxWeights > 32 ? SpanOwner<double>.Allocate(maxWeights) : SpanOwner<double>.Empty;
        Span<double> weights = maxWeights > 32 ? rentedWeights.Span : stackalloc double[maxWeights];
        return Blend(uvw, scratch, weights);
    }

    public (Vector3D<double> Point, Vector3D<double> Du, Vector3D<double> Dv, Vector3D<double> Dw) Evaluate(Vector3D<double> uvw) {
        int line = UDegree + 1;
        int sheet = line * (VDegree + 1);
        using SpanOwner<Vector3D<double>> scratch = SpanOwner<Vector3D<double>>.Allocate(2 * sheet + 3 * line + 4);
        using SpanOwner<double> weights = SpanOwner<double>.Allocate(2 * (UDegree + 1) + 2 * (VDegree + 1) + 2 * (WDegree + 1));
        int uLen = UDegree + 1;
        int vLen = VDegree + 1;
        int wLen = WDegree + 1;
        Span<double> uW = weights.Span[..uLen];
        Span<double> duW = weights.Span.Slice(uLen, uLen);
        Span<double> vW = weights.Span.Slice(2 * uLen, vLen);
        Span<double> dvW = weights.Span.Slice(2 * uLen + vLen, vLen);
        Span<double> wW = weights.Span.Slice(2 * uLen + 2 * vLen, wLen);
        Span<double> dwW = weights.Span.Slice(2 * uLen + 2 * vLen + wLen, wLen);
        BernsteinBasis.FillWithDerivative(uvw.X, uW, duW);
        BernsteinBasis.FillWithDerivative(uvw.Y, vW, dvW);
        BernsteinBasis.FillWithDerivative(uvw.Z, wW, dwW);
        ReadOnlySpan<Vector3D<double>> raw = Controls.AsSpan();
        Span<Vector3D<double>> acrossW = scratch.Span[..sheet];
        Span<Vector3D<double>> acrossDw = scratch.Span.Slice(sheet, sheet);
        Span<Vector3D<double>> acrossV = scratch.Span.Slice(2 * sheet, line);
        Span<Vector3D<double>> acrossDv = scratch.Span.Slice(2 * sheet + line, line);
        Span<Vector3D<double>> acrossDwV = scratch.Span.Slice(2 * sheet + 2 * line, line);
        Span<Vector3D<double>> results = scratch.Span.Slice(2 * sheet + 3 * line, 4);
        BernsteinBasis.Contract(raw, wW, acrossW);
        BernsteinBasis.Contract(raw, dwW, acrossDw);
        BernsteinBasis.Contract(acrossW, vW, acrossV);
        BernsteinBasis.Contract(acrossW, dvW, acrossDv);
        BernsteinBasis.Contract(acrossDw, vW, acrossDwV);
        BernsteinBasis.Contract(acrossV, uW, results[..1]);
        BernsteinBasis.Contract(acrossV, duW, results.Slice(1, 1));
        BernsteinBasis.Contract(acrossDv, uW, results.Slice(2, 1));
        BernsteinBasis.Contract(acrossDwV, uW, results.Slice(3, 1));
        return (results[0], results[1], results[2], results[3]);
    }

    public Fin<Unit> AtMany(ReadOnlySpan<Vector3D<double>> parameters, Span<Vector3D<double>> destination) {
        int line = UDegree + 1;
        int sheet = line * (VDegree + 1);
        int scratchCount = sheet + line + 1;
        int maxWeights = int.Max(UDegree, int.Max(VDegree, WDegree)) + 1;
        switch (parameters.Length == destination.Length) {
            case false:
                return new GeometryReason.Cardinality<(int, int)>((parameters.Length, destination.Length));
            case true:
                using (SpanOwner<Vector3D<double>> scratch = SpanOwner<Vector3D<double>>.Allocate(scratchCount))
                using (SpanOwner<double> weights = SpanOwner<double>.Allocate(maxWeights))
                    EvaluateRange(parameters, destination, scratch.Span, weights.Span);

                return unit;
        }
    }

    private void EvaluateRange(
        ReadOnlySpan<Vector3D<double>> parameters, Span<Vector3D<double>> destination,
        Span<Vector3D<double>> scratch, Span<double> weights) {
        switch (parameters.Length) {
            case 0:
                return;
            case 1:
                destination[0] = Blend(parameters[0], scratch, weights);
                return;
            default:
                int half = parameters.Length / 2;
                EvaluateRange(parameters[..half], destination[..half], scratch, weights);
                EvaluateRange(parameters[half..], destination[half..], scratch, weights);
                return;
        }
    }

    [MethodShape]
    public static Fin<BezierVolume> Validated(int uDegree, int vDegree, int wDegree, Seq<Vector3D<double>> controls)
        => (guard<Error>((uDegree, vDegree, wDegree) is ( >= 1, >= 1, >= 1), () => new GeometryReason.Range<(int, int, int)>((uDegree, vDegree, wDegree))).ToFin(),
            guard<Error>(controls.Count == ((Int128)uDegree + 1) * (vDegree + 1L) * (wDegree + 1L), () => new GeometryReason.Cardinality<int>(controls.Count)).ToFin(),
            guard<Error>(controls.ForAll(static point => point.IsFinite), () => new GeometryReason.Range<Seq<Vector3D<double>>>(controls)).ToFin())
            .Apply((_, _, _) => new BezierVolume(uDegree, vDegree, wDegree, controls.Strict())).As();

    private Vector3D<double> Blend(Vector3D<double> uvw, Span<Vector3D<double>> scratch, Span<double> weights) {
        int line = UDegree + 1;
        int sheet = line * (VDegree + 1);
        Span<Vector3D<double>> acrossW = scratch[..sheet];
        Span<Vector3D<double>> acrossV = scratch.Slice(sheet, line);
        BernsteinBasis.Blend(Controls.AsSpan(), uvw.Z, weights[..(WDegree + 1)], acrossW);
        BernsteinBasis.Blend(acrossW, uvw.Y, weights[..(VDegree + 1)], acrossV);
        BernsteinBasis.Blend(acrossV, uvw.X, weights[..line], scratch[^1..]);
        return scratch[^1];
    }
}
