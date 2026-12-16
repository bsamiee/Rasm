using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rhino.ApplicationSettings;

namespace Rasm.RhinoCommon.Modeling.Meshes;

// --- [MODELS] --------------------------------------------------------------------------

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record MeshForm : IOperation<Plane, Shapes<Mesh>> {
    public sealed record Grid(Interval Width, Interval Height, int X, int Y) : MeshForm;

    public sealed record Cuboid(Interval X, Interval Y, Interval Z, (int X, int Y, int Z) Faces) : MeshForm;

    public sealed record Spherical(double Radius, int Around, int Vertical) : MeshForm;

    public sealed record IcoSphere(double Radius, int Subdivisions) : MeshForm;

    public sealed record QuadSphere(double Radius, int Subdivisions) : MeshForm;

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

    public IO<Shapes<Mesh>> Run(Conditions conditions, Plane frame)
        => Products.Of(() => this switch {
            Grid grid => Mesh.CreateFromPlane(frame, grid.Width, grid.Height, grid.X, grid.Y),
            Cuboid box => Mesh.CreateFromBox(new Box(frame, box.X, box.Y, box.Z), box.Faces.X, box.Faces.Y, box.Faces.Z),
            Spherical sphere => Mesh.CreateFromSphere(new Sphere(frame, sphere.Radius), sphere.Around, sphere.Vertical),
            IcoSphere sphere => Mesh.CreateIcoSphere(new Sphere(frame, sphere.Radius), sphere.Subdivisions),
            QuadSphere sphere => Mesh.CreateQuadSphere(new Sphere(frame, sphere.Radius), sphere.Subdivisions),
            Cylindrical cylinder => Mesh.CreateFromCylinder(
                new Cylinder(new Circle(frame, cylinder.Radius)) { Height1 = cylinder.Height.T0, Height2 = cylinder.Height.T1 },
                cylinder.Vertical, cylinder.Around, cylinder.Caps.Bottom, cylinder.Caps.Top, cylinder.Circumscribe, cylinder.QuadCaps),
            Conical cone => Mesh.CreateFromCone(new Cone(frame, cone.Height, cone.Radius), cone.Vertical, cone.Around, cone.Solid, cone.QuadCaps),
            Toroidal torus => Mesh.CreateFromTorus(new Torus(frame, torus.Major, torus.Minor), torus.Vertical, torus.Around),
        })
            .Map(static mesh => new Shapes<Mesh>(mesh));
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record Tessellation : IOperation<GeometryBase, Shapes<Mesh>> {
    public sealed record Meshed : Tessellation { public Option<MeshingParameters> Meshing { get; init; } }

    public sealed record Density(int Level) : Tessellation;

    public sealed record ControlNet : Tessellation { public bool TextureCoordinates { get; init; } }

    public sealed record Curvature(CurvatureAnalysisSettingsState Settings) : Tessellation { public Option<MeshingParameters> Meshing { get; init; } }

    // --- [TESSELLATIONS]

    public IO<Shapes<Mesh>> Run(Conditions conditions, GeometryBase source)
        => ((this, source) switch {
            (Meshed meshed, _) => conditions.Meshing(meshed.Meshing, meshing => source switch {
                Brep brep => Products.Many(() => Mesh.CreateFromBrep(brep, meshing)),
                BrepFace face => use(() => face.DuplicateFace(duplicateMeshes: false)).Bind(brep => Products.Many(() => Mesh.CreateFromBrep(brep, meshing))).Bracket(),
                Extrusion extrusion => Products.Of(() => Mesh.CreateFromExtrusion(extrusion, meshing)).Map(static mesh => Seq(mesh)),
                Surface surface => Products.Of(() => Mesh.CreateFromSurface(surface, meshing)).Map(static mesh => Seq(mesh)),
                SubD subd => use(meshing.SubDDisplayParameters)
                    .Bind(display => Products.Of(() => Mesh.CreateFromSubD(subd, (int)display.DisplayDensity(subd))))
                    .Bracket()
                    .Map(static mesh => Seq(mesh)),
                _ => IO.fail<Seq<Mesh>>(Fault.Of(RhinoReason.Mismatched, source.ObjectType)),
            }),
            (Curvature curvature, Brep brep) => Analyzed(curvature, brep),
            (Curvature curvature, _) => Products.Acquired(Products.Of(() => Brep.TryConvertBrep(source))).Bind(brep => Analyzed(curvature, brep)).Bracket(),
            (Density density, SubD subd) => Products.Of(() => Mesh.CreateFromSubD(subd, density.Level)).Map(static mesh => Seq(mesh)),
            (ControlNet { TextureCoordinates: true }, SubD subd) => Products.Of(() => Mesh.CreateFromSubDControlNetWithTextureCoordinates(subd)).Map(static mesh => Seq(mesh)),
            (ControlNet, SubD subd) => Products.Of(() => Mesh.CreateFromSubDControlNet(subd)).Map(static mesh => Seq(mesh)),
            (ControlNet, Surface surface) => Products.Of(() => Mesh.CreateFromSurfaceControlNet(surface)).Map(static mesh => Seq(mesh)),
            (Density or ControlNet, _) => IO.fail<Seq<Mesh>>(Fault.Of(RhinoReason.Mismatched, source.ObjectType)),
        }).Map(static meshes => new Shapes<Mesh>(meshes));

    private static IO<Seq<Mesh>> Analyzed(Curvature curvature, Brep brep)
        => curvature.Meshing.Match(Some: static meshing => IO.pure(meshing), None: static () => Products.Acquired(IO.lift(static () => MeshingParameters.DefaultAnalysisMesh)))
            .Bind(meshing => Products.Many(() => Brep.CreateCurvatureAnalysisMesh(brep, curvature.Settings, meshing)))
            .Bracket();
}

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record MeshPatch : IOperation<Seq<Curve>, Shapes<Mesh>> {
    public sealed record Polygon : MeshPatch;

    public sealed record Boundary : MeshPatch { public Option<MeshingParameters> Meshing { get; init; } }

    public sealed record Lines(int MaximumSides) : MeshPatch;

    public sealed record Filled : MeshPatch {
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

    public IO<Shapes<Mesh>> Run(Conditions conditions, Seq<Curve> curves)
        => (this switch {
            Polygon => IO.lift(() => Polylines(curves, static outline => outline.IsClosed))
                .Bind(outlines => Products.Many(() => outlines.Map(static outline => Mesh.CreateFromClosedPolyline(outline)))),
            Boundary boundary => conditions.Meshing(boundary.Meshing, meshing =>
                Products.Many(() => curves.Map(curve => Mesh.CreateFromPlanarBoundary(curve, meshing, conditions.Tolerances.Absolute)))),
            Lines lines => Products.Of(() => Mesh.CreateFromLines([.. curves], lines.MaximumSides, conditions.Tolerances.Absolute)).Map(static mesh => Seq(mesh)),
            Filled filled => IO.lift(() => (Polylines(curves, static outline => outline.IsClosed), Closed(filled.Holes)).Apply(static (outlines, _) => outlines).As())
                .Bind(outlines => Products.Many(() => outlines.Map(outline =>
                    Mesh.CreatePatch(outline, conditions.Tolerances.Angle, filled.Pullback.ValueUnsafe(), filled.Holes, filled.InnerBothSides, filled.InnerPoints, trimback: false, divisions: 0)))),
            OnPerimeter perimeter => IO.lift(() => Closed(curves))
                .Bind(holes => Products.Of(() =>
                    Mesh.CreatePatch(outerBoundary: null, conditions.Tolerances.Angle, perimeter.Surface, holes, perimeter.InnerBothSides, perimeter.InnerPoints, perimeter.Trimback, perimeter.Divisions)))
                .Map(static mesh => Seq(mesh)),
            Delaunay delaunay => IO.lift(() => Polylines(curves, static _ => true))
                .Bind(edges => Products.Of(() => Mesh.CreateFromTessellation(delaunay.Points, edges, delaunay.Plane, delaunay.NewVertices)))
                .Map(static mesh => Seq(mesh)),
            Pipe pipe => IO.lift(() => Products.Each(curves, (curve, index) =>
                    Fault.Unless(pipe.Within.ForAll(span => span.IsIncreasing && curve.Domain.IncludesInterval(span)), RhinoReason.OutOfRange, (pipe.Within, curve.Domain), index)))
                .Bind(_ => Products.Many(() => curves.Map(curve =>
                    Mesh.CreateFromCurvePipe(curve, pipe.Radius, pipe.Segments, pipe.Accuracy, pipe.Cap, pipe.Faceted, pipe.Within.IsEmpty ? null : [.. pipe.Within])))),
            Extruded extruded => conditions.Meshing(extruded.Meshing, meshing => Products.Many(() => curves.Map(curve => extruded.Reach.Match(
                Some: reach => Mesh.CreateFromCurveExtrusion(curve, extruded.Direction, meshing, reach),
                None: () => Mesh.CreateExtrusion(curve, extruded.Direction, meshing))))),
        }).Map(static meshes => new Shapes<Mesh>(meshes));

    private static Fin<Seq<Polyline>> Polylines(Seq<Curve> curves, Func<Polyline, bool> holds)
        => Products.Each(curves, (curve, index) => curve.TryGetPolyline(out Polyline polyline) && holds(polyline) ? Fin.Succ(polyline) : Fault.Of(RhinoReason.Invalid, curve.ObjectType, index));

    private static Fin<Seq<Curve>> Closed(Seq<Curve> curves)
        => Products.Each(curves, static (curve, index) => Fault.Unless(curve.IsClosed, RhinoReason.Invalid, curve.IsClosed, index).Map(_ => curve));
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
