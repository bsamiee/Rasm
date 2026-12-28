using System.Runtime.CompilerServices;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

public abstract record MaterialPlacement(TextureMappingType Shape) {
    public Plane Frame { get; init; } = Plane.WorldXY;
    public Vector3d Up { get; init; } = Vector3d.ZAxis;
    public Option<UnitsNet.Length> Width { get; init; }
    public Option<UnitsNet.Length> Height { get; init; }
    public Option<int> Channel { get; init; }

    public virtual bool JoinsShapes => false;

    public bool IsMeasured => Shape is TextureMappingType.PlaneMapping or TextureMappingType.BoxMapping or TextureMappingType.OcsMapping
        or TextureMappingType.CylinderMapping or TextureMappingType.SphereMapping or TextureMappingType.MeshMappingPrimitive;

    // --- [DATUM]

    protected bool Stands => double.Abs(Frame.ZAxis * Up) < double.Sqrt(0.5d) * Up.Length;

    protected Plane Level {
        get {
            Vector3d right = Vector3d.CrossProduct(Up, Frame.ZAxis);
            return Stands ? new Plane(Frame.Origin, right, Vector3d.CrossProduct(Frame.ZAxis, right)) : Frame;
        }
    }

    protected static double Turn(Plane level, Vector3d along) => double.Atan2(along * level.YAxis, along * level.XAxis);

    public MaterialPlacement Aligned(Vector3d edge = default) {
        Plane level = Level;
        (double sine, double cosine) = double.SinCos(double.Ieee754Remainder(Turn(level, edge), double.Pi / 2d));
        return this with { Frame = new Plane(level.Origin, cosine * level.XAxis + sine * level.YAxis, cosine * level.YAxis - sine * level.XAxis) };
    }

    public Option<MaterialPlacement> Spanning(Point3d end, LengthUnit units, double tolerance) {
        Vector3d along = Frame.ClosestPoint(end) - Frame.Origin;
        return Conversions.Present(IsMeasured && along.Length > tolerance, along).Map(axis => this with {
            Frame = new Plane(Frame.Origin, axis, Vector3d.CrossProduct(Frame.Normal, axis)),
            Width = Some(Quantities.From(axis.Length, units)),
        });
    }

    // --- [REPEAT]

    public MaterialPlacement Closing(UnitsNet.Length around, Option<UnitsNet.Length> repeat = default)
        => (Width || repeat).Map(width => this with { Width = Some(around / double.Max(1d, double.Round((around.Meters / width.Meters).ToDouble()))) }).IfNone(this);

    protected Vector2d Size(Option<UnitsNet.Length> repeat, LengthUnit units) {
        double width = Quantities.As((Width || repeat).IfNone(static () => UnitsNet.Length.FromMeters(1d)), units);
        return new Vector2d(width, Height.Map(height => Quantities.As(height, units)).IfNone(width));
    }

    protected static Transform Repeated(Vector2d size, double turn)
        => Transform.Diagonal(1d / size.X, 1d / size.Y, 1d) * Transform.Rotation(-turn, Vector3d.ZAxis, Point3d.Origin);

    // --- [MAPPING]

    internal int ChannelOn(Seq<RhinoObject> owners) => Shape switch {
        TextureMappingType.OcsMapping => 0,
        _ => Channel.IfNone(() => TexturePlacement.AvailableChannel(owners)),
    };

    public virtual MaterialPlacement OnMesh() => this;

    internal MaterialAppearance Applied(MaterialAppearance appearance, int channel) => Shape switch {
        TextureMappingType.None => appearance,
        _ => appearance.Mapped(channel, Width || appearance.Repeat),
    };

    public abstract IO<Seq<TexturePlacement>> Laid(RhinoDoc doc, Option<UnitsNet.Length> repeat, int channel, Seq<(GeometryBase Shape, Transform Motion)> shapes);

    public IO<Seq<Seq<Mesh>>> Meshed(RhinoDoc doc, Option<UnitsNet.Length> repeat, int channel, Seq<(GeometryBase Shape, Transform Motion)> shapes)
        => (from meshing in use(Calls.Of(() => MeshingParameters.DocumentCurrentSetting(doc)))
            from laid in OnMesh().Laid(doc, repeat, channel, shapes)
            from meshes in laid.IsEmpty
                ? shapes.MapM(row => Tessellated(doc, row.Shape))
                : shapes.Zip(laid).Strict().MapM(row => row.Second.Projected(meshing, row.First.Shape))
            select meshes).OnMainThread;

    protected static Fin<Seq<Option<Transform>>> Locals(Seq<(GeometryBase Shape, Transform Motion)> shapes)
        => Calls.Each(shapes, Fin<Option<Transform>> (row, index) => (row.Motion.IsIdentity, row.Motion.TryGetInverse(out Transform inverse)) switch {
            (true, _) => Option<Transform>.None,
            (false, true) => Some(inverse),
            (false, false) => Fault.Of(RhinoReason.Invalid, row.Motion, index),
        });

    protected static IO<GeometryBase> Standing((GeometryBase Shape, Transform Motion) row)
        => row.Motion.IsIdentity ? IO.pure(row.Shape) : Scopes.Acquired(Calls.Copied(row.Shape, copy => copy.Transform(row.Motion)));

    protected static IO<Seq<Mesh>> Tessellated(RhinoDoc doc, GeometryBase shape)
        => use(Calls.Of(() => MeshingParameters.DocumentCurrentSetting(doc)))
            .Bind(meshing => Scopes.Acquired(IO.lift(() => MeshRequest.Tessellate(shape, MeshType.Render, Some(meshing)).Map(static parts => toSeq(parts)))));

    protected static IO<Seq<T>> Surfaces<T>(GeometryBase shape, Func<Surface, T> read)
        => shape switch {
            Brep brep => IO.lift(() => toSeq(brep.Faces).Map(face => read(face)).Strict()),
            Extrusion extrusion => use(Calls.Of(() => extrusion.ToBrep(splitKinkyFaces: true))).Bind(brep => Surfaces(brep, read)).Bracket(),
            Surface surface => IO.lift(() => Seq(read(surface))),
            _ => IO.pure(Seq<T>()),
        };

    protected static IO<TextureMapping> MeshMapping(Plane datum, Transform repeated, double width, Seq<Seq<(Point3d At, Point2d Lengths)>> faces)
        => from present in IO.lift(Fault.Unless(!faces.IsEmpty, RhinoReason.Missing, nameof(Mesh.Faces)))
           from sheet in use(static () => new Mesh())
           let local = Transform.PlaneToPlane(datum, Plane.WorldXY)
           from drawn in IO.lift(() => {
               double grain = width / (1 << 20);
               Seq<(Point3d At, Point2d Lengths)> corners = faces.Flatten().Strict();
               sheet.Vertices.UseDoublePrecisionVertices = true;
               sheet.Vertices.AddVertices(corners.Map(corner => local * corner.At));
               _ = sheet.TextureCoordinates.SetTextureCoordinates([.. corners.Map(corner =>
                   new Point2f(grain * double.Round(corner.Lengths.X / grain), grain * double.Round(corner.Lengths.Y / grain)))]);
               _ = sheet.Faces.AddFaces(faces.Zip(faces.Scan(0, static (at, face) => at + face.Count), static (face, at) => new MeshFace(at, at + 1, at + 2, at + face.Count - 1)));
               return sheet.Vertices.CombineIdentical(ignoreNormals: true, ignoreAdditional: false);
           })
           from mapping in Scopes.Acquired(Calls.Of(() => TextureMapping.CreateCustomMeshMapping(sheet)))
           from stated in IO.lift(() => {
               mapping.Projection = Projection.ClosestPoint;
               mapping.PrimitiveTransform = local;
               mapping.NormalTransform = local with { M03 = 0d, M13 = 0d, M23 = 0d };
               mapping.UvwTransform = repeated;
               return mapping;
           })
           select stated;
}

public sealed record PlacedFace(Plane Frame, Interval Across, Interval Up) {
    public Option<Vector2d> Repeat { get; init; }

    internal Seq<(Point3d At, Point2d Lengths)> Corners(Vector2d own, Vector2d shared)
        => Seq((X: Across.T0, Y: Up.T0), (X: Across.T1, Y: Up.T0), (X: Across.T1, Y: Up.T1), (X: Across.T0, Y: Up.T1))
            .Map(at => (Frame.PointAt(at.X, at.Y), new Point2d(at.X * shared.X / own.X, at.Y * shared.Y / own.Y))).Strict();
}

public sealed record MappedPlacement(TextureMappingType Shape) : MaterialPlacement(Shape) {
    public Seq<PlacedFace> Faces { get; init; }

    public override MaterialPlacement OnMesh() => Shape switch {
        TextureMappingType.OcsMapping => this with { Shape = TextureMappingType.BoxMapping, Up = Stands ? Frame.YAxis : Frame.ZAxis },
        _ => this,
    };

    public override IO<Seq<TexturePlacement>> Laid(RhinoDoc doc, Option<UnitsNet.Length> repeat, int channel, Seq<(GeometryBase Shape, Transform Motion)> shapes)
        => (from units in DocumentUnits.Read(doc)
            from locals in IO.lift(() => Locals(shapes))
            from mappings in Mappings(units, Size(repeat, units.Length), shapes)
            select mappings.Zip(locals, (mapping, local) => new TexturePlacement(Shape is TextureMappingType.OcsMapping ? ObjectAttributes.OCSMappingChannelId : channel, mapping) {
                Local = local,
            }).Strict()).OnMainThread;

    private IO<Seq<TextureMapping>> Mappings(DocumentUnits units, Vector2d size, Seq<(GeometryBase Shape, Transform Motion)> shapes) {
        Transform repeated = Repeated(size, Turn(Level, Frame.XAxis));
        Transform flat = Lengths(2d, -1d, 2d, -1d);
        Interval span = new(-1d, 1d);
        Vector2d stated = Faces.Head.Bind(static face => face.Repeat).IfNone(size);
        return Shape switch {
            TextureMappingType.None => IO.pure(Seq<TextureMapping>()),
            TextureMappingType.SurfaceParameters => Shared(Scopes.Acquired(Calls.Of(TextureMapping.CreateSurfaceParameterMapping))),
            TextureMappingType.OcsMapping => Shared(Scopes.Acquired(Calls.Of(() => TextureMapping.CreateOcsMapping(Boxed(Frame))))),
            TextureMappingType.PlaneMapping => Shared(Repeating(() => TextureMapping.CreatePlaneMapping(Level, span, span, span), flat)),
            TextureMappingType.BoxMapping => Shared(Repeating(() => TextureMapping.CreateBoxMapping(Boxed(Level), span, span, span, capped: true), flat)),
            TextureMappingType.CylinderMapping => shapes.MapM(row => Standing(row).Bind(Wound)),
            TextureMappingType.SphereMapping => shapes.MapM(row => Standing(row).Bind(Domed)),
            TextureMappingType.MeshMappingPrimitive => Shared(MeshMapping(Frame, Repeated(stated, 0d), stated.X, Faces.Map(face => face.Corners(face.Repeat.IfNone(size), stated)).Strict())),
            _ => IO.fail<Seq<TextureMapping>>(Fault.Of(RhinoReason.Unsupported, Shape)),
        };

        static Transform Lengths(double across, double left, double up, double foot) => Transform.Translation(left, foot, 0d) * Transform.Diagonal(across, up, 1d);

        Plane Boxed(Plane face) => Stands ? new Plane(face.Origin, face.XAxis, -face.ZAxis) : face;

        IO<Seq<TextureMapping>> Shared(IO<TextureMapping> made) => made.Map(mapping => shapes.Map(_ => mapping).Strict());

        IO<TextureMapping> Repeating(Func<TextureMapping?> create, Transform lengths, [CallerArgumentExpression(nameof(create))] string expression = "")
            => Scopes.Acquired(Calls.Of(create, expression)).Bind(mapping => IO.lift(() => {
                mapping.UvwTransform = repeated * lengths;
                return mapping;
            }));

        IO<TextureMapping> Wound(GeometryBase shape)
            => Surfaces(shape, surface => Conversions.Present(surface.TryGetFiniteCylinder(out Cylinder cylinder, units.Tolerances.Absolute), cylinder)).Bind(found => {
                Plane level = new(Point3d.Origin, Up);
                BoundingBox bounds = shape.GetBoundingBox(level);
                Cylinder drum = found.Somes().Head.IfNone(() => new Cylinder(new Circle(
                    new Plane(level.PointAt(bounds.Center.X, bounds.Center.Y, bounds.Center.Z), Up), (bounds.Diagonal.X + bounds.Diagonal.Y) / 4d)));
                Vector3d axis = drum.Axis * Up < 0d ? -drum.Axis : drum.Axis;
                Point3d foot = drum.Center + (Frame.Origin - drum.Center) * axis * axis;
                return Repeating(() => TextureMapping.CreateCylinderMapping(new Cylinder(new Circle(Facing(foot - axis, axis, Frame.Origin - foot), drum.Radius), 2d), capped: false),
                    Lengths(double.Tau * drum.Radius, -double.Pi * drum.Radius, 2d, -1d));
            });

        IO<TextureMapping> Domed(GeometryBase shape)
            => from found in Surfaces(shape, surface => Conversions.Present(surface.TryGetSphere(out Sphere sphere, units.Tolerances.Absolute), sphere))
               from sphere in found.Somes().Head.Match(Some: IO.pure, None: () => Fitted(shape))
               let axis = Up / Up.Length
               let datum = (Frame.Origin - sphere.Center) * axis
               let level = double.Clamp(double.Max(datum, shape.GetBoundingBox(new Plane(sphere.Center, axis)).Min.Z), -sphere.Radius, sphere.Radius)
               let latitude = double.Asin(level / sphere.Radius)
               let girth = sphere.Radius * double.Cos(latitude) switch { > RhinoMath.SqrtEpsilon and var share => share, _ => 1d }
               from mapping in Repeating(() => TextureMapping.CreateSphereMapping(new Sphere(Facing(sphere.Center, axis, Frame.Origin - sphere.Center), sphere.Radius)),
                   Lengths(double.Tau * girth, -double.Pi * girth, double.Pi * sphere.Radius, level - datum - sphere.Radius * (latitude + double.Pi / 2d)))
               select mapping;
    }

    // --- [ROUND_SHAPES]

    private static IO<Sphere> Fitted(GeometryBase shape)
        => Scopes.Acquired(IO.lift(() => MeshRequest.Tessellate(shape, MeshType.Render).Map(static parts => toSeq(parts))))
            .Bind(parts => IO.lift(Fin<Sphere> () => Sphere.FitSphereToPoints(parts.Bind(static part => toSeq(part.Vertices.ToPoint3dArray()))) switch {
                { IsValid: true } sphere => sphere,
                _ => Fault.Of(RhinoReason.Mismatched, shape.ObjectType),
            }));

    private static Plane Facing(Point3d origin, Vector3d axis, Vector3d toward) {
        Vector3d across = toward - toward * axis * axis;
        Vector3d back = across.Length > RhinoMath.SqrtEpsilon ? -across : new Plane(origin, axis).XAxis;
        return new Plane(origin, back, Vector3d.CrossProduct(axis, back));
    }
}
