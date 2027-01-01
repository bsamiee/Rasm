using System.Collections.Generic;
using System.Numerics;
using MaterialStudio.Editing;
using NetTopologySuite.Geometries;
using NetTopologySuite.Geometries.Prepared;
using NetTopologySuite.Operation.Union;
using Rasm.Geometry;
using Rasm.Geometry.Curves;
using Rasm.Masonry;
using Rasm.Materials;
using Rasm.Materials.Layouts;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Materials;
using Rasm.RhinoCommon.Modeling.Placement;
using Rasm.RhinoCommon.PlugIns.Input;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Units;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;

namespace MaterialStudio.Surfaces;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [FACES]

internal sealed record WallFace(SurfaceTarget Target, Rhino.Geometry.Plane Frame, ArcPolygon Outline, Tolerances Tolerances) {
    private readonly Bounds _box = Outline.Bounds;
    private readonly Seq<(Complex From, Complex To)> _sides = Outline.Flattened(Tolerances.Absolute).Bind(static line => line.Zip(line.Tail, static (from, to) => (from, to))).Strict();

    public ArcPolygon Outline { get; } = Outline;
    internal Seq<Placed<MasonryOpening>> Arches { get; init; }
    internal Interval Across => new(_box.Min.X, _box.Max.X);
    internal Interval Up => new(_box.Min.Y, _box.Max.Y);

    internal static IO<Seq<(GeometryBase Shape, Option<WallFace> Flat)>> Read(RhinoObject owner, SurfaceTarget target, Tolerances tolerances)
        => from shape in owner.Geometry.DuplicateFaces(target.Face.IsSet ? [target.Face] : [])
           from solid in shape is Extrusion extrusion ? Scopes.Acquired(Calls.Of(() => extrusion.ToBrep(splitKinkyFaces: true))).Map(static brep => (GeometryBase)brep) : IO.pure(shape)
           from openings in IO.lift(() => owner.Placements<MasonryOpening>())
           select solid is Brep brep ? toSeq(brep.Faces).Map(face => (Shape: (GeometryBase)face, Flat: Flat(face, target, tolerances)
               .Map(flat => flat with { Arches = flat.Facing(openings) }))).Strict() : [(solid, None)];

    internal Seq<Placed<MasonryOpening>> Facing(Seq<Placed<MasonryOpening>> openings)
        => openings.Filter(opening => double.Abs(Frame.DistanceTo(opening.Origin)) <= Tolerances.Absolute && opening.Z * Frame.ZAxis < 0d).Strict();

    internal Seq<Interval> Piers => Upright(identity);
    internal Seq<Interval> Openings => Upright(static spans => spans.Zip(spans.Tail, static (left, right) => new Interval(left.T1, right.T0)).Strict());

    internal Seq<(double At, bool Below)> Ledges {
        get {
            return Outline.Rings.Flatten().Bind(side => side.IsLine
                    ? Level(side.Start.Imaginary, side.End) ? Seq((side.Start + side.End) / 2d) : []
                    : Seq(side.Bounds.Min.Y, side.Bounds.Max.Y).Filter(at => !Level(at, side.Start) && !Level(at, side.End)).Map(at => new Complex(side.Center.Real, at)))
                .Map(at => (At: at.Imaginary, Below: Solid(at.Imaginary - 2d * Tolerances.Absolute).Exists(span => span.IncludesParameter(at.Real)))).Distinct().Strict();

            bool Level(double at, Complex corner) => double.Abs(corner.Imaginary - at) <= Tolerances.Absolute;
        }
    }

    internal Seq<(Point3d From, Point3d To)> Lying(bool level, double at) {
        return _sides.Filter(side => On(side.From) && On(side.To)).Map(side => (Place(side.From), Place(side.To))).Strict();

        bool On(Complex corner) => double.Abs((level ? corner.Imaginary : corner.Real) - at) <= Tolerances.Absolute;
        Point3d Place(Complex corner) => Frame.PointAt(corner.Real, corner.Imaginary);
    }

    internal Seq<Primitive> Courses(double from, double pitch)
        => toSeq(Range((int)double.Ceiling((Up.T0 - from) / pitch), (int)double.Floor(Up.Length / pitch) + 1)).Map(course => from + course * pitch)
            .Bind(level => Solid(level).Map<Primitive>(span => new Primitive.Path(Frame.PointAt(span.T0, level), Frame.PointAt(span.T1, level)))).Strict();

    internal WallFace Moved(double along, double up)
        => new(Target, Frame with { Origin = Frame.PointAt(-along, -up) }, Outline.Placed(new Complex(along, up), Complex.One), Tolerances) { Arches = Arches };

    internal bool Meets(WallFace next) {
        Vector3d apart = next.Frame.PointAt(next.Across.T0, 0d) - Frame.PointAt(Across.T1, 0d);
        return Frame.YAxis.IsParallelTo(next.Frame.YAxis, Tolerances.Angle) is 1 && (apart - apart * Frame.YAxis * Frame.YAxis).Length <= Tolerances.Absolute;
    }

    internal bool Turns(WallFace next) => Frame.ZAxis.IsParallelTo(next.Frame.ZAxis, Tolerances.Angle) is not 1;

    internal static Seq<SurfaceTarget> Targets(ReachedSurface surface)
        => (surface.Faces.IsEmpty ? Seq(ComponentIndex.Unset) : surface.Faces).Map(face => new SurfaceTarget(surface.Placed.Object.Id, face)).Strict();

    private Seq<Interval> Solid(double level)
        => toSeq(_sides.Filter(side => (side.From.Imaginary > level) != (side.To.Imaginary > level))
            .Map(side => double.Lerp(side.From.Real, side.To.Real, (level - side.From.Imaginary) / (side.To.Imaginary - side.From.Imaginary))).Order().Chunk(2))
            .Filter(static pair => pair.Length is 2).Map(static pair => new Interval(pair[0], pair[1])).Strict();

    private Seq<Interval> Upright(Func<Seq<Interval>, Seq<Interval>> read) {
        Seq<double> levels = toSeq(_sides.Map(static side => side.From.Imaginary).Distinct().Order()).Strict();
        return levels.Zip(levels.Tail, (low, high) => read(Solid((low + high) / 2d))).Flatten().Filter(span => Stands(span.T0) && Stands(span.T1)).Distinct().Strict();

        bool Stands(double at) => _sides.Exists(side => double.Abs(side.From.Real - at) <= Tolerances.Absolute && double.Abs(side.To.Real - at) <= Tolerances.Absolute);
    }

    private static Option<WallFace> Flat(BrepFace face, SurfaceTarget target, Tolerances tolerances)
        => from outer in Optional(face.OuterLoop)
           where face.IsPlanar(tolerances.Absolute)
           let normal = face.NormalAt(face.Domain(0).Mid, face.Domain(1).Mid) * (face.OrientationIsReversed ? -1d : 1d)
           let up = double.Abs(normal.Z) > 1d - RhinoMath.SqrtEpsilon ? Vector3d.YAxis : Vector3d.ZAxis - normal.Z * normal
           let frame = new Rhino.Geometry.Plane(face.PointAt(face.Domain(0).Mid, face.Domain(1).Mid), Vector3d.CrossProduct(up, normal), up)
           from shell in Ring(outer, frame, tolerances.Absolute)
           from holes in toSeq(face.Loops).Filter(static loop => loop.LoopType is BrepLoopType.Inner).Traverse(loop => Ring(loop, frame, tolerances.Absolute)).As()
           let outline = new ArcPolygon(shell, holes)
           let left = outline.Bounds.Min.X
           select new WallFace(target, frame with { Origin = frame.PointAt(left, 0d) }, outline.Placed(new Complex(-left, 0d), Complex.One), tolerances);

    private static Option<Seq<ArcVertex>> Ring(BrepLoop loop, Rhino.Geometry.Plane frame, double tolerance) {
        const int Quarters = 4;
        using Curve? bound = loop.To3dCurve();
        return from curve in Optional(bound)
               let spans = toSeq(curve.SpanVector())
               where spans.Count > 1
               let divisions = spans.Zip(spans.Tail, static (low, high) => new Interval(low, high))
                   .Bind(span => toSeq(Range(0, Quarters)).Map(step => span.ParameterAt((double)step / Quarters))).Add(spans[^1]).Strict()
               let ring = ArcPolygon.Traced(at => curve.PointAt(at).ToComplex(frame), divisions, tolerance).Init.Strict()
               where ring.Count > 1
               select ring;
    }
}

internal sealed record LaidFace(WallFace Face, ArcPolygon Outline, Transform Standing) {
    private const double Even = 1e-5;

    public ArcPolygon Outline { get; } = Outline;
    internal Guid Wall { get; init; } = Face.Target.Object;
    internal Option<MaterialOverrides> Own { get; init; }
    internal Seq<Placed<MasonryOpening>> Openings { get; init; }
    internal MaterialPieces Read { get; init; } = LaidSurface.Unread;
    internal Bounds Box { get; } = Outline.Bounds;
    internal Transform Onto { get; } = Standing.TryGetInverse(out Transform onto) ? onto : Transform.Unset;

    internal static Option<LaidFace> Of(WallFace face, Transform to, Transform placement) {
        (Complex origin, Complex across, Complex up) = (Flat((Vector3d)(to * face.Frame.Origin)), Flat(to * face.Frame.XAxis), Flat(to * face.Frame.YAxis));
        double turn = double.Sign(across.Cross(up));
        bool even = Complex.Abs(up - turn * Complex.ImaginaryOne * across) <= Even * Complex.Abs(across);
        Seq<Seq<ArcVertex>> rings = (even ? face.Outline.Shell.Cons(face.Outline.Holes) : face.Outline.Flattened(face.Tolerances.Absolute).Map(static line => line.Init.Map(static at => new ArcVertex(at))))
            .Map(ring => ring.Map(vertex => vertex with { Position = origin + vertex.Position.Real * across + vertex.Position.Imaginary * up, Bulge = turn * vertex.Bulge }).Strict()).Strict();
        return to.TryGetInverse(out Transform back) ? Some(new LaidFace(face, new ArcPolygon(rings[0], rings.Tail), placement * back) {
            Openings = face.Arches.Map(opening => opening with { Origin = to * opening.Origin, X = to * opening.X, Y = to * opening.Y }).Strict(),
        }) : None;

        static Complex Flat(Vector3d at) => new(at.X, at.Y);
    }

    internal Seq<MaterialPiece> Pieces => Read.Pieces;
    internal double PerMeter { get; } = (Standing * Vector3d.XAxis).Length;
    internal double Slack => Face.Tolerances.Absolute / PerMeter;
    internal double Area => Outline.Area * PerMeter * PerMeter;

    internal Option<Complex> Lands(Point3d point) {
        Point3d at = Onto * point;
        return Conversions.Present(Box.Distance(at.ToVector3D()) <= Slack, new Complex(at.X, at.Y));
    }

    internal IO<LaidFace> Laid(MaterialFinish finish, MaterialUnitState units = default)
        => MaterialPieces.Of(finish.Design, LaidSurface.Request(finish, Own, this) with { State = units }).Map(pieces => this with { Read = pieces });

    internal Seq<Polyline> Drawn(bool middles)
        => LaidSurface.Lines(Read, middles, Slack).Map(line => new Polyline(line.Map(at => Standing * new Point3d(at.Real, at.Imaginary, 0d)))).Strict();

    internal double Shared(LaidFace next) => Box.Max.X - next.Box.Min.X;

    internal bool RunsOn(LaidFace next, double longest, double joint) {
        double shared = Shared(next);
        return shared >= -joint && shared <= longest + joint && Own == next.Own
            && (Standing * Foot(Box.Max.X)).DistanceTo(next.Standing * Foot(next.Box.Min.X)) <= double.Max(Face.Tolerances.Absolute, joint * PerMeter / 2d);

        Point3d Foot(double across) => new(across, Box.Min.Y, 0d);
    }
}

internal sealed record LaidMesh(Guid Wall, Seq<LaidMesh.Facet> Facets, Envelope Box) {
    internal sealed record Facet(Geometry Region, Point3d Origin, Vector3d Across, Vector3d Up) {
        internal static Option<Facet> Of((Point3d Place, Complex At) a, (Point3d Place, Complex At) b, (Point3d Place, Complex At) c) {
            (Vector3d first, Vector3d second) = (b.Place - a.Place, c.Place - a.Place);
            (Complex along, Complex beside) = (b.At - a.At, c.At - a.At);
            double turn = along.Cross(beside);
            return Conversions.Present(double.Abs(turn) > Smallest, turn).Map(held => {
                Vector3d across = (first * beside.Imaginary - second * along.Imaginary) / held;
                Vector3d up = (second * along.Real - first * beside.Real) / held;
                return new Facet(GeometryFactory.Default.CreatePolygon([Corner(a.At), Corner(b.At), Corner(c.At), Corner(a.At)]), a.Place - across * a.At.Real - up * a.At.Imaginary, across, up);
            });
        }

        internal double Area => Region.Area * Vector3d.CrossProduct(Across, Up).Length;

        internal ((long, long, long), (long, long, long), (long, long, long)) Lying(Envelope wall, double tolerance) {
            return (Rounded(At(wall.MinX, wall.MinY)), Rounded(At(wall.MaxX, wall.MinY)), Rounded(At(wall.MinX, wall.MaxY)));

            (long, long, long) Rounded(Point3d at) => (Whole(at.X), Whole(at.Y), Whole(at.Z));
            long Whole(double length) => long.CreateSaturating(double.Round(length / tolerance, MidpointRounding.ToEven));
        }

        internal Seq<Polyline> Drawn(NetTopologySuite.Index.Strtree.STRtree<LineString> lines) {
            IPreparedGeometry face = PreparedGeometryFactory.Prepare(Region);
            return toSeq(lines.Query(Region.EnvelopeInternal)).Filter(face.Intersects).Map(line => face.Covers(line) ? line : line.Intersection(Region))
                .Bind(static kept => toSeq(Range(0, kept.NumGeometries)).Map(kept.GetGeometryN)).Filter(static part => part.Length > 0d)
                .Map(part => new Polyline(part.Coordinates.Select(point => At(point.X, point.Y)))).Strict();
        }

        private Point3d At(double across, double up) => Origin + across * Across + up * Up;
    }

    private const double Smallest = 1e-12;
    private const double Beyond = 0.125;
    private const double Aside = 1e-7;
    private const int Halvings = 10;

    internal Option<MaterialOverrides> Own { get; init; }
    internal MaterialPieces Read { get; private init; } = LaidSurface.Unread;
    internal MaterialOrder Order { get; private init; } = LaidSurface.Unread.Order;
    internal double Slack { get; private init; }
    internal bool Incomplete { get; private init; }

    internal static IO<Option<LaidMesh>> Of(RhinoDoc doc, DocumentUnits units, MaterialFinish finish, PlacedObject placed, GeometryBase shape, UnitsNet.Length detail) {
        (double formed, double slack) = (finish.Formed.Meters.ToDouble(), (detail / finish.Width).ToDouble());
        return from meshing in use(() => new MeshingParameters { Tolerance = Quantities.As(detail, units.Length) })
               from triangles in MeshRequest.TriangleCorners(shape, MeshType.Render, Some(meshing))
               from read in Followed(points => finish.Repeats(doc, placed, points), triangles, slack, Halvings)
               select Unrolled(toSeq(read.Corners.Map(corner => (Place: placed.Placement * corner.Place, At: new Complex(corner.Share.X, corner.Share.Y - 1d) * formed)).Chunk(3))
                   .Choose(static at => Facet.Of(at[0], at[1], at[2])).Strict(), read.Incomplete);

        Option<LaidMesh> Unrolled(Seq<Facet> facets, bool incomplete) {
            Envelope box = facets.Fold(new Envelope(), static (held, facet) => held.ExpandedBy(facet.Region.EnvelopeInternal));
            double beyond = Beyond * formed;
            return Conversions.Present(!facets.IsEmpty, new LaidMesh(placed.Owner.Id, toSeq(facets.GroupBy(facet => facet.Lying(box, units.Tolerances.Absolute)))
                .Map(static same => same.First() with { Region = UnaryUnionOp.Union(same.Select(static facet => facet.Region)) }).Strict(),
                new Envelope(box.MinX - beyond, box.MaxX + beyond, box.MinY - beyond, box.MaxY + beyond)) { Slack = slack * formed, Incomplete = incomplete });
        }
    }

    internal double Area => Facets.Sum(static facet => facet.Area);

    internal IO<LaidMesh> Laid(MaterialFinish finish, MaterialUnitState units)
        => MaterialPieces.Of(finish.Design, LaidSurface.Request(finish, Own, new LayoutWall { Outlines = [ArcPolygon.Rectangle(Box.MinX, Box.MinY, Box.MaxX, Box.MaxY)] }) with { State = units })
            .Map(pieces => this with { Read = pieces, Order = Counted(pieces) });

    internal Seq<Polyline> Drawn(bool middles) {
        NetTopologySuite.Index.Strtree.STRtree<LineString> lines = new();
        _ = LaidSurface.Lines(Read, middles, Slack).Iter(line => {
            LineString drawn = GeometryFactory.Default.CreateLineString([.. line.Map(Corner)]);
            lines.Insert(drawn.EnvelopeInternal, drawn);
        });
        return Facets.Bind(facet => facet.Drawn(lines)).Strict();
    }

    private MaterialOrder Counted(MaterialPieces read) {
        NetTopologySuite.Index.Strtree.STRtree<MaterialPiece> units = new();
        _ = toSeq(read.Pieces.DistinctBy(static piece => (piece.Element, piece.Place))).Iter(piece => units.Insert(new Envelope(Middle(piece)), piece));
        FrozenSet<LayoutEntry> special = read.Order.Bought.Choose(static bought => bought.Kind).ToFrozenSet();
        return new([], toSeq(Facets.Bind(facet => {
            IPreparedGeometry face = PreparedGeometryFactory.Prepare(facet.Region);
            return toSeq(units.Query(facet.Region.EnvelopeInternal)).Filter(unit => face.Contains(GeometryFactory.Default.CreatePoint(Middle(unit))));
        }).GroupBy(unit => (unit.Lot, Kind: unit.Kind.Filter(special.Contains), Size: unit.Stock.IfNone(unit.Size)))).Map(static alike => new BoughtUnits(alike.Key.Lot, alike.Key.Kind,
            (UnitsNet.Length.FromMeters(alike.Key.Size.Length), UnitsNet.Length.FromMeters(alike.Key.Size.Height), UnitsNet.Length.FromMeters(alike.Key.Size.Depth)), alike.Count())).Strict(), 0);

        static Coordinate Middle(MaterialPiece piece) => Corner(piece.Middle + new Complex(Aside, 2d * Aside));
    }

    private static Coordinate Corner(Complex at) => new(at.Real, at.Imaginary);

    private static IO<(Seq<(Point3d Place, Point3d Share)> Corners, bool Incomplete)> Followed(Func<Seq<Point3d>, IO<Seq<Point3d>>> read, Seq<Point3d> triangles, double slack, int halvings) {
        Seq<Point3d> between = toSeq(triangles.Chunk(3)).Bind(static at => Seq(Middle(at[0], at[1]), Middle(at[1], at[2]), Middle(at[2], at[0])));
        return from shares in read((triangles + between).Strict())
               let parts = toSeq(triangles.Zip(shares, static (place, share) => (Place: place, Share: share)).Chunk(3)).Zip(toSeq(shares.Skip(triangles.Count).Chunk(3)))
                   .Partition(row => toSeq(Range(0, 3)).ForAll(side => Middle(row.First[side].Share, row.First[(side + 1) % 3].Share) - row.Second[side] is var off && double.Hypot(off.X, off.Y) <= slack))
               from finer in halvings is 0 || parts.Second.IsEmpty ? IO.pure((Corners: Seq<(Point3d Place, Point3d Share)>(), Incomplete: !parts.Second.IsEmpty))
                   : Followed(read, parts.Second.Bind(static row => Quartered(row.First[0].Place, row.First[1].Place, row.First[2].Place)).Strict(), slack, halvings - 1)
               select ((parts.First.Bind(static row => toSeq(row.First)) + finer.Corners).Strict(), finer.Incomplete);

        static Point3d Middle(Point3d from, Point3d to) => (from + to) / 2d;

        static Seq<Point3d> Quartered(Point3d a, Point3d b, Point3d c) {
            (Point3d ab, Point3d bc, Point3d ca) = (Middle(a, b), Middle(b, c), Middle(c, a));
            return [a, ab, ca, ab, b, bc, ca, bc, c, ab, bc, ca];
        }
    }
}

internal sealed record LaidSurface(Seq<LaidFace> Faces, Seq<LaidMesh> Meshes, int Left) {
    internal static LaidSurface Empty { get; } = new([], [], 0);
    internal static MaterialPieces Unread { get; } = new([], new MaterialOrder([], [], 0));

    internal static IO<LaidSurface> Worn(RhinoDoc doc, DocumentUnits units, MaterialFinish finish, ReachedSurface surface, Option<UnitsNet.Length> detail = default) {
        PlacedObject placed = surface.Placed;
        return (from read in WallFace.Targets(surface).MapM(target => WallFace.Read(placed.Object, target, units.Tolerances))
                let parts = read.Flatten().Strict()
                let flats = parts.Choose(static part => part.Flat).Strict()
                from lies in finish.Lying(doc, placed, flats.Map(static face => new Rectangle3d(face.Frame, face.Across, face.Up)).Strict())
                from worn in Calls.Maybe(() => placed.Object.GetRenderMaterial(surface.Faces.Head.IfNone(ComponentIndex.Unset)))
                from own in worn.Filter(material => ObjectForming.IsFormed(material) && MaterialFinish.Of(material).ToOption().Bind(identity).Exists(held => held.Design == finish.Design))
                    .Traverse(_ => MaterialOverrides.Read([placed]).Map(static held => held.Head.Map(static row => row.Overrides))).As()
                let faces = flats.Zip(lies).Choose(row => row.Second.Bind(to => LaidFace.Of(row.First, to, placed.Placement)).Map(face => face with { Wall = placed.Owner.Id, Own = own.Bind(identity) })).Strict()
                let laid = faces.Map(static face => face.Face).ToFrozenSet<WallFace>(ReferenceEqualityComparer.Instance)
                let bent = parts.Filter(part => !part.Flat.Exists(laid.Contains)).Strict()
                from meshes in detail.Traverse(finest => bent.MapM(part => LaidMesh.Of(doc, units, finish, placed, part.Shape, finest))).As()
                let followed = meshes.IfNone([]).Somes().Map(mesh => mesh with { Own = own.Bind(identity) }).Strict()
                select new LaidSurface(faces, followed, bent.Count - followed.Count)).Bracket().OnMainThread;
    }

    public static LaidSurface operator +(LaidSurface held, LaidSurface next) => new(held.Faces + next.Faces, held.Meshes + next.Meshes, held.Left + next.Left);

    internal static string Told(int left, string reason)
        => left is 0 ? "" : LocalText.Write(" {count, plural, one {One face is} other {{count, number} faces are}} left out, as {reason}.", ("count", left), ("reason", reason));

    internal static LayoutRequest Request(MaterialFinish finish, Option<MaterialOverrides> own, params Seq<LaidFace> faces)
        => Request(finish, own, own.IsSome ? WallArches.Wall(finish, faces) : new LayoutWall { Outlines = faces.Map(static face => face.Outline).Strict() });

    internal static LayoutRequest Request(MaterialFinish finish, Option<MaterialOverrides> own, LayoutWall wall)
        => own.Match(
            Some: held => new LayoutRequest { Instance = held.On(wall) },
            None: () => new LayoutRequest { Instance = MaterialInstance.Of(wall), Tile = Some((finish.Formed, finish.Formed)) });

    internal static bool IsRounded(MaterialPieces read) => read.Pieces.Exists(static piece => piece.Outline.Shell.Exists(static side => !side.IsCut && side.Bulge is not 0d));

    internal static Seq<Seq<Complex>> Lines(MaterialPieces read, bool middles, double slack)
        => (middles ? read.Middles() : read.Edges()).Map(path => ArcPolygon.Flattened(path, slack)).Strict();
}

// --- [WALLS]

internal sealed record CutPiece(LaidFace Face, MaterialPiece Piece) {
    private Bounds Box { get; } = Piece.Outline.Bounds;

    internal double Length => Box.Size.X * Face.PerMeter;
    internal double Height => Box.Size.Y * Face.PerMeter;

    internal bool Continues(Seq<LaidFace> run, int at, double header, double joint) {
        return (at > 0 && Box.Min.X - Face.Box.Min.X <= joint / 2d && Meets(run[at - 1], left: true))
            || (at + 1 < run.Count && Face.Box.Max.X - Box.Max.X <= joint / 2d && Meets(run[at + 1], left: false));

        bool Meets(LaidFace next, bool left) {
            double shared = left ? next.Shared(Face) : Face.Shared(next);
            return (shared >= header - joint ? Box.Size.X >= header : left && shared > joint / 2d && double.Abs(Box.Size.X - shared) <= joint / 2d)
                || (Box.Size.Y >= Piece.Extent.Imaginary - joint / 4d && !Face.Face.Turns(next.Face)
                    && next.Pieces.Exists(part => part.Element == Piece.Element && part.Place == Piece.Place && part.Outline.Bounds.Size.X + Box.Size.X >= Piece.Extent.Real - joint / 4d));
        }
    }

    internal bool Ends(bool level, double line, double slack) {
        double on = level ? Face.Box.Min.Y + (line - Face.Face.Up.T0) / Face.PerMeter : Face.Box.Min.X + (line - Face.Face.Across.T0) / Face.PerMeter;
        return level ? (double.Abs(Box.Min.Y - on) <= slack || double.Abs(Box.Max.Y - on) <= slack) && Box.Size.Y < Piece.Extent.Imaginary - slack
            : (double.Abs(Box.Min.X - on) <= slack || double.Abs(Box.Max.X - on) <= slack) && Box.Size.X < Piece.Extent.Real - slack;
    }
}

internal sealed record LaidRun(Seq<Seq<LaidFace>> Runs, Seq<LaidMesh> Meshes, Seq<MaterialOrder> Orders, (double Cut, double Header) Least, double Joint) {
    private const double Sliver = 0.02;

    internal int Left { get; private init; }
    internal string Omitted => LaidSurface.Told(Left, "the bond could not be traced over it")
        + (Meshes.Exists(static mesh => mesh.Incomplete) ? " Parts of curved mappings are left out where the bond could not be traced to the requested precision." : "");

    internal Seq<CutPiece> Cuts { get; } = Runs.Bind(run => run.Map((face, at) => face.Pieces
        .Filter(static piece => piece.IsCut && Shown(piece) is > Sliver and < 1d - Sliver)
        .Map(piece => new CutPiece(face, piece)).Filter(cut => !cut.Continues(run, at, Least.Header, Joint)))).Flatten().Strict();

    internal static IO<LaidRun> Read(MaterialFinish finish, LaidSurface surface, MaterialUnitState units = default)
        => (from read in surface.Faces.MapM(face => face.Laid(finish, units))
            from meshes in surface.Meshes.MapM(mesh => mesh.Laid(finish, units))
            let longest = read.Bind(static face => face.Pieces).Map(static piece => piece.Size.Length).Max(0d)
            let joint = Width(read.Bind(static face => face.Read.Joints).Strict(), beside: true)
            let least = UnitLayout.Of(finish.Design).Last.Bind(layout => layout.Least.Member.Read(finish.Design)).IfNone(0d)
            let runs = Chains(read, (face, next) => face.RunsOn(next, longest, joint))
            from orders in runs.MapM(run => run is [var only] ? IO.pure(only.Read.Order) : MaterialOrder.Of(finish.Design, LaidSurface.Request(finish, run[0].Own, run) with { State = units }))
            select new LaidRun(runs, meshes, (orders + meshes.Map(static mesh => mesh.Order)).Strict(),
                (least * (longest + joint) - 5d * joint / 4d, longest / 2d - 3d * joint / 4d), joint) { Left = surface.Left }).OffMainThread;

    internal Seq<LaidFace> Faces { get; } = Runs.Flatten().Strict();
    private Seq<MaterialPieces> Pieces => Faces.Map(static face => face.Read) + Meshes.Map(static mesh => mesh.Read);
    internal double Widest => Pieces.Bind(static read => read.Joints).Map(static joint => joint.Width).Max(0d);
    internal bool LacksShapes => Pieces.Exists(static read => read.Pieces.Exists(static piece => !piece.IsTraced));
    internal double Narrowest => Cuts.Map(static cut => cut.Length).Min(double.PositiveInfinity);
    internal int Bought => Orders.Bind(static order => order.Bought).Sum(static bought => bought.Count);

    internal int Mitered => Runs.Bind(run => run.Zip(run.Tail))
        .Filter(pair => pair.First.Face.Turns(pair.Second.Face) && pair.First.Shared(pair.Second) <= Joint / 2d)
        .Map(pair => pair.First.Pieces.Count(piece => pair.First.Box.Max.X - piece.Outline.Bounds.Max.X <= Joint / 4d)
            + pair.Second.Pieces.Count(piece => piece.Outline.Bounds.Min.X - pair.Second.Box.Min.X <= Joint / 4d))
        .Sum(identity);

    internal int Whole {
        get {
            ILookup<LaidFace, CutPiece> cuts = Cuts.ToLookup<CutPiece, LaidFace>(static cut => cut.Face, ReferenceEqualityComparer.Instance);
            return Runs.Sum(run => run.Bind(static face => face.Pieces).Filter(static piece => Shown(piece) > Sliver).Map(static piece => (piece.Element, piece.Place))
                .AsEnumerable().Except(run.SelectMany(face => cuts[face]).Select(static cut => (cut.Piece.Element, cut.Piece.Place))).Count());
        }
    }

    internal Seq<(Guid Wall, Seq<Polyline> Lines, bool Meshed)> Drawn(bool middles)
        => (Faces.Map(face => (face.Wall, face.Drawn(middles), false)) + Meshes.Map(mesh => (mesh.Wall, mesh.Drawn(middles), true))).Strict();

    internal bool IsShort(CutPiece cut) => cut.Length < Least.Cut * cut.Face.PerMeter;

    internal Option<CutPiece> Cut(Seq<WallFace> faces, bool level, double line) {
        FrozenSet<WallFace> wall = faces.ToFrozenSet<WallFace>(ReferenceEqualityComparer.Instance);
        return Optional(Cuts.Filter(cut => wall.Contains(cut.Face.Face) && cut.Ends(level, line, Joint / 4d)).MinBy(cut => level ? cut.Height : cut.Length));
    }

    internal (Option<CutPiece> Left, Option<CutPiece> Right) Beside((Seq<WallFace> Faces, Seq<double> Ends) wall, double at, double tolerance)
        => (Conversions.Present(wall.Ends.Filter(end => end <= at + tolerance).Max(double.NegativeInfinity)).Bind(end => Cut(wall.Faces, level: false, end)),
            Conversions.Present(wall.Ends.Filter(end => end >= at - tolerance).Min(double.PositiveInfinity)).Bind(end => Cut(wall.Faces, level: false, end)));

    internal Option<BrickCorner> Corner(FaceHit hit)
        => from landed in Faces.Filter(face => face.Wall == hit.Object.Id && (!face.Face.Target.Face.IsSet || face.Face.Target.Face == hit.Face))
               .Choose(face => face.Lands(hit.At).Map(at => (Face: face, At: at))).Head
           let laid = landed.Face
           let at = landed.At
           from piece in laid.Read.At(at)
           let half = piece.Extent / 2d
           let box = laid.Box
           from corner in toSeq(Seq((Right: false, Top: false), (Right: true, Top: false), (Right: false, Top: true), (Right: true, Top: true))
               .Map(row => (row.Right, row.Top, At: piece.Middle + new Complex(row.Right ? half.Real : -half.Real, row.Top ? half.Imaginary : -half.Imaginary)))
               .Filter(row => row.At.Real >= box.Min.X - laid.Slack && row.At.Real <= box.Max.X + laid.Slack && row.At.Imaginary >= box.Min.Y - laid.Slack && row.At.Imaginary <= box.Max.Y + laid.Slack)
               .OrderBy(row => Complex.Abs(row.At - at))).Head
           from place in laid.Face.Frame.RemapToPlaneSpace(laid.Standing * new Point3d(corner.At.Real, corner.At.Imaginary, 0d), out Point3d spot) ? Some(spot) : None
           select new BrickCorner(laid.Face, place.X, place.Y, corner.Right, corner.Top, piece.Extent.Real * laid.PerMeter);

    internal static Seq<(string Name, int Count)> Specials(Seq<MaterialOrder> orders)
        => toSeq(orders.Bind(static order => order.Bought).Choose(static bought => bought.Kind.Map(kind => (Name: kind.Name.Map(static name => name.Replace('_', ' ')).IfNone("special"), bought.Count)))
            .GroupBy(static bought => bought.Name, StringComparer.Ordinal).Select(static alike => (alike.Key, alike.Sum(static bought => bought.Count)))).Strict();

    internal static double Width(Seq<LayoutJoint> joints, bool beside)
        => joints.Filter(joint => joint.First.Place.Course == joint.Second.Place.Course == beside).Map(static joint => joint.Width).DefaultIfEmpty().Average();

    internal static Seq<Seq<T>> Chains<T>(Seq<T> all, Func<T, T, bool> meets) where T : class {
        return toSeq(LanguageExt.List.unfold(all.ToImmutableList(), pending => Optional(pending.FirstOrDefault())
            .Map(first => Extended(Extended((Seq(first), pending.RemoveAt(0)), before: false), before: true)))).Strict();

        (Seq<T> Run, ImmutableList<T> Pending) Extended((Seq<T> Run, ImmutableList<T> Pending) chain, bool before)
            => LanguageExt.List.unfold(chain, held => Conversions.Present(held.Pending.FindIndex(next => before ? meets(next, held.Run[0]) : meets(held.Run[^1], next)))
                .Map(index => (Run: before ? held.Pending[index].Cons(held.Run) : held.Run.Add(held.Pending[index]), Pending: held.Pending.RemoveAt(index)))).Last();
    }

    private static double Shown(MaterialPiece piece) => piece.Outline.Area / (piece.Size.Length * piece.Size.Height);
}
