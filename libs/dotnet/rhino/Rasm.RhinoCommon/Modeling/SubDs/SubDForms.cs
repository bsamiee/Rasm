using System.Collections.Generic;
using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Modeling.Curves;
using Rasm.RhinoCommon.Modeling.Meshes;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.RhinoCommon.Modeling.Surfaces;
using Rasm.RhinoCommon.Units;
using Rasm.Traversals;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Modeling.SubDs;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record PrimitiveSubD : ISingleOperation<GeometricPrimitive, SubD> {
    public FaceDivisions Divisions { get; init; } = new FaceDivisions.Counts { Around = 8 };
    public Option<SphereTiling> SphereTiling { get; init; }
    public SubDEndCapStyle Cap { get; init; } = SubDEndCapStyle.Quads;
    public SubDEdgeTag CapEdges { get; init; } = SubDEdgeTag.Crease;
    public double Sharpness { get; init; } = SubDEdgeSharpness.SmoothValue;
    public SubDComponentLocation VertexLocation { get; init; } = SubDComponentLocation.Surface;

    public IO<SubD> Run(Conditions conditions, GeometricPrimitive primitive)
        => IO.lift(Fault.Unless(Stated(Cap, SubDEndCapStyle.Unset) && Stated(CapEdges, SubDEdgeTag.Unset)
                && Stated(VertexLocation, SubDComponentLocation.Unset) && SubDEdgeSharpness.IsValidValue(Sharpness, creaseResult: true),
                RhinoReason.Invalid, (Cap, CapEdges, VertexLocation, Sharpness)))
            .Bind(_ => IO.lift(Fault.Unless(primitive is Box || Sharpness == SubDEdgeSharpness.SmoothValue, RhinoReason.Unsupported, (primitive, Sharpness))))
            .Bind(_ => primitive.Made(
                _ => FromMesh(primitive),
                box => IO.lift(() => Divisions.Flat(box.X.Length, box.Y.Length, box.Z.Length))
                    .Bind(faces => Calls.Of(() => SubD.CreateSubDBox(box, Sharpness, (uint)faces.X, (uint)faces.Y, (uint)faces.Z))),
                round =>
                    from covered in IO.lift(() => round.Covered(SphereTiling))
                    from region in IO.lift(() => round.Region(bottom: true, top: true))
                    from faces in IO.lift(() => Divisions.Round(region))
                    from made in (covered.ToSeq(), round.IsEntire, round.Primitive) switch {
                        ([var row, ..], _, _) => Calls.Of(() => row.Cover.Smoothed(row.Sphere, VertexLocation, (uint)row.Cover.Subdivisions(faces.Around))),
                        (_, true, Sphere sphere) => Calls.Of(() => SubD.CreateGlobeSphere(sphere, VertexLocation, (uint)faces.Along, (uint)faces.Around)),
                        (_, true, Cylinder { Height1: var one, Height2: var two } cylinder) => Calls.Of(() => SubD.CreateFromCylinder(
                            cylinder with { Height1 = double.Min(one, two), Height2 = double.Max(one, two) }, (uint)faces.Around, (uint)faces.Along, Cap, CapEdges, VertexLocation)),
                        (_, _, Sphere or Cylinder or Cone or TruncatedCone or Torus or null) => FromMesh(primitive),
                    }
                    select made));

    private static bool Stated<T>(T value, T unset) where T : struct, Enum => Enum.IsDefined(value) && !EqualityComparer<T>.Default.Equals(value, unset);

    private IO<SubD> FromMesh(GeometricPrimitive primitive)
        => (from mesh in Scopes.Acquired(new PrimitiveMesh {
            Divisions = Divisions,
            Caps = (Cap is not SubDEndCapStyle.None, Cap is not SubDEndCapStyle.None),
            CapFaces = Cap switch {
                SubDEndCapStyle.Quads => CapFaces.Quads,
                SubDEndCapStyle.Ngon => CapFaces.Ngon,
                SubDEndCapStyle.Triangles or SubDEndCapStyle.None or SubDEndCapStyle.Unset => CapFaces.Triangles,
            },
        }.Made(primitive, split: false))
            from options in use(() => new SubDCreationOptions {
                ConvexCornerTest = SubDCreationOptions.ConvexCornerOption.AtMeshCorner,
                InteriorCreaseTest = CapEdges is SubDEdgeTag.Crease ? SubDCreationOptions.InteriorCreaseOption.AtMeshDoubleEdge : SubDCreationOptions.InteriorCreaseOption.None,
            })
            from subd in Scopes.Transfer(Calls.Of(() => SubD.CreateFromMesh(mesh, options)), made =>
                when(VertexLocation is SubDComponentLocation.Surface,
                        Calls.Accepted(() => made.InterpolateSurfacePoints([.. made.Vertices.Select(static vertex => vertex.ControlNetPoint)])))
                    .As().Map(_ => made))
            select subd).Bracket();
}

public sealed record SubDConversion : IOperation<Seq<GeometryBase>, Shapes<SubD>> {
    public Option<Func<SubDCreationOptions>> MeshOptions { get; init; }
    public SubDFromSurfaceMethods SurfaceMethod { get; init; } = SubDFromSurfaceMethods.SubDFriendlyFit;
    public bool Corners { get; init; } = true;
    public Option<(bool CreaseEdges, bool PreserveSymmetry)> Joined { get; init; }

    public IO<Shapes<SubD>> Run(Conditions conditions, Seq<GeometryBase> sources) {
        IO<Seq<Seq<SubD>>> converted =
            from method in IO.lift(Conversions.Known(SurfaceMethod)
                .Bind(static method => Fault.Unless(method is not SubDFromSurfaceMethods.Unset, RhinoReason.Invalid, method)))
            from pieces in IO.lift(() => Calls.Each(sources, Pieces))
            from options in MeshOptions.Traverse(static create => use(create)).As()
            from made in Scopes.Transfer(pieces.Map((own, index) => Scopes.Transfer(own.Map(piece => Converted(piece, options)))
                | @catch(error => IO.fail<Seq<SubD>>(error.Indexed(index)))))
            select made;
        return Calls.OnGeometry(sources, Joined.Match(
            Some: join => Scopes.Acquired(converted.Map(static made => made.Flatten().Strict()))
                .Bind(pieces => Calls.Many(() => SubD.JoinSubDs(pieces, conditions.Tolerances.Absolute, join.CreaseEdges, join.PreserveSymmetry)))
                .Map(joined => new Shapes<SubD>(joined) { Sources = joined is [_] ? [toSeq(Range(0, sources.Count)).Strict()] : [] }),
            None: () => converted.Map(Shapes<SubD>.Sourced)).Bracket());
    }

    private static Fin<Seq<GeometryBase>> Pieces(GeometryBase source, int index)
        => source switch {
            BrepFace { IsSurface: false } face => Fault.Of(RhinoReason.Unsupported, (ComponentIndexType.BrepFace, face.FaceIndex), index),
            Mesh or SubD or Surface => Seq(source),
            Brep brep => Calls.Each(toSeq(brep.Faces), static (face, at) => Fault.Unless(face.IsSurface, RhinoReason.Unsupported, (ComponentIndexType.BrepFace, at))
                .Map(_ => (GeometryBase)face.UnderlyingSurface())).MapFail(error => error.Indexed(index)),
            _ => Fault.Of(RhinoReason.Mismatched, source.ObjectType, index),
        };

    private IO<SubD> Converted(GeometryBase piece, Option<SubDCreationOptions> options)
        => piece switch {
            SubD subd => Calls.Copied(subd),
            Mesh mesh => Calls.Of(() => SubD.CreateFromMesh(mesh, options.ValueUnsafe())),
            _ => Calls.Of(() => SubD.CreateFromSurface((Surface)piece, SurfaceMethod, Corners)),
        };
}

public readonly record struct SubDRegion(uint Component, ushort Depth, Seq<ushort> Subdivisions, bool Reversed, bool Transient) {
    public bool Complete => Depth == Subdivisions.Count;

    internal static unsafe SubDRegion Read(rhino_subd_region region)
        => new(region.component, region.depth, LanguageExt.Seq.createRange(new ReadOnlySpan<ushort>(region.subdivisions, region.subdivision_count)), region.reversed, region.transient);
}

public sealed record LimitShapes : Shapes<NurbsSurface> {
    public Seq<(NurbsSurface Surface, SubDRegion Face, (SubDRegion South, SubDRegion East, SubDRegion North, SubDRegion West) Edges, Seq<uint> Vertices)> Patches { get; }

    public LimitShapes(params Seq<(NurbsSurface Surface, SubDRegion Face, (SubDRegion South, SubDRegion East, SubDRegion North, SubDRegion West) Edges, Seq<uint> Vertices)> patches)
        : base(patches.Map(static patch => patch.Surface).Strict()) => Patches = patches;
}

public sealed record LimitPatches(SubD.NurbsSurfaceType Size) : IOperation<SubD, LimitShapes> {
    public unsafe IO<LimitShapes> Run(Conditions conditions, SubD subject)
        => Scopes.Acquired(Calls.Copied(subject)).Bind(own => IO.lift(() => Native.GeometryRows(Size,
            static (rhino_subd_patch_region row, Option<GeometryBase> value) => Calls.Validated<NurbsSurface>(value.ValueUnsafe(), row.face.component).Map(surface => (surface, SubDRegion.Read(row.face),
                (SubDRegion.Read(row.edges[0]), SubDRegion.Read(row.edges[1]), SubDRegion.Read(row.edges[2]), SubDRegion.Read(row.edges[3])),
                Seq(row.vertices[0], row.vertices[1], row.vertices[2], row.vertices[3]))),
            patches => NativeMethods.rhino_subd_patches_read((ON_Geometry*)Interop.NativeGeometryConstPointer(own), (byte)Size, *patches), own)
            .Map(static patches => new LimitShapes(patches)))).Bracket();
}

public closed record SubDLoft : ISingleOperation<Seq<SurfaceSection>, SubD> {
    public sealed record Sections([property: Range(1, int.MaxValue)] int Divisions) : SubDLoft {
        public bool Creases { get; init; }
    }

    public sealed record OnRail(Rail Rail) : SubDLoft;
    public sealed record OnRails(Curve First, Curve Second) : SubDLoft;

    public bool Closed { get; init; }
    public bool Corners { get; init; }

    public IO<SubD> FromChains(Conditions conditions, Seq<SubDChain> sections)
        => sections.Map(static (chain, index) => Scopes.Acquired(chain.Curve(forLoft: true)) | @catch(error => IO.fail<NurbsCurve>(error.Indexed(index)))).MapM(identity)
            .Bind(curves => Run(conditions, [.. curves])).Bracket();

    public IO<SubD> Run(Conditions conditions, Seq<SurfaceSection> sections) {
        Seq<GeometryBase> rails = this switch { Sections => [], OnRail one => one.Rail.Guides, OnRails two => [two.First, two.Second] };
        return Calls.OnGeometry(rails + sections.Bind(static section => section.Held), (this switch {
            Sections loft =>
                from valid in IO.lift(Fault.Unless(loft.Divisions > 0, RhinoReason.OutOfRange, loft.Divisions))
                from profiles in Lowered(sections)
                from made in Calls.Of(() => SubD.CreateFromLoft(profiles, Closed, Corners, loft.Creases, loft.Divisions))
                select made,
            OnRail { Rail: var rail } =>
                from frame in IO.lift(() => rail.ForSweep)
                from supported in IO.lift(Fault.Unless(frame.Frame is not SweepFrame.AlignWithSurface, RhinoReason.Unsupported, frame.Frame))
                from path in rail.Path.Nurbs
                from laid in SurfaceSection.Repeated(conditions, rail, sections)
                from profiles in Lowered(sections is [ValueTuple<Curve, Plane, Spacing, LawPlacement>]
                    ? laid.Map(static section => section is ValueTuple<Curve, GeometryAddress>(var shape, _) ? new SurfaceSection(shape) : section)
                    : sections)
                from made in Calls.Of(() => SubD.CreateFromSweep(path, profiles, Closed, Corners, frame.Frame is SweepFrame.Roadlike, frame.Up))
                select made,
            OnRails two =>
                from first in two.First.Nurbs
                from second in two.Second.Nurbs
                from profiles in Lowered(sections)
                from made in Calls.Of(() => SubD.CreateFromSweep(first, second, profiles, Closed, Corners))
                select made,
        }).Bracket());
    }

    private static IO<Seq<NurbsCurve>> Lowered(Seq<SurfaceSection> sections)
        => from order in IO.lift(() => SectionOrder.Of(sections))
           from drawn in IO.lift(Fault.Unless(order.Start.IsNone && order.End.IsNone, RhinoReason.Unsupported, (order.Start, order.End)))
           from curves in order.Plain
           from lowered in curves.Map(static (curve, index) => curve.Nurbs | @catch(error => IO.fail<NurbsCurve>(error.Indexed(index)))).MapM(identity)
           select lowered;
}
