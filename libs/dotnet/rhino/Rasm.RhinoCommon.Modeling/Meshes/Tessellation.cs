using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Solids;
using Rhino.ApplicationSettings;

namespace Rasm.RhinoCommon.Modeling.Meshes;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record Tessellation : IOperation<GeometryBase, Shapes<Mesh>> {
    public sealed record Meshed : Tessellation {
        public Option<MeshingParameters> Meshing { get; init; }
        public bool Join { get; init; }

        internal IO<Seq<Mesh>> Joined(Conditions conditions, Seq<Mesh> faces)
            => faces.Count < 2 || !Join ? IO.pure(faces) :
                (from parts in Scopes.Acquired(IO.pure(faces))
                 from whole in Scopes.Transfer(static () => new Mesh(), joined =>
                     from appended in IO.lift(() => joined.Append(parts))
                     from aligned in Calls.Accepted(() => joined.Vertices.Align(conditions.Tolerances.Absolute, onlyNaked: true, average: false) >= 0)
                     select joined)
                 select Seq(whole)).Bracket();
    }

    public sealed record Density(int Level) : Tessellation;

    public sealed record ControlNet : Tessellation { public bool TextureCoordinates { get; init; } }

    public sealed record Curvature(CurvatureAnalysisSettingsState Settings) : Tessellation { public Option<MeshingParameters> Meshing { get; init; } }

    public IO<Shapes<Mesh>> Run(Conditions conditions, GeometryBase source)
        => Calls.OnGeometry([source], ((this, source) switch {
            (Meshed meshed, _) => conditions.Meshing(meshed.Meshing, meshing => source switch {
                Brep or BrepFace => BrepConversion.Scoped(source).Bind(brep => Calls.Many(() => Mesh.CreateFromBrep(brep, meshing))).Bracket(),
                Extrusion extrusion => Calls.Of(() => Mesh.CreateFromExtrusion(extrusion, meshing)).Map(static mesh => Seq(mesh)),
                Surface surface => Calls.Of(() => Mesh.CreateFromSurface(surface, meshing)).Map(static mesh => Seq(mesh)),
                SubD subd => use(meshing.SubDDisplayParameters)
                    .Bind(display => Calls.Of(() => Mesh.CreateFromSubD(subd, (int)display.DisplayDensity(subd))))
                    .Bracket()
                    .Map(static mesh => Seq(mesh)),
                _ => IO.fail<Seq<Mesh>>(Fault.Of(RhinoReason.Mismatched, source.ObjectType)),
            }).Bind(faces => meshed.Joined(conditions, faces)),
            (Curvature curvature, _) =>
                (from brep in BrepConversion.Scoped(source)
                 from meshing in curvature.Meshing.Match(Some: static parameters => IO.pure(parameters), None: static () => use(static () => MeshingParameters.DefaultAnalysisMesh))
                 from meshes in Calls.Many(() => Brep.CreateCurvatureAnalysisMesh(brep, curvature.Settings, meshing))
                 select meshes).Bracket(),
            (Density density, SubD subd) => IO.lift(Fault.Unless(density.Level >= 0, RhinoReason.OutOfRange, density.Level))
                .Bind(_ => Calls.Of(() => Mesh.CreateFromSubD(subd, density.Level))).Map(static mesh => Seq(mesh)),
            (ControlNet { TextureCoordinates: true }, SubD subd) => Calls.Of(() => Mesh.CreateFromSubDControlNetWithTextureCoordinates(subd)).Map(static mesh => Seq(mesh)),
            (ControlNet, SubD subd) => Calls.Of(() => Mesh.CreateFromSubDControlNet(subd)).Map(static mesh => Seq(mesh)),
            (ControlNet, Surface surface) => Calls.Of(() => Mesh.CreateFromSurfaceControlNet(surface)).Map(static mesh => Seq(mesh)),
            (Density or ControlNet, _) => IO.fail<Seq<Mesh>>(Fault.Of(RhinoReason.Mismatched, source.ObjectType)),
        }).Map(static meshes => new Shapes<Mesh>(meshes)));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class MeshingFidelity {
    extension(Conditions conditions) {
        internal IO<T> Meshing<T>(Option<MeshingParameters> given, Func<MeshingParameters, IO<T>> work)
            => given.Match(
                Some: work,
                None: () => use(() => conditions.Fidelity == Fidelity.Draft ? MeshingParameters.FastRenderMesh : MeshingParameters.Default).Bind(work).Bracket());
    }
}
