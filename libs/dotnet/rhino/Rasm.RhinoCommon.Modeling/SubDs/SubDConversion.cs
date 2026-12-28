using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;

namespace Rasm.RhinoCommon.Modeling.SubDs;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record SubDConversion : IOperation<Seq<GeometryBase>, Shapes<SubD>> {
    public sealed record OfMeshes : SubDConversion {
        public Option<Func<SubDCreationOptions>> Settings { get; init; }
    }

    public sealed record OfSurfaces : SubDConversion {
        public SubDFromSurfaceMethods Method { get; init; } = SubDFromSurfaceMethods.SubDFriendlyFit;

        public bool Corners { get; init; } = true;
    }

    public sealed record Joined : SubDConversion {
        public bool CreaseEdges { get; init; }

        public bool PreserveSymmetry { get; init; }
    }

    public IO<Shapes<SubD>> Run(Conditions conditions, Seq<GeometryBase> sources)
        => Calls.OnGeometry(sources, this switch {
            OfMeshes meshes => IO.lift(() => Shapes<Mesh>.Typed(sources)).Bind(typed => meshes.Settings.Match(
                Some: create => use(create).Bind(options => Shapes<SubD>.Converted(typed, mesh => SubD.CreateFromMesh(mesh, options), minimum: 0)).Bracket(),
                None: () => Shapes<SubD>.Converted(typed, SubD.CreateFromMesh, minimum: 0))),
            OfSurfaces surfaces => IO.lift(() => Conversions.Known(surfaces.Method)
                    .Bind(static method => Fault.Unless(method is not SubDFromSurfaceMethods.Unset, RhinoReason.Invalid, method))
                    .Bind(_ => Shapes<Surface>.Typed(sources)))
                .Bind(typed => Shapes<SubD>.Converted(typed, surface => SubD.CreateFromSurface(surface, surfaces.Method, surfaces.Corners), minimum: 0)),
            Joined join => IO.lift(() => Shapes<SubD>.Typed(sources))
                .Bind(typed => Calls.Many(() => SubD.JoinSubDs(typed, conditions.Tolerances.Absolute, join.CreaseEdges, join.PreserveSymmetry)))
                .Map(static joined => new Shapes<SubD>(joined)),
        });
}
