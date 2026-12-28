using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.Solids;

// --- [TYPES] ---------------------------------------------------------------------------

public enum EdgeTangentMode {
    Automatic = (int)rhino_tangent_direction.automatic,
    Isocurve = (int)rhino_tangent_direction.isocurve,
    Perpendicular = (int)rhino_tangent_direction.perpendicular,
}

public sealed record EdgeChainSample(
    Point3d Point, Vector3d Tangent, Vector3d Binormal, Vector3d Isocurve, Vector3d SurfaceTangent, Vector3d Normal, Vector3d NormalCurvature,
    (Vector3d U, Vector3d V) Derivatives, (Vector3d UU, Vector3d UV, Vector3d VV) SecondDerivatives, Point2d Uv, int Face, int Edge);

public sealed record EdgeChain(Brep Brep, Seq<(int Trim, bool Reversed)> Trims) {
    public IO<EdgeChainSample> At(double normalized, EdgeTangentMode mode = EdgeTangentMode.Automatic)
        => At([normalized], mode).Bind(static samples => IO.lift(Conversions.Required(samples.Head)));

    public IO<Seq<EdgeChainSample>> At(Seq<double> normalized, EdgeTangentMode mode = EdgeTangentMode.Automatic)
        => Calls.OnGeometry([Brep], IO.lift(() => Calls.Each(normalized, static (value, index) => Fault.Unless(value is >= 0d and <= 1d, RhinoReason.OutOfRange, value, index))
            .Bind(_ => Calls.Each(Trims, (link, index) => Fault.Unless(link.Trim >= 0 && link.Trim < Brep.Trims.Count && Brep.Trims[link.Trim].Edge is not null,
                    RhinoReason.OutOfRange, link.Trim, index)
                .Map(_ => new rhino_edge_chain_link { trim = link.Trim, reversed = link.Reversed })))
            .Bind(links => Evaluated(links, normalized, mode))));

    private unsafe Fin<Seq<EdgeChainSample>> Evaluated(Seq<rhino_edge_chain_link> links, Seq<double> normalized, EdgeTangentMode mode) {
        rhino_edge_chain_refusal refusal = new() { link = -1, sample = -1 };
        rhino_edge_chain_refusal* named = &refusal;
        Fin<Seq<EdgeChainSample>> sampled = Native.Rows<rhino_edge_chain_sample, EdgeChainSample>((Trims.Count, normalized.Count, mode),
            static sample => new EdgeChainSample(
                sample.point, sample.tangent, sample.binormal, sample.isocurve, sample.surface_tangent, sample.normal, sample.normal_curvature,
                (sample.du, sample.dv), (sample.duu, sample.duv, sample.dvv), new Point2d(sample.uv.X, sample.uv.Y), sample.face, sample.edge),
            samples => {
                fixed (rhino_edge_chain_link* first = links.AsSpan())
                fixed (double* parameters = normalized.AsSpan()) {
                    return ModelingNative.rhino_edge_chain_evaluate((ON_Geometry*)Interop.NativeGeometryConstPointer(Brep), first, (nuint)links.Count,
                        (rhino_tangent_direction)mode, parameters, (nuint)normalized.Count, *samples, named);
                }
            }, Brep);
        (int link, int sample) = (refusal.link, refusal.sample);
        return sampled.MapFail(error => (error, link, sample) switch {
            (Fault<RhinoReason> fault, >= 0, _) => fault with { Subject = Trims[link], Index = link },
            (Fault<RhinoReason> fault, _, >= 0) => fault with { Subject = normalized[sample], Index = sample },
            _ => error,
        });
    }
}
