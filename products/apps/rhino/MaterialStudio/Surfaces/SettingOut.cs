using System.Numerics;
using Rasm.Geometry;
using Rasm.Geometry.Curves;
using Rasm.Materials.Designs;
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
using Rhino.Render;

namespace MaterialStudio.Surfaces;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record LaidBond(double Side, (double Length, double Height) Brick, Vector2d Lead, (double Beside, double Above) Joint, int Courses) {
    private const double Longest = 0.9;

    internal double Half => (Brick.Length - Joint.Beside) / 2d;

    internal double Closing(double joint) => Side + Courses * (joint - Joint.Above);

    internal static IO<LaidBond> Read(MaterialFinish finish, LengthUnit units)
        => MaterialPieces.Of(finish.Design, new LayoutRequest { Tile = Some((finish.Formed, finish.Formed)) }).Bind(read => IO.lift(
            Of(read, Quantities.As(finish.Width, units), finish.Formed.Meters.ToDouble()).ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialPiece)))));

    private static Option<LaidBond> Of(MaterialPieces read, double side, double formed) {
        double scale = side / formed;
        Seq<Bounds> boxes = read.Pieces.Map(static piece => piece.Outline.Bounds).Strict();
        double least = Longest * boxes.Map(static box => box.Size.X).Max(0d);
        return toSeq(boxes.Filter(box => box.Size.X > least).OrderBy(static box => box.Min.Y).ThenBy(static box => box.Min.X)).Head.Map(first => new LaidBond(side,
            (first.Size.X * scale, first.Size.Y * scale), new Vector2d(first.Min.X * scale, first.Min.Y * scale),
            (scale * Width(read.Joints, beside: true), scale * Width(read.Joints, beside: false)), read.Pieces.Map(static piece => piece.Place.Course).Distinct().Count));
    }

    internal static double Width(Seq<LayoutJoint> joints, bool beside)
        => joints.Filter(joint => (joint.First.Place.Course == joint.Second.Place.Course) == beside).Map(static joint => joint.Width).DefaultIfEmpty().Average();
}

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
            return Outline.Rings.Flatten().Bind(side => side.Arc.Match(
                    Some: arc => Seq(arc.Bounds.Min.Y, arc.Bounds.Max.Y).Filter(at => !Level(at, side.From) && !Level(at, side.To)).Map(at => new Complex(arc.Center.Real, at)),
                    None: () => Level(side.From.Imaginary, side.To) ? Seq((side.From + side.To) / 2d) : []))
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

    internal Option<KeptUnits> Own { get; init; }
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
                   .Traverse(_ => KeptUnits.Read(doc, new MaterialTarget.Pieces(Seq(placed.Path))).Map(static held => held.Head.Map(static row => row.Units))).As()
               select faces.Zip(lies).Choose(row => row.Second.Bind(to => Of(row.First, to, placed.Placement)).Map(face => face with { Own = own.Bind(identity) })).Strict();
    }

    internal static LayoutRequest Request(MaterialFinish finish, params Seq<LaidFace> run) {
        LayoutWall wall = new() { Outlines = run.Map(static face => face.Outline).Strict() };
        return run.Head.Bind(static face => face.Own).Match(
            Some: units => new LayoutRequest { Instance = MaterialInstance.Of(units.On(wall)) },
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

internal sealed record LaidRun(Seq<Seq<LaidFace>> Runs, Seq<MaterialOrder> Orders, double Half, double Joint) {
    private const double Sliver = 0.02;

    internal Seq<LaidFace> Faces => Runs.Flatten().Strict();

    internal Seq<CutPiece> Cuts { get; } = Runs.Bind(run => run.Map((face, at) => face.Pieces.Filter(static piece => piece.IsCut && Shown(piece) is > Sliver and < 1d - Sliver)
        .Map(static piece => (Piece: piece, Box: piece.Outline.Bounds)).Filter(cut => !(cut.Box.Size.X >= Half - Joint / 4d
            && ((at > 0 && cut.Box.Min.X - face.Outline.Bounds.Min.X <= Joint / 2d) || (at < run.Count - 1 && face.Outline.Bounds.Max.X - cut.Box.Max.X <= Joint / 2d))))
        .Map(cut => new CutPiece(face, cut.Piece, cut.Box.Size.X * face.PerMeter)))).Flatten().Strict();

    internal int Whole => Runs.Sum(run => run.Bind(static face => face.Pieces).Filter(static piece => Shown(piece) > Sliver).Map(static piece => (piece.Element, piece.Place)).Distinct()
        .Except(Cuts.Filter(cut => run.Exists(face => ReferenceEquals(face, cut.Face))).Map(static cut => (cut.Piece.Element, cut.Piece.Place))).Count());

    internal double Narrowest => Cuts.Map(static cut => cut.Length).Min(double.PositiveInfinity);

    internal int Bought => Orders.Bind(static order => order.Bought).Sum(static bought => bought.Count);

    private static double Shown(MaterialPiece piece) => piece.Outline.Area / (piece.Size.Length * piece.Size.Height);

    internal static IO<LaidRun> Read(MaterialFinish finish, params Seq<LaidFace> faces)
        => from read in faces.MapM(face => face.Laid(finish))
           let longest = read.Bind(static face => face.Pieces).Map(static piece => piece.Size.Length).Max(0d)
           let joint = LaidBond.Width(read.Bind(static face => face.Joints).Strict(), beside: true)
           let runs = Chains(read, (face, next) => face.RunsOn(next, longest, joint))
           from orders in runs.MapM(run => run is [var only] ? IO.pure(only.Read.Order) : MaterialOrder.Of(finish.Design, LaidFace.Request(finish, run)))
           select new LaidRun(runs, orders, (longest - joint) / 2d, joint);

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

// --- [SETTING_OUT]

internal sealed record LaidCount(
    (MaterialDesign Design, UnitsNet.Length Formed, double Along, double Up, double Return) At, LaidRun Run, Seq<(string Name, double Along, double Narrowest, int Bought)> Starts);

internal sealed record SettingOut(Seq<WallFace> Faces, Seq<WallFace> Apart, LengthUnit Units, double Tolerance) {
    public double Along { get; init; }
    public double Up { get; init; }
    public double Return { get; init; }
    public HashMap<(MaterialDesign Design, UnitsNet.Length Formed), Fin<LaidBond>> Bonds { get; init; }
    public Option<LaidCount> Counted { get; init; }
    private Option<LaidBond> Latest { get; init; }

    internal double Reach => Faces.Last.Map(static face => face.Across.T1).IfNone(0d);

    internal double Height => Faces.Map(static face => face.Up.T1).Max(0d);

    internal Seq<SurfaceTarget> Targets => (Faces + Apart).Map(static face => face.Target).Distinct().Strict();

    internal bool Covers(ReachedSurface surface)
        => surface.Placed.Within.IsEmpty && WallFace.Targets(surface).ForAll(part => Targets.Exists(held => held.Object == part.Object && (!held.Face.IsSet || held.Face == part.Face)));

    private int Home => toSeq(Range(0, Faces.Count)).Find(index => Along < Faces[index].Across.T1 - Tolerance).IfNone(Faces.Count - 1);

    internal WallFace Starting => Faces[Home];

    internal Point3d Point(double up) => Starting.Frame.PointAt(Along, up);

    internal PolylineCurve Course(double up)
        => new(Faces.Head.Map(first => first.Frame.PointAt(first.Across.T0, up)).ToSeq() + Faces.Map(face => face.Frame.PointAt(face.Across.T1, up)));

    internal (MaterialDesign Design, UnitsNet.Length Formed, double Along, double Up, double Return) At(MaterialFinish finish) => (finish.Design, finish.Formed, Along, Up, Return);

    internal Option<LaidBond> Bond(MaterialFinish finish) => Bonds.Find((finish.Design, finish.Formed)).Bind(static read => read.ToOption());

    internal Option<LaidBond> Nearest(MaterialFinish finish) => Bond(finish) || Latest;

    internal SettingOut With(MaterialFinish finish, Fin<LaidBond> bond)
        => this with { Bonds = Bonds.AddOrUpdate((finish.Design, finish.Formed), bond), Latest = bond.ToOption() || Latest };

    // --- [READING]

    internal static IO<Option<SettingOut>> Read(RhinoDoc doc, DocumentUnits units, Seq<SurfaceTarget> targets, Option<(MaterialFinish Finish, Fin<LaidBond> Bond)> worn = default)
        => from flats in targets.Distinct().Strict().MapM(target => Calls.Of(() => doc.Objects.FindId(target.Object))
               .Bind(owner => IO.lift(() => WallFace.Read(owner, target, units.Tolerances.Absolute))))
           let run = Joined(flats.Flatten().Strict(), units)
           from kept in run.Bind(held => worn.Map(row => (Held: held.With(row.Finish, row.Bond), row.Finish))).Traverse(row => row.Held.Kept(doc, row.Finish)).As()
           select kept.Bind(identity) || run;

    private static Option<SettingOut> Joined(Seq<WallFace> flats, DocumentUnits units) {
        return LaidRun.Chains(flats, static (face, next) => face.Meets(next)) switch {
            [var run, .. var others] => Some(Set(run, others.Flatten().Strict())),
            _ => None,
        };

        SettingOut Set(Seq<WallFace> run, Seq<WallFace> apart) {
            Vector3d up = flats[0].Frame.YAxis;
            double foot = run.Map(face => Elevation(face, up)).Min(double.PositiveInfinity);
            Seq<double> starts = run.Scan(0d, static (at, face) => at + face.Across.Length).Strict();
            return new SettingOut(run.Zip(starts, (face, start) => Footed(face, start, foot)).Strict(),
                apart.Map(face => Footed(face, 0d, face.Frame.YAxis.IsParallelTo(up) is 1 ? foot : Elevation(face, face.Frame.YAxis))).Strict(), units.Length, units.Tolerances.Absolute) {
                Along = run.Count > 1 ? starts[1] : 0d,
            };
        }

        static double Elevation(WallFace face, Vector3d up) => (Vector3d)face.Frame.PointAt(0d, face.Up.T0) * up;

        static WallFace Footed(WallFace face, double start, double foot) => face.Moved(start, Elevation(face, face.Frame.YAxis) - foot - face.Up.T0);
    }

    internal IO<Option<SettingOut>> With(RhinoDoc doc, DocumentUnits units, Seq<SurfaceTarget> more)
        => Read(doc, units, Targets + more).Map(read => read.Map(next => {
            Point3d start = Point(Up);
            SettingOut same = next with { Up = Up, Return = Return, Bonds = Bonds, Latest = Latest };
            return next.Faces.Choose(face => face.Frame.RemapToPlaneSpace(start, out Point3d at) && double.Abs(at.Z) <= Tolerance
                    && at.X >= face.Across.T0 - Tolerance && at.X <= face.Across.T1 + Tolerance ? Some(at) : None).Head
                .Map(at => same with { Along = at.X, Up = at.Y }).IfNone(same);
        }));

    private IO<Option<SettingOut>> Kept(RhinoDoc doc, MaterialFinish finish)
        => from starts in Faces.Take(2).MapM(face => from owner in Calls.Of(() => doc.Objects.FindId(face.Target.Object)).OnMainThread
                                                     from lies in finish.Lying(doc, owner, [new Rectangle3d(face.Frame, face.Across, face.Up)])
                                                     select lies.Head.Bind(identity).Bind(to => to.TryGetInverse(out Transform back) && face.Frame.RemapToPlaneSpace(back * Point3d.Origin, out Point3d at)
                                                         ? Some(at) : None))
           let side = Quantities.As(finish.Width, Units)
           let lead = Bond(finish).Map(static bond => bond.Lead).IfNone(Vector2d.Zero)
           select starts[0].Map(start => this with {
               Along = Wrapped(start.X + lead.X, side),
               Up = Wrapped(start.Y + lead.Y, side),
               Return = starts.At(1).Bind(identity).Map(next => Wrapped(next.X - start.X, side)).IfNone(0d),
           });

    private double Wrapped(double value, double period) => value - period * double.Floor((value + Tolerance) / period);

    // --- [PLACING]

    private Vector2d Start(int face, Vector2d lead) => new(Along - lead.X + (face - Home) * Return, Up - lead.Y);

    private Seq<(WallFace Face, Vector2d Start)> Started(Vector2d lead)
        => (Faces.Map((face, index) => (Face: face, Start: Start(index, lead))) + Apart.Map(face => (Face: face, Start: Start(Home, lead)))).Strict();

    internal Option<MaterialTarget> Walls(Option<MaterialTarget> other = default) {
        Seq<SurfaceTarget> taken = other.Map(static target => target is MaterialTarget.Surfaces { Rows: var rows } ? rows : []).IfNone([]);
        return Some(Targets.Filter(target => !taken.Exists(row => row == target)).Strict()).Filter(static rows => !rows.IsEmpty)
            .Map<MaterialTarget>(static rows => new MaterialTarget.Surfaces(rows));
    }

    internal (MaterialAppearance Appearance, MaterialTarget Target, Option<MaterialPlacement> Placement) On(MaterialAppearance appearance, MaterialTarget target) {
        Option<MaterialFinish> finish = Optional(appearance as MaterialFinish);
        Option<MaterialFinish> shared = finish.Filter(static held => held is { IsMapped: true, Across: 0d, Up: 0d, Rotation: 0d });
        return (shared.IsSome ? appearance : finish.Map<MaterialAppearance>(static held => held with { Across = 0d, Up = 0d, Rotation = 0d, MappedScale = 1d }).IfNone(appearance), target,
            new MappedPlacement(TextureMappingType.MeshMappingPrimitive) {
                Faces = Started(finish.Bind(Nearest).Map(static bond => bond.Lead).IfNone(Vector2d.Zero)).Map(static wall => Papered(wall.Face, wall.Start)).Strict(),
                Width = shared.Map(static held => held.Width / Quantities.Exact(held.MappedScale)) || appearance.Repeat,
                Channel = shared.Map(static held => held.MappingChannel),
            });

        static PlacedFace Papered(WallFace face, Vector2d start)
            => new(face.Frame with { Origin = face.Frame.PointAt(start.X, start.Y) }, new Interval(face.Across.T0 - start.X, face.Across.T1 - start.X),
                new Interval(face.Up.T0 - start.Y, face.Up.T1 - start.Y));
    }

    // --- [LINES]

    internal Seq<(double At, string Name)> Uprights(Option<LaidBond> bond) {
        (double brick, double joint) = bond.Map(static held => (held.Brick.Length, held.Joint.Beside)).IfNone((0d, 0d));
        return Faces.Map((face, index) => face.Piers.Bind(pier => {
            (bool from, bool to) = (pier.T0 > face.Across.T0 + Tolerance, pier.T1 < face.Across.T1 - Tolerance);
            return Seq(Some((At: pier.T0, Name: from ? "Jamb" : index is 0 ? "Left end" : "Corner")),
                Conversions.Present(brick > 0d && pier.Length > brick, (At: pier.T1 - brick, Name: to ? "Ends at the jamb" : index == Faces.Count - 1 ? "Ends at the right" : "Ends at the corner")),
                Conversions.Present(from && to, (At: pier.Mid + joint / 2d, Name: "Joint centered between openings")),
                Conversions.Present(brick > 0d && from && to, (At: pier.Mid - brick / 2d, Name: "Brick centered between openings"))).Somes();
        })).Flatten().Distinct().Strict();
    }

    internal Option<(double At, int Count)> Sill(LaidBond bond)
        => Ledges.Filter(ledge => ledge.Below && ledge.At > Up + 2d * (bond.Brick.Height + bond.Joint.Above))
            .Map(ledge => (ledge.At, Count: (int)double.Round((ledge.At + bond.Joint.Above - Up) / (bond.Brick.Height + bond.Joint.Above)))).Head;

    internal Option<(double Joint, int Count)> Fitted(LaidBond bond, (double At, bool Below) ledge) {
        double rise = ledge.At - Up - (ledge.Below ? bond.Brick.Height : 0d);
        int count = (int)double.Round(rise / (bond.Brick.Height + bond.Joint.Above));
        return Conversions.Present(count > 1 && rise > count * bond.Brick.Height, (rise / int.Max(count, 1) - bond.Brick.Height, count + (ledge.Below ? 1 : 0)));
    }

    internal Seq<(double At, bool Below)> Ledges
        => toSeq(Faces.Bind(face => face.Ledges).DistinctBy(ledge => (double.Round(ledge.At / Tolerance), ledge.Below)).OrderBy(static ledge => ledge.At)).Strict();

    // --- [CUTS]

    internal double Slack(LaidBond bond) => double.Max(Tolerance, bond.Joint.Beside / 4d);

    internal double PerUnit(MaterialFinish finish) => Quantities.From(1d, Units).Meters.ToDouble() / finish.Scale;

    internal IO<LaidRun> Laid(MaterialFinish finish, LaidBond bond) {
        double meters = PerUnit(finish);
        return LaidRun.Read(finish, Started(bond.Lead).Choose(wall => LaidFace.Of(wall.Face, Transform.Diagonal(meters, meters, -meters)
            * Transform.Translation(-wall.Start.X, -wall.Start.Y, 0d) * Transform.PlaneToPlane(wall.Face.Frame, Plane.WorldXY), Transform.Identity)).Strict());
    }

    internal IO<Seq<(string Name, double Along, double Narrowest, int Bought)>> Starts(MaterialFinish finish, LaidBond bond)
        => toSeq(Uprights(Some(bond)).DistinctBy(line => double.Round(Wrapped((this with { Along = line.At }).Start(0, bond.Lead).X, bond.Side) / (2d * Slack(bond))))).Strict()
            .MapM(line => (this with { Along = line.At }).Laid(finish, bond).Map(run => (line.Name, Along: line.At, run.Narrowest, run.Bought)))
            .Map(static starts => toSeq(starts.OrderByDescending(static start => start.Narrowest)).Strict());
}
