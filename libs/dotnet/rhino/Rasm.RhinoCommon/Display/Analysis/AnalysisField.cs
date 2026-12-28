using System.Drawing;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Render.Renderers;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Display.Analysis;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed class AnalysisField {
    private readonly Seq<Mesh> _meshes;
    private readonly ImmutableArray<double[]> _samples;

    private AnalysisField(Seq<Mesh> meshes, ImmutableArray<double[]> samples, LengthUnit units) {
        (_meshes, _samples, Units) = (meshes, samples, units);
        Bounds = meshes.Fold(BoundingBox.Empty, static (box, mesh) => BoundingBox.Union(box, mesh.GetBoundingBox(accurate: false)));
        (Valid, Missing, Zeros, Domain) = samples.SelectMany(static part => part).Aggregate(
            (Valid: 0, Missing: 0, Zeros: 0, Domain: Option<Interval>.None),
            static (held, value) => RhinoMath.IsValidDouble(value)
                ? (held.Valid + 1, held.Missing, held.Zeros + (value is 0d ? 1 : 0),
                    Some(held.Domain.Match(
                        Some: domain => new Interval(double.Min(domain.T0, value), double.Max(domain.T1, value)),
                        None: () => new Interval(value, value))))
                : held with { Missing = held.Missing + 1 });
    }

    public LengthUnit Units { get; }
    public BoundingBox Bounds { get; }
    public int Valid { get; }
    public int Missing { get; }
    public int Zeros { get; }
    public Option<Interval> Domain { get; }

    // --- [SAMPLING]

    public static IO<AnalysisField> Of(
        GeometryBase geometry, Func<Mesh, int, Fin<AnalysisSamples>> sample, Option<MeshingParameters> meshing = default, LengthUnit units = default)
        => Calls.OnGeometry([geometry], Tessellated(geometry, meshing).Bind(meshes => Sampled(meshes, sample, units)));

    public static IO<AnalysisField> Of(RhinoObject obj, Func<Mesh, int, Fin<AnalysisSamples>> sample, Option<MeshingParameters> meshing = default)
        => (from held in IO.lift(() => meshing.IsSome ? [] : Conversions.Rows(obj.GetMeshes(MeshType.Analysis)))
            from parameters in meshing.IsNone && held.IsEmpty && obj.Document is { } doc
                ? Scopes.Acquired(Calls.Maybe(doc.GetAnalysisMeshingParameters)) : IO.pure(meshing)
            from meshes in held.IsEmpty ? Tessellated(obj.Geometry, parameters) : held.MapM(static mesh => Scopes.Acquired(Calls.Copied(mesh)))
            from field in Sampled(meshes, sample, obj.Document?.ModelUnits ?? LengthUnit.None)
            select field).OnMainThread;

    public IO<AnalysisField> Sampled(Func<Mesh, int, Fin<AnalysisSamples>> sample) => Sampled(_meshes, sample, Units);

    private static IO<Seq<Mesh>> Tessellated(GeometryBase geometry, Option<MeshingParameters> meshing)
        => Scopes.Acquired(IO.lift(() => MeshRequest.Tessellate(geometry, MeshType.Analysis, meshing).Map(static parts => toSeq(parts))));

    private static IO<AnalysisField> Sampled(Seq<Mesh> meshes, Func<Mesh, int, Fin<AnalysisSamples>> sample, LengthUnit units)
        => IO.lift(() => Calls.Each(meshes, (mesh, index) => {
            using GeometryBase? snapshot = mesh.DuplicateShallow();
            return Conversions.Cast<Mesh>(snapshot, index).Bind(copy => Values(copy, index, sample, units));
        }).Map(samples => new AnalysisField(meshes, [.. samples], units)));

    internal static Fin<double[]> Values(Mesh mesh, int part, Func<Mesh, int, Fin<AnalysisSamples>> sample, LengthUnit units)
        => mesh.Vertices.Count is 0 ? System.Array.Empty<double>()
            : Try.lift(Fin<double[]> () => sample(mesh, part).Bind(field => field.ValuesFor(mesh, part, units))).Run();

    // --- [PAINTING]

    public IO<Seq<Mesh>> Painted(AnalysisPalette palette)
        => from copies in _meshes.MapM(static mesh => Scopes.Acquired(Calls.Copied(mesh)))
           from painted in Paint(copies, palette)
           select copies;

    public IO<Unit> Paint(Seq<Mesh> meshes, AnalysisPalette palette)
        => IO.lift(() => palette.Tabulate(Units).Bind(color => Paint(meshes, _samples, color)));

    internal static Fin<Unit> Paint(Seq<Mesh> meshes, ImmutableArray<double[]> samples, Func<double, Color> color)
        => Fault.Unless(meshes.Count == samples.Length, RhinoReason.Mismatched, (meshes.Count, samples.Length))
            .Bind(_ => Calls.Each(meshes, (mesh, index) => Try.lift(Fin<Unit> () => {
                Color[] colors = [.. samples[index].Select(color)];
                return Fault.Unless(mesh.Vertices.Count == colors.Length, RhinoReason.Mismatched, (mesh.Vertices.Count, colors.Length), index)
                    .Bind(_ => Fault.Unless(colors.Length is 0 || mesh.VertexColors.SetColors(colors), RhinoReason.Declined, mesh.ObjectType, index));
            }).Run())).Map(static _ => unit);
}
