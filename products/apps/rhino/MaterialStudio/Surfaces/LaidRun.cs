using System.Numerics;
using Rasm.Geometry;
using Rasm.Geometry.Curves;
using Rasm.Materials.Layouts;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;

namespace MaterialStudio.Surfaces;

// --- [TYPES] ---------------------------------------------------------------------------

// --- [FACES]

internal sealed record WallFace(SurfaceTarget Target, Plane Frame, ArcPolygon Outline, double Tolerance) {
    private readonly Seq<(Complex From, Complex To)> _sides = Outline.Flattened(Tolerance).Bind(static line => line.Zip(line.Tail, static (from, to) => (from, to))).Strict();

    internal Interval Across { get; } = new(Outline.Bounds.Min.X, Outline.Bounds.Max.X);
    internal Interval Up { get; } = new(Outline.Bounds.Min.Y, Outline.Bounds.Max.Y);

    private Seq<Interval> Solid(double level)
        => toSeq(_sides.Filter(side => (side.From.Imaginary > level) != (side.To.Imaginary > level))
            .Map(side => double.Lerp(side.From.Real, side.To.Real, (level - side.From.Imaginary) / (side.To.Imaginary - side.From.Imaginary))).Order().Chunk(2))
            .Filter(static pair => pair.Length is 2).Map(static pair => new Interval(pair[0], pair[1])).Strict();

    internal Seq<Interval> Piers {
        get {
            Seq<double> levels = toSeq(_sides.Map(static side => side.From.Imaginary).Distinct().Order()).Strict();
            return levels.Zip(levels.Tail, (low, high) => Solid((low + high) / 2d)).Flatten().Filter(span => Stands(span.T0) && Stands(span.T1)).Distinct().Strict();

            bool Stands(double at) => _sides.Exists(side => double.Abs(side.From.Real - at) <= Tolerance && double.Abs(side.To.Real - at) <= Tolerance);
        }
    }

    internal Seq<(double At, bool Below)> Ledges {
        get {
            return Outline.Rings.Flatten().Bind(side => side.IsLine
                    ? Level(side.Start.Imaginary, side.End) ? Seq((side.Start + side.End) / 2d) : []
                    : Seq(side.Bounds.Min.Y, side.Bounds.Max.Y).Filter(at => !Level(at, side.Start) && !Level(at, side.End)).Map(at => new Complex(side.Center.Real, at)))
                .Map(at => (At: at.Imaginary, Below: Solid(at.Imaginary - 2d * Tolerance).Exists(span => span.IncludesParameter(at.Real)))).Distinct().Strict();

            bool Level(double at, Complex corner) => double.Abs(corner.Imaginary - at) <= Tolerance;
        }
    }

    internal Seq<Primitive> Courses(double from, double pitch)
        => toSeq(Range((int)double.Ceiling((Up.T0 - from) / pitch), (int)double.Floor(Up.Length / pitch) + 1)).Map(course => from + course * pitch)
            .Bind(level => Solid(level).Map<Primitive>(span => new Primitive.Path(Frame.PointAt(span.T0, level), Frame.PointAt(span.T1, level)))).Strict();

    internal WallFace Moved(double along, double up)
        => new(Target, Frame with { Origin = Frame.PointAt(-along, -up) }, Outline.Placed(new Complex(along, up), Complex.One), Tolerance);

    internal bool Meets(WallFace next) {
        Vector3d apart = next.Frame.PointAt(next.Across.T0, 0d) - Frame.PointAt(Across.T1, 0d);
        return Frame.YAxis.IsParallelTo(next.Frame.YAxis) is 1 && (apart - apart * Frame.YAxis * Frame.YAxis).Length <= Tolerance;
    }

    // --- [READING]

    internal static Seq<SurfaceTarget> Targets(ReachedSurface surface)
        => (surface.Faces.IsEmpty ? Seq(ComponentIndex.Unset) : surface.Faces).Map(face => new SurfaceTarget(surface.Placed.Object.Id, face)).Strict();

    internal static Seq<WallFace> Read(RhinoObject owner, SurfaceTarget target, double tolerance) {
        Extrusion? extrusion = owner.Geometry as Extrusion;
        using Brep? made = extrusion?.ToBrep(splitKinkyFaces: !target.Face.IsSet);
        ComponentIndex face = target.Face.IsSet && extrusion is not null ? extrusion.GetBrepFormComponentIndex(target.Face) : target.Face;
        return Optional(made ?? owner.Geometry as Brep).ToSeq().Bind(static brep => toSeq(brep.Faces)).Filter(found => !face.IsSet || found.FaceIndex == face.Index)
            .Choose(found => Flat(found, target, tolerance)).Strict();
    }

    private static Option<WallFace> Flat(BrepFace face, SurfaceTarget target, double tolerance) {
        Vector3d normal = face.NormalAt(face.Domain(0).Mid, face.Domain(1).Mid) * (face.OrientationIsReversed ? -1d : 1d);
        Vector3d up = double.Abs(normal.Z) > 1d - RhinoMath.SqrtEpsilon ? Vector3d.YAxis : Vector3d.ZAxis - normal.Z * normal;
        Plane frame = new(face.PointAt(face.Domain(0).Mid, face.Domain(1).Mid), Vector3d.CrossProduct(up, normal), up);
        return Conversions.Present(face.IsPlanar(tolerance), toSeq(face.Loops.Where(static loop => loop.LoopType is BrepLoopType.Outer or BrepLoopType.Inner)
                .OrderBy(static loop => loop.LoopType is BrepLoopType.Inner)).Choose(loop => Ring(loop, frame, tolerance)).Strict())
            .Filter(static rings => !rings.IsEmpty).Map(rings => new WallFace(target, frame, new ArcPolygon(rings[0], rings.Tail), tolerance)).Map(static flat => flat.Moved(-flat.Across.T0, 0d));
    }

    private static Option<Seq<ArcVertex>> Ring(BrepLoop loop, Plane frame, double tolerance) {
        const int Quarters = 4;
        using Curve? bound = loop.To3dCurve();
        return Optional(bound).Map(curve => ArcPolygon.Traced(at => On(curve.PointAt(at)), toSeq(Range(0, Quarters * curve.SpanCount))
            .Map(step => curve.SpanDomain(step / Quarters).ParameterAt((double)(step % Quarters) / Quarters)).Add(curve.Domain.T1).Strict(), tolerance).Init.Strict()).Filter(static ring => ring.Count > 1);

        Complex On(Point3d point) => new((point - frame.Origin) * frame.XAxis, (point - frame.Origin) * frame.YAxis);
    }
}

internal sealed record LaidFace(WallFace Face, ArcPolygon Outline, Transform Standing) {
    private const double Even = 1e-5;

    internal Option<MaterialOverrides> Own { get; init; }
    internal MaterialPieces Read { get; init; } = new([], new MaterialOrder([], [], 0));

    internal Seq<MaterialPiece> Pieces => Read.Pieces;
    internal Seq<LayoutJoint> Joints => Read.Joints;
    internal double PerMeter => (Standing * Vector3d.XAxis).Length;
    internal double Slack => Face.Tolerance / PerMeter;
    internal Transform Onto { get; } = Standing.TryGetInverse(out Transform onto) ? onto : Transform.Unset;

    internal Option<Complex> Lands(Point3d point) {
        (Point3d at, Bounds box) = (Onto * point, Outline.Bounds);
        return Conversions.Present(new BoundingBox(box.Min.X, box.Min.Y, 0d, box.Max.X, box.Max.Y, 0d).ClosestPoint(at).DistanceTo(at) <= Slack, new Complex(at.X, at.Y));
    }

    internal IO<LaidFace> Laid(MaterialFinish finish) => MaterialPieces.Of(finish.Design, Request(finish, this)).Map(pieces => this with { Read = pieces });

    internal static Option<LaidFace> Of(WallFace face, Transform to, Transform placement) {
        (Complex origin, Complex across, Complex up) = (Flat((Vector3d)(to * face.Frame.Origin)), Flat(to * face.Frame.XAxis), Flat(to * face.Frame.YAxis));
        double turn = double.Sign(across.Cross(up));
        bool even = Complex.Abs(up - turn * Complex.ImaginaryOne * across) <= Even * Complex.Abs(across);
        Seq<Seq<ArcVertex>> rings = (even ? face.Outline.Shell.Cons(face.Outline.Holes) : face.Outline.Flattened(face.Tolerance).Map(static line => line.Init.Map(static at => new ArcVertex(at))))
            .Map(ring => ring.Map(vertex => vertex with { Position = origin + vertex.Position.Real * across + vertex.Position.Imaginary * up, Bulge = turn * vertex.Bulge }).Strict()).Strict();
        return to.TryGetInverse(out Transform back) ? Some(new LaidFace(face, new ArcPolygon(rings[0], rings.Tail), placement * back)) : None;

        static Complex Flat(Vector3d at) => new(at.X, at.Y);
    }

    internal static IO<Seq<LaidFace>> Worn(RhinoDoc doc, DocumentUnits units, MaterialFinish finish, ReachedSurface surface) {
        PlacedObject placed = surface.Placed;
        return from faces in IO.lift(() => WallFace.Targets(surface).Bind(target => WallFace.Read(placed.Object, target, units.Tolerances.Absolute)).Strict()).OnMainThread
               from lies in finish.Lying(doc, placed, faces.Map(static face => new Rectangle3d(face.Frame, face.Across, face.Up)).Strict())
               from worn in Calls.Maybe(() => placed.Object.GetRenderMaterial(surface.Faces.Head.IfNone(ComponentIndex.Unset))).OnMainThread
               from own in worn.Bind(static material => Optional(material as FormedMaterial)).Filter(material => material.Finish.ToOption().Exists(held => held.Design == finish.Design))
                   .Traverse(_ => MaterialOverrides.Read([placed]).Map(static held => held.Head.Map(static row => row.Overrides))).As()
               select faces.Zip(lies).Choose(row => row.Second.Bind(to => Of(row.First, to, placed.Placement)).Map(face => face with { Own = own.Bind(identity) })).Strict();
    }

    internal static LayoutRequest Request(MaterialFinish finish, params Seq<LaidFace> run) {
        LayoutWall wall = new() { Outlines = run.Map(static face => face.Outline).Strict() };
        return run.Head.Bind(static face => face.Own).Match(
            Some: own => new LayoutRequest { Instance = MaterialInstance.Of(own.On(wall)) },
            None: () => new LayoutRequest { Instance = MaterialInstance.Of(wall), Tile = Some((finish.Formed, finish.Formed)) });
    }

    internal bool RunsOn(LaidFace next, double longest, double joint) {
        double shown = Outline.Bounds.Max.X - next.Outline.Bounds.Min.X;
        return shown >= -joint && shown <= longest + joint && Own == next.Own
            && (Standing * Foot(Outline.Bounds.Max.X)).DistanceTo(next.Standing * Foot(next.Outline.Bounds.Min.X)) <= double.Max(Face.Tolerance, joint * PerMeter / 2d);

        Point3d Foot(double across) => new(across, Outline.Bounds.Min.Y, 0d);
    }
}

// --- [WALLS]

internal sealed record CutPiece(LaidFace Face, MaterialPiece Piece, double Length);

internal sealed record LaidRun(Seq<Seq<LaidFace>> Runs, Seq<MaterialOrder> Orders, double Least, double Joint) {
    private const double Sliver = 0.02;

    internal Seq<LaidFace> Faces => Runs.Flatten().Strict();

    internal Seq<CutPiece> Cuts { get; } = Runs.Bind(run => run.Map((face, at) => face.Pieces.Filter(static piece => piece.IsCut && Shown(piece) is > Sliver and < 1d - Sliver)
        .Map(static piece => (Piece: piece, Box: piece.Outline.Bounds)).Filter(cut => !(cut.Box.Size.X >= Least
            && ((at > 0 && cut.Box.Min.X - face.Outline.Bounds.Min.X <= Joint / 2d) || (at < run.Count - 1 && face.Outline.Bounds.Max.X - cut.Box.Max.X <= Joint / 2d))))
        .Map(cut => new CutPiece(face, cut.Piece, cut.Box.Size.X * face.PerMeter)))).Flatten().Strict();

    internal int Whole => Runs.Sum(run => run.Bind(static face => face.Pieces).Filter(static piece => Shown(piece) > Sliver).Map(static piece => (piece.Element, piece.Place)).Distinct()
        .Except(Cuts.Filter(cut => run.Exists(face => ReferenceEquals(face, cut.Face))).Map(static cut => (cut.Piece.Element, cut.Piece.Place))).Count());

    internal bool IsShort(CutPiece cut) => cut.Length < Least * cut.Face.PerMeter;

    internal double Narrowest => Cuts.Map(static cut => cut.Length).Min(double.PositiveInfinity);

    internal int Bought => Orders.Bind(static order => order.Bought).Sum(static bought => bought.Count);

    internal static double Width(Seq<LayoutJoint> joints, bool beside)
        => joints.Filter(joint => (joint.First.Place.Course == joint.Second.Place.Course) == beside).Map(static joint => joint.Width).DefaultIfEmpty().Average();

    private static double Shown(MaterialPiece piece) => piece.Outline.Area / (piece.Size.Length * piece.Size.Height);

    internal static IO<LaidRun> Read(MaterialFinish finish, params Seq<LaidFace> faces)
        => from read in faces.MapM(face => face.Laid(finish))
           let longest = read.Bind(static face => face.Pieces).Map(static piece => piece.Size.Length).Max(0d)
           let joint = Width(read.Bind(static face => face.Joints).Strict(), beside: true)
           let runs = Chains(read, (face, next) => face.RunsOn(next, longest, joint))
           from orders in runs.MapM(run => run is [var only] ? IO.pure(only.Read.Order) : MaterialOrder.Of(finish.Design, LaidFace.Request(finish, run)))
           select new LaidRun(runs, orders, longest / 2d - 3d * joint / 4d, joint);

    internal static IO<LaidRun> Worn(RhinoDoc doc, DocumentUnits units, MaterialFinish finish, Seq<ReachedSurface> surfaces)
        => surfaces.MapM(surface => LaidFace.Worn(doc, units, finish, surface)).Bind(faces => MaterialBake.InBackground(Read(finish, faces.Flatten().Strict())));

    internal static Seq<Seq<T>> Chains<T>(Seq<T> all, Func<T, T, bool> meets) where T : class {
        return all.Head.Map(first => {
            Seq<T> after = Followed(first, all.Tail, meets);
            Seq<T> before = Followed(first, Rest(after), (at, next) => meets(next, at));
            return (before.Rev() + first.Cons(after)).Strict().Cons(Chains(Rest(before + after), meets)).Strict();
        }).IfNone([]);

        Seq<T> Rest(Seq<T> taken) => all.Tail.Filter(held => !taken.Exists(row => ReferenceEquals(row, held))).Strict();

        static Seq<T> Followed(T first, Seq<T> others, Func<T, T, bool> meets)
            => toSeq(LanguageExt.List.unfold((At: first, Others: others), held => held.Others.Find(next => meets(held.At, next))
                .Map(next => (next, (At: next, Others: held.Others.Filter(other => !ReferenceEquals(other, next)).Strict()))))).Strict();
    }
}
