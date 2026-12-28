using Rasm.Geometry;
using Rasm.Geometry.Curves;
using Rasm.Materials.Designs;
using Rasm.Materials.Layouts;
using Rasm.RhinoCommon.Documents;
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
        => MaterialPieces.Of(finish.Design, new LayoutRequest { Tile = Some((finish.Formed, finish.Formed)) }).Bind(read => IO.lift(Of(
            read.Pieces.Map(static piece => (piece.Place.Course, Box: piece.Outline.Bounds)).Strict(), finish.Formed.Meters.ToDouble(), Quantities.As(finish.Width, units))
            .ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialPiece)))));

    private static Option<LaidBond> Of(Seq<(int Course, Bounds Box)> units, double formed, double side) {
        double scale = side / formed;
        double least = Longest * units.Map(static unit => unit.Box.Size.X).Max(0d);
        Seq<Seq<Bounds>> courses = toSeq(units.GroupBy(static unit => unit.Course).OrderBy(static course => course.Min(static unit => unit.Box.Min.Y)))
            .Map(static course => toSeq(course.Select(static unit => unit.Box).OrderBy(static box => box.Min.X)).Strict()).Strict();
        return from course in courses.Find(row => row.Exists(box => box.Size.X > least))
               from first in course.Find(box => box.Size.X > least)
               select new LaidBond(side, (first.Size.X * scale, first.Size.Y * scale), new Vector2d(first.Min.X * scale, first.Min.Y * scale),
                   (Gap(course.Map(static box => box.Size.X)), Gap(courses.Map(static row => row.Map(static box => box.Size.Y).Max(0d)))), courses.Count);

        double Gap(Seq<double> taken) => double.Max(0d, formed - taken.Sum(identity)) * scale / taken.Count;
    }
}

internal sealed record CutPiece(int Face, MaterialPiece Piece, double Length);

internal sealed record LaidRun(Seq<CutPiece> Cuts, int Whole, Seq<MaterialOrder> Orders) {
    internal double Narrowest => Cuts.Map(static cut => cut.Length).Min(double.PositiveInfinity);

    internal int Bought => Orders.Bind(static order => order.Bought).Sum(static bought => bought.Count);
}

internal sealed record WallFace(SurfaceTarget Target, Plane Frame, Seq<Seq<Point2d>> Loops) {
    private readonly Seq<(Point2d From, Point2d To)> _edges = Loops.Bind(static loop => loop.Zip(loop.Tail.Add(loop[0]), static (from, to) => (from, to))).Strict();

    internal Interval Across { get; } = Extent(Loops, static corner => corner.X);
    internal Interval Up { get; } = Extent(Loops, static corner => corner.Y);

    private static Interval Extent(Seq<Seq<Point2d>> loops, Func<Point2d, double> read) {
        Seq<double> along = loops.Flatten().Map(read).Strict();
        return new Interval(along.Min(double.PositiveInfinity), along.Max(double.NegativeInfinity));
    }

    private Seq<Interval> Solid(double level)
        => toSeq(_edges.Filter(edge => (edge.From.Y > level) != (edge.To.Y > level))
            .Map(edge => double.Lerp(edge.From.X, edge.To.X, (level - edge.From.Y) / (edge.To.Y - edge.From.Y))).Order().Chunk(2))
            .Filter(static pair => pair.Length is 2).Map(static pair => new Interval(pair[0], pair[1])).Strict();

    internal Seq<(Interval Across, Interval Up)> Parts {
        get {
            Seq<double> levels = toSeq(Loops.Flatten().Map(static corner => corner.Y).Distinct().Order()).Strict();
            return levels.Zip(levels.Tail, (low, high) => Solid((low + high) / 2d).Map(span => (Across: span, Up: new Interval(low, high)))).Flatten().Strict();
        }
    }

    internal Seq<Interval> Piers(double tolerance) {
        return Parts.Map(static part => part.Across).Filter(span => Stands(span.T0) && Stands(span.T1)).Distinct().Strict();

        bool Stands(double at) => _edges.Exists(edge => double.Abs(edge.From.X - at) <= tolerance && double.Abs(edge.To.X - at) <= tolerance);
    }

    internal Seq<(double At, bool Below)> Ledges(double tolerance)
        => _edges.Filter(edge => double.Abs(edge.From.Y - edge.To.Y) <= tolerance && double.Abs(edge.From.X - edge.To.X) > tolerance)
            .Map(edge => (At: edge.From.Y, Below: Solid(edge.From.Y - 2d * tolerance).Exists(span => span.IncludesParameter((edge.From.X + edge.To.X) / 2d))))
            .Distinct().Strict();

    internal Seq<Primitive> Courses(double from, double pitch)
        => toSeq(Range((int)double.Ceiling((Up.T0 - from) / pitch), (int)double.Floor(Up.Length / pitch) + 1)).Map(course => from + course * pitch)
            .Bind(level => Solid(level).Map<Primitive>(span => new Primitive.Path(Frame.PointAt(span.T0, level), Frame.PointAt(span.T1, level)))).Strict();

    internal LayoutRequest Request(Vector2d start, double meters, UnitsNet.Length tile) {
        return new LayoutRequest(new LayoutFace(new((float)(Across.T0 * meters), (float)(Up.T0 * meters), 0f), new((float)(Across.T1 * meters), (float)(Up.T1 * meters), 0f))) {
            Tile = Some((tile, tile)),
            Instance = MaterialInstance.Of(new LayoutWall {
                Origin = new((float)(start.X * meters), (float)(start.Y * meters), 0f), Outline = Some(new ArcPolygon(Ring(Loops[0]), Loops.Tail.Map(Ring).Strict())),
            }),
        };

        Seq<ArcVertex> Ring(Seq<Point2d> corners) => corners.Map(corner => new ArcVertex(new(corner.X * meters, corner.Y * meters))).Strict();
    }

    internal WallFace Moved(double along, double up)
        => new(Target, Frame with { Origin = Frame.PointAt(-along, -up) }, Loops.Map(loop => loop.Map(corner => corner + new Vector2d(along, up)).Strict()).Strict());

    internal bool Meets(WallFace next, double tolerance) {
        Vector3d apart = next.Frame.PointAt(next.Across.T0, 0d) - Frame.PointAt(Across.T1, 0d);
        return Frame.YAxis.IsParallelTo(next.Frame.YAxis) is 1 && (apart - apart * Frame.YAxis * Frame.YAxis).Length <= tolerance;
    }

    // --- [READING]

    internal static Fin<Seq<WallFace>> Read(RhinoObject owner, SurfaceTarget target, double tolerance) {
        Extrusion? extrusion = owner.Geometry as Extrusion;
        using Brep? made = extrusion?.ToBrep(splitKinkyFaces: !target.Face.IsSet);
        ComponentIndex face = target.Face.IsSet && extrusion is not null ? extrusion.GetBrepFormComponentIndex(target.Face) : target.Face;
        return (made ?? owner.Geometry as Brep) switch {
            { } brep => toSeq(brep.Faces).Filter(found => !face.IsSet || found.FaceIndex == face.Index).Choose(found => Flat(found, target, tolerance)).Strict(),
            null => Fault.Of(RhinoReason.Unsupported, owner.ObjectType),
        };
    }

    private static Option<WallFace> Flat(BrepFace face, SurfaceTarget target, double tolerance) {
        Vector3d normal = face.NormalAt(face.Domain(0).Mid, face.Domain(1).Mid) * (face.OrientationIsReversed ? -1d : 1d);
        bool lies = double.Abs(normal.Z) > 1d - RhinoMath.SqrtEpsilon;
        Vector3d up = lies ? Vector3d.YAxis : Vector3d.ZAxis - normal.Z * normal;
        Plane frame = new(face.PointAt(face.Domain(0).Mid, face.Domain(1).Mid), Vector3d.CrossProduct(up, normal), up);
        return Conversions.Present(face.IsPlanar(tolerance), toSeq(face.Loops.Where(static loop => loop.LoopType is BrepLoopType.Outer or BrepLoopType.Inner)
                .OrderBy(static loop => loop.LoopType is BrepLoopType.Inner)).Choose(loop => Corners(loop, frame, tolerance)).Strict())
            .Filter(static loops => !loops.IsEmpty).Map(loops => new WallFace(target, frame, loops)).Map(static flat => flat.Moved(-flat.Across.T0, 0d));
    }

    private static Option<Seq<Point2d>> Corners(BrepLoop loop, Plane frame, double tolerance) {
        using Curve? bound = loop.To3dCurve();
        using PolylineCurve? sides = bound?.ToPolyline(tolerance, RhinoMath.ToRadians(5d), 0d, 0d);
        return Optional(sides).Map(line => toSeq(Range(0, line.PointCount - 1)).Choose(index =>
            frame.RemapToPlaneSpace(line.Point(index), out Point3d at) ? Some(new Point2d(at)) : None).Strict()).Filter(static corners => corners.Count > 2);
    }
}

internal sealed record LaidCount(
    (MaterialDesign Design, UnitsNet.Length Formed, double Along, double Up, double Return) At, LaidRun Run, Seq<(string Name, double Along, double Narrowest, int Bought)> Starts);

internal sealed record SettingOut(Seq<WallFace> Faces, Seq<WallFace> Apart, LengthUnit Units, double Tolerance) {
    private const double Sliver = 0.02;

    public double Along { get; init; }
    public double Up { get; init; }
    public double Return { get; init; }
    public HashMap<(MaterialDesign Design, UnitsNet.Length Formed), Fin<LaidBond>> Bonds { get; init; }
    public Option<LaidCount> Counted { get; init; }
    private Option<LaidBond> Latest { get; init; }

    internal double Reach => Faces.Last.Map(static face => face.Across.T1).IfNone(0d);

    internal double Height => Faces.Map(static face => face.Up.T1).Max(0d);

    internal Seq<SurfaceTarget> Targets => (Faces + Apart).Map(static face => face.Target).Distinct().Strict();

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
        double tolerance = units.Tolerances.Absolute;
        return flats.Head.Map(first => {
            Seq<WallFace> after = Chained(first, flats.Tail, (from, next) => from.Meets(next, tolerance));
            Seq<WallFace> before = Chained(first, Rest(after), (from, next) => next.Meets(from, tolerance));
            Seq<WallFace> run = before.Rev() + first.Cons(after);
            Vector3d up = first.Frame.YAxis;
            double foot = run.Map(face => Elevation(face, up)).Min(double.PositiveInfinity);
            Seq<double> starts = run.Scan(0d, static (at, face) => at + face.Across.Length).Strict();
            return new SettingOut(run.Zip(starts, (face, start) => Footed(face, start, foot)).Strict(),
                Rest(before + after).Map(face => Footed(face, 0d, face.Frame.YAxis.IsParallelTo(up) is 1 ? foot : Elevation(face, face.Frame.YAxis))).Strict(), units.Length, tolerance) {
                Along = run.Count > 1 ? starts[1] : 0d,
            };
        });

        Seq<WallFace> Rest(Seq<WallFace> taken) => flats.Tail.Filter(face => !taken.Exists(held => ReferenceEquals(held, face))).Strict();

        static double Elevation(WallFace face, Vector3d up) => (Vector3d)face.Frame.PointAt(0d, face.Up.T0) * up;

        static WallFace Footed(WallFace face, double start, double foot) => face.Moved(start, Elevation(face, face.Frame.YAxis) - foot - face.Up.T0);
    }

    private static Seq<WallFace> Chained(WallFace first, Seq<WallFace> others, Func<WallFace, WallFace, bool> meets)
        => toSeq(LanguageExt.List.unfold((At: first, Others: others), held => held.Others.Find(next => meets(held.At, next))
            .Map(next => (next, (At: next, Others: held.Others.Filter(other => !ReferenceEquals(other, next)).Strict()))))).Strict();

    internal IO<Option<SettingOut>> With(RhinoDoc doc, DocumentUnits units, Seq<SurfaceTarget> more)
        => Read(doc, units, Targets + more).Map(read => read.Map(next => {
            Point3d start = Point(Up);
            SettingOut same = next with { Up = Up, Return = Return, Bonds = Bonds, Latest = Latest };
            return next.Faces.Choose(face => face.Frame.RemapToPlaneSpace(start, out Point3d at) && double.Abs(at.Z) <= Tolerance
                    && at.X >= face.Across.T0 - Tolerance && at.X <= face.Across.T1 + Tolerance ? Some(at) : None).Head
                .Map(at => same with { Along = at.X, Up = at.Y }).IfNone(same);
        }));

    private IO<Option<SettingOut>> Kept(RhinoDoc doc, MaterialFinish finish)
        => (from owner in Calls.Of(() => doc.Objects.FindId(Faces[0].Target.Object))
            from mappings in TexturePlacement.Read(owner)
            from found in mappings.Find(row => row.Channel == finish.MappingChannel).Traverse(row => row.Evaluate(Faces.Map(static face =>
                (face.Frame.PointAt(face.Across.Mid, face.Up.Mid), face.Frame.ZAxis)).Strict())).As()
            select from middles in found
                   let side = Quantities.As(finish.Width, Units)
                   let lead = Bond(finish).Map(static bond => bond.Lead).IfNone(Vector2d.Zero)
                   let starts = middles.Zip(Faces, (middle, face) => new Vector2d(face.Across.Mid, face.Up.Mid) - side / finish.MappedScale * new Vector2d(middle.Texture.X, middle.Texture.Y)).Strict()
                   from start in starts.Head
                   select this with {
                       Along = Wrapped(start.X + lead.X, side),
                       Up = Wrapped(start.Y + lead.Y, side),
                       Return = starts.At(1).Map(next => Wrapped(next.X - start.X, side)).IfNone(0d),
                   }).Bracket();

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
        return Faces.Map((face, index) => face.Piers(Tolerance).Bind(pier => {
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
        => toSeq(Faces.Bind(face => face.Ledges(Tolerance)).DistinctBy(ledge => (double.Round(ledge.At / Tolerance), ledge.Below)).OrderBy(static ledge => ledge.At)).Strict();

    // --- [CUTS]

    internal double Slack(LaidBond bond) => double.Max(Tolerance, bond.Joint.Beside / 4d);

    internal double PerUnit(MaterialFinish finish) => Quantities.From(1d, Units).Meters.ToDouble() / finish.Scale;

    internal IO<LaidRun> Laid(MaterialFinish finish, LaidBond bond) {
        double meters = PerUnit(finish);
        return Started(bond.Lead).MapM(wall => MaterialPieces.Of(finish.Design, wall.Face.Request(wall.Start, meters, finish.Formed))).Map(walls => {
            Seq<CutPiece> cuts = walls.Map((wall, face) => wall.Pieces.Filter(static piece => piece.IsCut && piece.Outline.Area / (piece.Size.Length * piece.Size.Height) is > Sliver and < 1d - Sliver)
                .Map(piece => (Piece: piece, Box: piece.Outline.Bounds)).Filter(cut => !Turns(face, cut.Box.Min.X / meters, cut.Box.Max.X / meters))
                .Map(cut => new CutPiece(face, cut.Piece, cut.Box.Size.X / meters))).Flatten().Strict();
            return new LaidRun(cuts, walls.Sum(static wall => wall.Pieces.Count) - cuts.Count, walls.Map(static wall => wall.Order).Strict());
        });

        bool Turns(int face, double from, double to)
            => to - from >= bond.Half - Slack(bond) && face < Faces.Count
                && ((face > 0 && from - Faces[face].Across.T0 <= 2d * Slack(bond)) || (face < Faces.Count - 1 && Faces[face].Across.T1 - to <= 2d * Slack(bond)));
    }

    internal IO<Seq<(string Name, double Along, double Narrowest, int Bought)>> Starts(MaterialFinish finish, LaidBond bond)
        => toSeq(Uprights(Some(bond)).DistinctBy(line => double.Round(Wrapped((this with { Along = line.At }).Start(0, bond.Lead).X, bond.Side) / (2d * Slack(bond))))).Strict()
            .MapM(line => (this with { Along = line.At }).Laid(finish, bond).Map(run => (line.Name, Along: line.At, run.Narrowest, run.Bought)))
            .Map(static starts => toSeq(starts.OrderByDescending(static start => start.Narrowest)).Strict());

    internal Point3d Placed(CutPiece cut, double across, double up, double proud) => (Faces + Apart)[cut.Face].Frame.PointAt(across, up, proud);
}
