using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling.Solids;
using Rasm.RhinoCommon.Modeling.SubDs;
using Rhino;
using Rhino.ApplicationSettings;

namespace Rasm.RhinoCommon.Modeling.Meshes;

// --- [MODELS] --------------------------------------------------------------------------

public closed record MeshForm : IOperation<Plane, Shapes<Mesh>> {
    public sealed record Grid(Interval Width, Interval Height, int X, int Y) : MeshForm;

    public sealed record Cuboid(Interval X, Interval Y, Interval Z, (int X, int Y, int Z) Faces) : MeshForm;

    public sealed record Spherical(double Radius, SphereTiling Tiling) : MeshForm;

    public sealed record Cylindrical(double Radius, Interval Height, int Vertical, int Around) : MeshForm {
        public (bool Bottom, bool Top) Caps { get; init; } = (true, true);
        public bool QuadCaps { get; init; }
        public bool Circumscribe { get; init; }
    }

    public sealed record Conical(double Radius, double Height, int Vertical, int Around) : MeshForm {
        public bool Solid { get; init; } = true;
        public bool QuadCaps { get; init; }
    }

    public sealed record Toroidal(double Major, double Minor, int Vertical, int Around) : MeshForm;

    // --- [FORMS]

    public IO<Shapes<Mesh>> Run(Conditions conditions, Plane frame) {
        IO<Mesh> Make<T>(T shape, Func<T, bool> valid, Func<T, Mesh?> create)
            => IO.lift(Fault.Unless(valid(shape), RhinoReason.OutOfRange, this)).Bind(_ => Products.Of(() => create(shape)));

        return IO.lift(Fault.Unless(frame.IsValid, RhinoReason.Invalid, frame)).Bind(_ => this switch {
            Grid grid => Make(frame, _ => grid.X > 0 && grid.Y > 0 && grid.Width.IsValid && grid.Height.IsValid
                    && grid.Width.Length / grid.X >= RhinoMath.SqrtEpsilon && grid.Height.Length / grid.Y >= RhinoMath.SqrtEpsilon,
                plane => Mesh.CreateFromPlane(plane, grid.Width, grid.Height, grid.X, grid.Y)),
            Cuboid box => Make(new Box(frame, box.X, box.Y, box.Z), bounds => box.Faces is (> 0, > 0, > 0) && bounds.IsValid,
                bounds => Mesh.CreateFromBox(bounds, box.Faces.X, box.Faces.Y, box.Faces.Z)),
            Spherical sphere => IO.lift(() => sphere.Tiling.On(frame, sphere.Radius)).Bind(surface => sphere.Tiling switch {
                SphereTiling.Globe globe => Products.Of(() => Mesh.CreateFromSphere(surface, globe.Equatorial, globe.Axial)),
                SphereTiling.Tri tri => Make(tri.Level, static level => level <= 7, level => Mesh.CreateIcoSphere(surface, level)),
                SphereTiling.Icosahedron => Products.Of(() => Mesh.CreateIcoSphere(surface, 0)),
                SphereTiling.Quad quad => Make(quad.Level, static level => level <= 8, level => Mesh.CreateQuadSphere(surface, level)),
            }),
            Cylindrical cylinder => Make(new Cylinder(new Circle(frame, cylinder.Radius)) { Height1 = cylinder.Height.T0, Height2 = cylinder.Height.T1 },
                shape => shape.IsValid && cylinder is { Vertical: > 0, Around: >= 3 } && cylinder.Height.Length != 0d,
                shape => Mesh.CreateFromCylinder(shape, cylinder.Vertical, cylinder.Around, cylinder.Caps.Bottom, cylinder.Caps.Top, cylinder.Circumscribe, cylinder.QuadCaps)),
            Conical cone => Make(new Cone(frame, cone.Height, cone.Radius), shape => shape.IsValid && cone is { Vertical: > 0, Around: >= 3 },
                shape => Mesh.CreateFromCone(shape, cone.Vertical, cone.Around, cone.Solid, cone.QuadCaps)),
            Toroidal torus => Make(new Torus(frame, torus.Major, torus.Minor), shape => shape.IsValid && torus is { Vertical: >= 3, Around: >= 3 },
                shape => Mesh.CreateFromTorus(shape, torus.Vertical, torus.Around)),
        }).Map(static mesh => new Shapes<Mesh>(mesh));
    }
}

public closed record Tessellation : IOperation<GeometryBase, Shapes<Mesh>> {
    public sealed record Meshed : Tessellation { public Option<MeshingParameters> Meshing { get; init; } }

    public sealed record Density(int Level) : Tessellation;

    public sealed record ControlNet : Tessellation { public bool TextureCoordinates { get; init; } }

    public sealed record Curvature(CurvatureAnalysisSettingsState Settings) : Tessellation {
        public Option<MeshingParameters> Meshing { get; init; }

        public static IO<MeshCurvatureStats> Statistics(Seq<Mesh> meshes, CurvatureStyle style)
            => Products.OnGeometry(meshes.Map(static GeometryBase (mesh) => mesh),
                from known in IO.lift(Conversions.Known(style))
                from present in IO.lift(() => Fault.Unless(meshes.Exists(static mesh => mesh.HasPrincipalCurvatures), RhinoReason.Missing, nameof(Mesh.PrincipalCurvatures)))
                from stats in Products.Of(() => MeshCurvatureStats.CreateFromMeshes(meshes, known))
                select stats);
    }

    // --- [TESSELLATIONS]

    public IO<Shapes<Mesh>> Run(Conditions conditions, GeometryBase source)
        => Products.OnGeometry([source], ((this, source) switch {
            (Meshed meshed, _) => conditions.Meshing(meshed.Meshing, meshing => source switch {
                Brep brep => Products.Many(() => Mesh.CreateFromBrep(brep, meshing)),
                BrepFace face => Products.Acquired(Products.Of(() => face.DuplicateFace(duplicateMeshes: false))).Bind(brep => Products.Many(() => Mesh.CreateFromBrep(brep, meshing))).Bracket(),
                Extrusion extrusion => Products.Of(() => Mesh.CreateFromExtrusion(extrusion, meshing)).Map(static mesh => Seq(mesh)),
                Surface surface => Products.Of(() => Mesh.CreateFromSurface(surface, meshing)).Map(static mesh => Seq(mesh)),
                SubD subd => use(meshing.SubDDisplayParameters)
                    .Bind(display => Products.Of(() => Mesh.CreateFromSubD(subd, (int)display.DisplayDensity(subd))))
                    .Bracket()
                    .Map(static mesh => Seq(mesh)),
                _ => IO.fail<Seq<Mesh>>(Fault.Of(RhinoReason.Mismatched, source.ObjectType)),
            }),
            (Curvature curvature, _) =>
                (from brep in source is Brep held ? IO.pure(held) : Products.Acquired(new BrepConversion().Run(conditions, source).Bind(static converted => converted.Only))
                 from meshing in curvature.Meshing.Match(Some: static parameters => IO.pure(parameters), None: static () => use(static () => MeshingParameters.DefaultAnalysisMesh))
                 from meshes in Products.Many(() => Brep.CreateCurvatureAnalysisMesh(brep, curvature.Settings, meshing))
                 select meshes).Bracket(),
            (Density density, SubD subd) => IO.lift(Fault.Unless(density.Level >= 0, RhinoReason.OutOfRange, density.Level))
                .Bind(_ => Products.Of(() => Mesh.CreateFromSubD(subd, density.Level))).Map(static mesh => Seq(mesh)),
            (ControlNet { TextureCoordinates: true }, SubD subd) => Products.Of(() => Mesh.CreateFromSubDControlNetWithTextureCoordinates(subd)).Map(static mesh => Seq(mesh)),
            (ControlNet, SubD subd) => Products.Of(() => Mesh.CreateFromSubDControlNet(subd)).Map(static mesh => Seq(mesh)),
            (ControlNet, Surface surface) => Products.Of(() => Mesh.CreateFromSurfaceControlNet(surface)).Map(static mesh => Seq(mesh)),
            (Density or ControlNet, _) => IO.fail<Seq<Mesh>>(Fault.Of(RhinoReason.Mismatched, source.ObjectType)),
        }).Map(static meshes => new Shapes<Mesh>(meshes)));
}

public closed record MeshPatch : IOperation<Seq<Curve>, Shapes<Mesh>> {
    public sealed record Polygon : MeshPatch;

    public sealed record Boundary : MeshPatch { public Option<MeshingParameters> Meshing { get; init; } }

    public sealed record Lines(int MaximumSides) : MeshPatch;

    public sealed record Filled : MeshPatch {
        public bool Trimback { get; init; }
        public int Divisions { get; init; }
        public Option<Surface> Pullback { get; init; }
        public Seq<Curve> InnerBothSides { get; init; }
        public Seq<Point3d> InnerPoints { get; init; }
        public Seq<Curve> Holes { get; init; }
    }

    public sealed record OnPerimeter(Surface Surface, int Divisions) : MeshPatch {
        public bool Trimback { get; init; }
        public Seq<Curve> InnerBothSides { get; init; }
        public Seq<Point3d> InnerPoints { get; init; }
    }

    public sealed record Delaunay(Plane Plane) : MeshPatch {
        public Seq<Point3d> Points { get; init; }
        public bool NewVertices { get; init; }
    }

    public sealed record Pipe(double Radius, int Segments) : MeshPatch {
        public MeshPipeCapStyle Cap { get; init; } = MeshPipeCapStyle.Flat;
        public bool Faceted { get; init; }
        public int Accuracy { get; init; }
        public Seq<Interval> Within { get; init; }
    }

    public sealed record Extruded(Vector3d Direction) : MeshPatch {
        public Option<MeshingParameters> Meshing { get; init; }
        public Option<BoundingBox> Reach { get; init; }
    }

    // --- [PATCHES]

    public IO<Shapes<Mesh>> Run(Conditions conditions, Seq<Curve> curves) {
        Seq<GeometryBase> inputs = curves.Map(static GeometryBase (curve) => curve);
        Seq<int> indices = curves.Map(static (_, index) => index).Strict();
        IO<Shapes<Mesh>> Each<T>(Seq<T> items, Func<T, Mesh?> create)
            => Products.Many(() => items.Map(item => create(item))).Map(made => new Shapes<Mesh>(made) { Sources = indices.Map(static index => Seq(index)).Strict() });

        IO<Shapes<Mesh>> Together(Func<Mesh?> create)
            => Products.Of(create).Map(made => new Shapes<Mesh>(made) { Sources = [indices] });

        Fin<Seq<Polyline>> Polylines()
            => Products.Each(curves, (curve, index) => curve.TryGetPolyline(out Polyline outline) && (this is Delaunay || outline.IsClosed)
                ? Fin.Succ(outline)
                : Fault.Of(RhinoReason.Invalid, curve.ObjectType, index));

        static Fin<Seq<Curve>> Closed(Seq<Curve> holes)
            => Products.Each(holes, static (hole, index) => hole.IsClosed ? Fin.Succ(hole) : Fault.Of(RhinoReason.Invalid, hole.ObjectType, index));

        return Products.OnGeometry(inputs, this switch {
            Polygon => IO.lift(Polylines).Bind(outlines => Each(outlines, Mesh.CreateFromClosedPolyline)),
            Boundary boundary => conditions.Meshing(boundary.Meshing, meshing =>
                Each(curves, curve => Mesh.CreateFromPlanarBoundary(curve, meshing, conditions.Tolerances.Absolute))),
            Lines lines => Together(() => Mesh.CreateFromLines([.. curves], lines.MaximumSides, conditions.Tolerances.Absolute)),
            Filled fill => Products.OnGeometry((fill.Holes + fill.InnerBothSides).Map(static GeometryBase (curve) => curve)
                    + fill.Pullback.Map(static GeometryBase (surface) => surface).ToSeq(),
                IO.lift(() => (Polylines(), Closed(fill.Holes)).Apply(static (outlines, _) => outlines).As())
                    .Bind(outlines => Each(outlines, outline => Mesh.CreatePatch(outline, conditions.Tolerances.Angle,
                        fill.Pullback.ValueUnsafe(), fill.Holes, fill.InnerBothSides, fill.InnerPoints, fill.Trimback, fill.Divisions)))),
            OnPerimeter perimeter => Products.OnGeometry(perimeter.InnerBothSides.Map(static GeometryBase (curve) => curve).Add(perimeter.Surface),
                IO.lift(() => Closed(curves)).Bind(holes => Together(() => Mesh.CreatePatch(outerBoundary: null, conditions.Tolerances.Angle,
                    perimeter.Surface, holes, perimeter.InnerBothSides, perimeter.InnerPoints, perimeter.Trimback, perimeter.Divisions)))),
            Delaunay delaunay => IO.lift(Polylines).Bind(edges => Together(() =>
                Mesh.CreateFromTessellation(delaunay.Points, edges, delaunay.Plane, delaunay.NewVertices))),
            Pipe pipe =>
                from cap in IO.lift(Conversions.Known(pipe.Cap))
                from valid in IO.lift(Fault.Unless(pipe is { Radius: > 0d and < double.PositiveInfinity, Segments: >= 3 }, RhinoReason.OutOfRange, pipe))
                from spans in IO.lift(() => Products.Each(curves, (curve, index) => {
                    Interval domain = curve.Domain;
                    return Fault.Unless(pipe.Within.ForAll(span => span.IsIncreasing && domain.IncludesInterval(span)), RhinoReason.OutOfRange, (pipe.Within, domain), index);
                }))
                from made in Each(curves, curve => Mesh.CreateFromCurvePipe(curve, pipe.Radius, pipe.Segments, pipe.Accuracy, cap, pipe.Faceted,
                    pipe.Within.IsEmpty ? null : pipe.Within))
                select made,
            Extruded extruded => conditions.Meshing(extruded.Meshing, meshing => Each(curves, curve => extruded.Reach.Match(
                Some: reach => Mesh.CreateFromCurveExtrusion(curve, extruded.Direction, meshing, reach),
                None: () => Mesh.CreateExtrusion(curve, extruded.Direction, meshing)))),
        });
    }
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
