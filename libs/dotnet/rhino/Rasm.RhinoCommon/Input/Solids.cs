using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rhino;
using Rhino.Commands;
using Rhino.Input.Custom;

namespace Rasm.RhinoCommon.Input;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record MeshDensity(int Vertical, int Around) {
    public Option<(int Vertical, int Around)> Minimum { get; init; }
    public Option<int> CapStyle { get; init; }
}

public sealed record SphereDensity(GetSphere.MeshSphereStyle Style, int Vertical, int Around, int TriangleSubdivisions, int QuadSubdivisions);

public closed record Solid<TShape, TDensity> {
    public sealed record Exact(TShape Shape) : Solid<TShape, TDensity>;

    public sealed record Meshed(Either<TShape, Mesh> Shape, TDensity Density) : Solid<TShape, TDensity>;
}

public sealed record SphereRequest(params Seq<Step<GetSphere>> Steps) : ShapeRequest<Solid<Sphere, SphereDensity>> {
    public Option<SphereDensity> Mesh { get; init; }

    private protected override IO<(Result Result, Option<Solid<Sphere, SphereDensity>> Shape)> Got(RhinoDoc doc, string prompt)
        => From(Steps, getter => Mesh.Match(
            Some: density => {
                (GetSphere.MeshSphereStyle style, int vertical, int around, int triangles, int quads) = density;
                return Acquired(getter.GetMesh(ref style, ref vertical, ref around, ref triangles, ref quads, out Sphere sphere), sphere,
                    held => new Solid<Sphere, SphereDensity>.Meshed(held, new SphereDensity(style, vertical, around, triangles, quads)));
            },
            None: () => Acquired(getter.Get(out Sphere sphere), sphere, static held => new Solid<Sphere, SphereDensity>.Exact(held))));
}

public abstract record MeshedRequest<TShape> : ShapeRequest<Solid<TShape, MeshDensity>> {
    public Option<MeshDensity> Mesh { get; init; }

    private protected delegate Result ExactGetter<T>(out T shape);
    private protected delegate Result MeshGetter<T>(ref int vertical, ref int around, out T shape);
    private protected delegate Result CappedMeshGetter<T>(ref int vertical, ref int around, ref int cap, out T shape);

    private protected IO<(Result Result, Option<Solid<TShape, MeshDensity>> Shape)> From<TGetter>(
        Seq<Step<TGetter>> steps, Func<TGetter, (Result Result, Option<Solid<TShape, MeshDensity>> Shape)> read, Action<TGetter, (int Vertical, int Around)> least) where TGetter : class, IDisposable, new()
        => From(steps, read, getter => Mesh.Bind(static density => density.Minimum).Iter(counts => least(getter, counts)));

    private protected (Result Result, Option<Solid<TShape, MeshDensity>> Shape) GetSolid<TExact, TMesh>(
        ExactGetter<TExact> exact, Func<TExact, TShape> shape, MeshGetter<TMesh> meshed, Func<TMesh, Either<TShape, Mesh>> geometry, CappedMeshGetter<TMesh>? capped = null)
        => Mesh.Map(static density => (Density: density, density.Vertical, density.Around, Cap: density.CapStyle.IfNone(default(int)))).Match(
            Some: mesh => Acquired(capped is not null && mesh.Density.CapStyle.IsSome
                    ? capped(ref mesh.Vertical, ref mesh.Around, ref mesh.Cap, out TMesh output)
                    : meshed(ref mesh.Vertical, ref mesh.Around, out output),
                output, held => new Solid<TShape, MeshDensity>.Meshed(geometry(held), mesh.Density with {
                    Vertical = mesh.Vertical,
                    Around = mesh.Around,
                    CapStyle = mesh.Density.CapStyle.Map(_ => mesh.Cap),
                })),
            None: () => Acquired(exact(out TExact output), output, held => new Solid<TShape, MeshDensity>.Exact(shape(held))));
}

public sealed record EllipsoidRequest(params Seq<Step<GetEllipsoid>> Steps) : MeshedRequest<NurbsSurface> {
    public Option<bool> QuadCaps { get; init; }

    private protected override IO<(Result Result, Option<Solid<NurbsSurface, MeshDensity>> Shape)> Got(RhinoDoc doc, string prompt)
        => From(Steps, getter => GetSolid<NurbsSurface, Mesh>(getter.Get, identity, QuadCaps.Match<MeshGetter<Mesh>>(
            Some: quads => (ref vertical, ref around, out shape) => getter.GetMesh(ref vertical, ref around, ref quads, out shape),
            None: () => getter.GetMesh), Right<NurbsSurface, Mesh>));
}

public sealed record TorusRequest(params Seq<Step<GetTorus>> Steps) : MeshedRequest<Torus> {
    private protected override IO<(Result Result, Option<Solid<Torus, MeshDensity>> Shape)> Got(RhinoDoc doc, string prompt)
        => From(Steps, getter => GetSolid<Torus, Torus>(getter.Get, identity, getter.GetMesh, Left<Torus, Mesh>),
            static (getter, least) => (getter.VerticalDirectionMinimumCount, getter.AroundDirectionMinimumCount) = least);
}

public sealed record ConeRequest(params Seq<Step<GetCone>> Steps) : MeshedRequest<Cone> {
    private protected override IO<(Result Result, Option<Solid<Cone, MeshDensity>> Shape)> Got(RhinoDoc doc, string prompt)
        => From(Steps, getter => GetSolid<Cone, Cone>(getter.Get, identity, getter.GetMesh, Left<Cone, Mesh>, getter.GetMesh),
            static (getter, least) => (getter.VerticalDirectionMinimumCount, getter.AroundDirectionMinimumCount) = least);
}

public sealed record TruncatedConeRequest(params Seq<Step<GetTruncatedCone>> Steps) : MeshedRequest<Brep> {
    private protected override IO<(Result Result, Option<Solid<Brep, MeshDensity>> Shape)> Got(RhinoDoc doc, string prompt)
        => From(Steps, getter => GetSolid<Brep, Mesh>(getter.Get, identity, getter.GetMesh, Right<Brep, Mesh>, getter.GetMesh),
            static (getter, least) => (getter.VerticalDirectionMinimumCount, getter.AroundDirectionMinimumCount) = least);
}

public sealed record CylinderRequest(params Seq<Step<GetCylinder>> Steps) : MeshedRequest<Either<Cylinder, Extrusion>> {
    public bool AsExtrusion { get; init; }

    private protected override IO<(Result Result, Option<Solid<Either<Cylinder, Extrusion>, MeshDensity>> Shape)> Got(RhinoDoc doc, string prompt)
        => IO.lift(Fault.Unless(!AsExtrusion || Mesh.IsNone, RhinoReason.Mismatched, (AsExtrusion, Mesh)))
            >> From(Steps, getter => AsExtrusion
                    ? Acquired(getter.Get(out Extrusion extrusion), extrusion, static held => new Solid<Either<Cylinder, Extrusion>, MeshDensity>.Exact(held))
                    : GetSolid<Cylinder, Cylinder>(getter.Get, Left<Cylinder, Extrusion>, getter.GetMesh, static shape => Left<Either<Cylinder, Extrusion>, Mesh>(shape), getter.GetMesh),
                static (getter, least) => (getter.VerticalDirectionMinimumCount, getter.AroundDirectionMinimumCount) = least);
}
