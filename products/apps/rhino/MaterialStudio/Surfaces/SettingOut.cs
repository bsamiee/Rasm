using NetTopologySuite.Geometries;
using Rasm.Materials;
using Rasm.Materials.Designs;
using Rasm.Materials.Metal;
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

internal sealed record LaidRepeat(LaidUnits Laid, double Side) {
    private readonly Seq<(double Left, double Foot, double Length, double Height)> _units = Laid.Units.Map(static unit => unit.Face.EnvelopeInternal)
        .Map(box => (box.MinX * Side, box.MinY * Side, box.Width * Side, box.Height * Side)).Strict();

    internal double Joint { get; } = (Laid.Joint / Laid.Width).ToDouble() * Side;

    private Seq<(double Left, double Foot, double Length, double Height)> Stretchers {
        get {
            double longest = _units.Map(static unit => unit.Length).Max(0d);
            return _units.Filter(unit => unit.Length > 0.9 * longest).Strict();
        }
    }

    internal (double Length, double Height) Brick => (Stretchers.Average(static unit => unit.Length), Stretchers.Average(static unit => unit.Height));

    internal double Half => (Brick.Length - Joint) / 2d;

    internal Vector2d Lead
        => toSeq(Stretchers.OrderBy(static unit => double.Round(unit.Foot / unit.Height)).ThenBy(static unit => unit.Left)).Head
            .Map(static unit => new Vector2d(unit.Left, unit.Foot)).IfNone(Vector2d.Zero);

    internal Seq<(double Left, double Length)> Perpends {
        get {
            double grain = double.Max(Joint, Brick.Length / 50d) / 2d;
            return toSeq(_units.DistinctBy(unit => (double.Round(unit.Left / grain), double.Round(unit.Length / grain)))).Map(static unit => (unit.Left, unit.Length)).Strict();
        }
    }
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

    internal Seq<Interval> Piers => Parts.Map(static part => part.Across).Distinct().Strict();

    internal Seq<(double At, bool Below)> Ledges(double tolerance)
        => _edges.Filter(edge => double.Abs(edge.From.Y - edge.To.Y) <= tolerance && double.Abs(edge.From.X - edge.To.X) > tolerance)
            .Map(edge => (At: edge.From.Y, Below: Solid(edge.From.Y - 2d * tolerance).Exists(span => span.IncludesParameter((edge.From.X + edge.To.X) / 2d))))
            .Distinct().Strict();

    internal Seq<Primitive> Courses(double from, double pitch)
        => toSeq(Range((int)double.Ceiling((Up.T0 - from) / pitch), (int)double.Floor(Up.Length / pitch) + 1)).Map(course => from + course * pitch)
            .Bind(level => Solid(level).Map<Primitive>(span => new Primitive.Path(Frame.PointAt(span.T0, level), Frame.PointAt(span.T1, level)))).Strict();

    internal Polygon Region(Vector2d start, double side) {
        return GeometryFactory.Default.CreatePolygon(Ring(Loops[0]), [.. Loops.Tail.Map(Ring)]);

        LinearRing Ring(Seq<Point2d> corners)
            => GeometryFactory.Default.CreateLinearRing([.. corners.Add(corners[0]).Map(corner => new Coordinate((corner.X - start.X) / side, (corner.Y - start.Y) / side))]);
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

internal sealed record CutUnit(int Face, Geometry Piece, double Length, bool Whole, bool Turns);

internal sealed record SettingOut(Seq<WallFace> Faces, Seq<WallFace> Apart, LengthUnit Units, double Tolerance) {
    private const int Tries = 400;
    private static readonly Func<(SettingOut Held, LaidRepeat Bond), Seq<CutUnit>> s_cut = memo<(SettingOut Held, LaidRepeat Bond), Seq<CutUnit>>(static key => key.Held.Laid(key.Bond));

    public double Along { get; init; }
    public double Up { get; init; }
    public double Return { get; init; }
    public HashMap<(MaterialDesign Design, UnitsNet.Length Formed), LaidUnits> Traced { get; init; }
    private Option<LaidUnits> Latest { get; init; }

    internal double Reach => Faces.Last.Map(static face => face.Across.T1).IfNone(0d);

    internal double Height => Faces.Map(static face => face.Up.T1).Max(0d);

    internal Seq<SurfaceTarget> Targets => (Faces + Apart).Map(static face => face.Target).Distinct().Strict();

    private int Home => toSeq(Range(0, Faces.Count)).Find(index => Along < Faces[index].Across.T1 - Tolerance).IfNone(Faces.Count - 1);

    internal WallFace Starting => Faces[Home];

    internal Point3d Point(double up) => Starting.Frame.PointAt(Along, up);

    internal PolylineCurve Course(double up)
        => new(Faces.Head.Map(first => first.Frame.PointAt(first.Across.T0, up)).ToSeq() + Faces.Map(face => face.Frame.PointAt(face.Across.T1, up)));

    internal bool Awaits(MaterialFinish finish) => !Traced.ContainsKey((finish.Design, finish.Formed));

    internal Option<LaidRepeat> Bond(MaterialFinish finish) => Bond(finish, Traced.Find((finish.Design, finish.Formed)));

    internal Option<LaidRepeat> Nearest(MaterialFinish finish) => Bond(finish, Traced.Find((finish.Design, finish.Formed)) || Latest);

    private Option<LaidRepeat> Bond(MaterialFinish finish, Option<LaidUnits> laid)
        => laid.Filter(static held => !held.Units.IsEmpty).Map(held => new LaidRepeat(held, Quantities.As(finish.Width, Units)));

    internal SettingOut With(MaterialFinish finish, LaidUnits laid)
        => this with { Traced = Traced.AddOrUpdate((finish.Design, finish.Formed), laid), Latest = Some(laid) };

    // --- [READING]

    internal static IO<Option<SettingOut>> Read(RhinoDoc doc, DocumentUnits units, Seq<SurfaceTarget> targets, Option<(MaterialFinish Finish, LaidUnits Laid)> worn = default)
        => from flats in targets.Distinct().Strict().MapM(target => Calls.Of(() => doc.Objects.FindId(target.Object))
               .Bind(owner => IO.lift(() => WallFace.Read(owner, target, units.Tolerances.Absolute))))
           let run = Joined(flats.Flatten().Strict(), units)
           from kept in run.Bind(held => worn.Map(row => (Held: held.With(row.Finish, row.Laid), row.Finish))).Traverse(row => row.Held.Kept(doc, row.Finish)).As()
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
            SettingOut same = next with { Up = Up, Return = Return, Traced = Traced, Latest = Latest };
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
                   let starts = middles.Zip(Faces, (middle, face) => new Vector2d(face.Across.Mid, face.Up.Mid) - side * new Vector2d(middle.Texture.X, middle.Texture.Y)).Strict()
                   from start in starts.Head
                   select this with {
                       Along = Wrapped(start.X + lead.X, side),
                       Up = Wrapped(start.Y + lead.Y, side),
                       Return = starts.At(1).Map(next => Wrapped(next.X - start.X, side)).IfNone(0d),
                   }).Bracket();

    private double Wrapped(double value, double period) => value - period * double.Floor((value + Tolerance) / period);

    // --- [PLACING]

    private Vector2d Start(int face, Vector2d lead) => new(Along - lead.X + (face - Home) * Return, Up - lead.Y);

    internal Option<MaterialTarget> Walls(Option<MaterialTarget> other = default) {
        Seq<SurfaceTarget> taken = other.Map(static target => target is MaterialTarget.Surfaces { Rows: var rows } ? rows : []).IfNone([]);
        return Some(Targets.Filter(target => !taken.Exists(row => row == target)).Strict()).Filter(static rows => !rows.IsEmpty)
            .Map<MaterialTarget>(static rows => new MaterialTarget.Surfaces(rows));
    }

    internal (MaterialAppearance Appearance, MaterialTarget Target, Option<MaterialPlacement> Placement) On(MaterialAppearance appearance, MaterialTarget target) {
        Option<MaterialFinish> finish = Optional(appearance as MaterialFinish);
        Vector2d lead = finish.Bind(Nearest).Map(static bond => bond.Lead).IfNone(Vector2d.Zero);
        MaterialAppearance level = finish.Map<MaterialAppearance>(static held => held with { Across = 0d, Up = 0d, Rotation = 0d, MappedScale = 1d }).IfNone(appearance);
        return (level, target, new MappedPlacement(TextureMappingType.MeshMappingPrimitive) {
            Faces = (Faces.Map((face, index) => Papered(face, Start(index, lead))) + Apart.Map(face => Papered(face, Start(Home, lead)))).Strict(),
            Width = appearance.Repeat,
            Channel = finish.Filter(held => held.IsMapped && level == held).Map(static held => held.MappingChannel),
        });

        static PlacedFace Papered(WallFace face, Vector2d start)
            => new(face.Frame with { Origin = face.Frame.PointAt(start.X, start.Y) }, new Interval(face.Across.T0 - start.X, face.Across.T1 - start.X),
                new Interval(face.Up.T0 - start.Y, face.Up.T1 - start.Y));
    }

    internal LayoutRequest Request(MaterialFinish finish) {
        double meters = Quantities.From(1d, Units).Meters.ToDouble() / finish.Scale;
        double half = Nearest(finish).Map(static bond => bond.Joint / 2d).IfNone(0d);
        Seq<WallFace> row = (Faces + Apart.Zip(Apart.Scan(Reach, static (at, face) => at + face.Across.Length), static (face, at) => face.Moved(at, 0d))).Strict();
        return new LayoutRequest(row.Bind(static face => face.Parts).Map(part => new LayoutFace(At(part.Across.T0, part.Up.T0), At(part.Across.T1, part.Up.T1))).Strict()) {
            Instance = MaterialInstance.Of(new LayoutWall {
                Origin = At(Along - half, Up - half), Along = material_landing.joint, Up = material_landing.joint,
                Low = At(row.Map(static face => face.Across.T0).Min(0d), row.Map(static face => face.Up.T0).Min(0d)),
                High = At(row.Map(static face => face.Across.T1).Max(0d), row.Map(static face => face.Up.T1).Max(0d)),
            }),
        };

        System.Numerics.Vector3 At(double across, double up) => new((float)(across * meters), (float)(up * meters), 0f);
    }

    // --- [LINES]

    internal Seq<(double At, string Name)> Uprights(Option<LaidRepeat> bond) {
        (double brick, double joint) = bond.Map(static held => (held.Brick.Length, held.Joint)).IfNone((0d, 0d));
        return Faces.Map((face, index) => face.Piers.Bind(pier => {
            (bool from, bool to) = (pier.T0 > face.Across.T0 + Tolerance, pier.T1 < face.Across.T1 - Tolerance);
            return Seq(Some((At: pier.T0, Name: from ? "Jamb" : index is 0 ? "Left end" : "Corner")),
                Conversions.Present(brick > 0d && pier.Length > brick, (At: pier.T1 - brick, Name: to ? "Ends at the jamb" : index == Faces.Count - 1 ? "Ends at the right" : "Ends at the corner")),
                Conversions.Present(from && to, (At: pier.Mid + joint / 2d, Name: "Joint centered between openings")),
                Conversions.Present(brick > 0d && from && to, (At: pier.Mid - brick / 2d, Name: "Brick centered between openings"))).Somes();
        })).Flatten().Distinct().Strict();
    }

    internal Option<(double At, int Count)> Sill(LaidRepeat bond)
        => Ledges.Filter(ledge => ledge.Below && ledge.At > Up + 2d * (bond.Brick.Height + bond.Joint))
            .Map(ledge => (ledge.At, Count: (int)double.Round((ledge.At + bond.Joint - Up) / (bond.Brick.Height + bond.Joint)))).Head;

    internal Option<(double Joint, int Count)> Fitted(LaidRepeat bond, (double At, bool Below) ledge) {
        double rise = ledge.At - Up - (ledge.Below ? bond.Brick.Height : 0d);
        int count = (int)double.Round(rise / (bond.Brick.Height + bond.Joint));
        return Conversions.Present(count > 1 && rise > count * bond.Brick.Height, (rise / int.Max(count, 1) - bond.Brick.Height, count + (ledge.Below ? 1 : 0)));
    }

    internal Seq<(double At, bool Below)> Ledges
        => toSeq(Faces.Bind(face => face.Ledges(Tolerance)).DistinctBy(ledge => (double.Round(ledge.At / Tolerance), ledge.Below)).OrderBy(static ledge => ledge.At)).Strict();

    // --- [CUTS]

    internal Seq<CutUnit> Cuts(LaidRepeat bond) => s_cut((this, bond));

    private Seq<CutUnit> Laid(LaidRepeat bond)
        => Faces.Map((face, index) => {
            Vector2d start = Start(index, bond.Lead);
            Seq<double> turned = Seq(Conversions.Present(index > 0, face.Across.T0), Conversions.Present(index < Faces.Count - 1, face.Across.T1)).Somes().Strict();
            return bond.Laid.Cut(face.Region(start, bond.Side)).Map(row => {
                Seq<Envelope> parts = toSeq(Range(0, row.Piece.NumGeometries)).Map(part => row.Piece.GetGeometryN(part).EnvelopeInternal).Strict();
                double length = bond.Side * parts.Map(static part => part.Width).Max(0d);
                return new CutUnit(index, row.Piece, length, ReferenceEquals(row.Unit, row.Piece), length >= bond.Half - Slack(bond)
                    && turned.Exists(corner => parts.Exists(part => double.Min(double.Abs(start.X + bond.Side * part.MinX - corner), double.Abs(start.X + bond.Side * part.MaxX - corner)) <= 2d * Slack(bond))));
            });
        }).Flatten().Strict();

    internal double Slack(LaidRepeat bond) => double.Max(Tolerance, bond.Joint / 4d);

    internal Point3d Placed(int face, Coordinate at, LaidRepeat bond, double proud) {
        Vector2d start = Start(face, bond.Lead);
        return Faces[face].Frame.PointAt(start.X + bond.Side * at.X, start.Y + bond.Side * at.Y, proud);
    }

    // --- [EASING]

    private Seq<(double At, bool Before, int Face)> Ends
        => Faces.Map((face, index) => face.Piers.Bind(pier => Seq((At: pier.T0, Before: false, Face: index), (At: pier.T1, Before: true, Face: index)))).Flatten().Distinct().Strict();

    internal double Least(LaidRepeat bond) => Least(bond, bond.Lead, bond.Perpends, Ends);

    private double Least(LaidRepeat bond, Vector2d lead, Seq<(double Left, double Length)> perpends, Seq<(double At, bool Before, int Face)> ends)
        => ends.Bind(end => perpends.Bind(unit => {
            double from = end.At - Start(end.Face, lead).X - unit.Left;
            double into = from - bond.Side * double.Floor(from / bond.Side);
            return into > 2d * Slack(bond) && into < unit.Length - 2d * Slack(bond) ? Seq(end.Before ? into : unit.Length - into) : [];
        })).Min(double.PositiveInfinity);

    internal Seq<(string Name, SettingOut Held, double Least)> Starts(LaidRepeat bond) {
        (Vector2d lead, Seq<(double Left, double Length)> perpends, Seq<(double At, bool Before, int Face)> ends) = (bond.Lead, bond.Perpends, Ends);
        return toSeq(Uprights(Some(bond)).Map(line => (line.Name, Held: this with { Along = line.At }))
            .DistinctBy(row => double.Round(row.Held.Start(0, lead).X % bond.Side / (2d * Slack(bond))))
            .Select(row => (row.Name, row.Held, Least: row.Held.Least(bond, lead, perpends, ends)))
            .OrderByDescending(static row => row.Least)).Strict();
    }

    internal SettingOut Eased(LaidRepeat bond) {
        (Vector2d lead, Seq<(double Left, double Length)> perpends, Seq<(double At, bool Before, int Face)> ends) = (bond.Lead, bond.Perpends, Ends);
        double step = 2d * (bond.Brick.Length + bond.Joint) / Tries;
        Seq<double> returns = Faces.Count is 1 ? [Return] : Seq(Return, bond.Half, -bond.Joint).Distinct().Strict();
        return toSeq(returns.Bind(corner => toSeq(Range(-Tries / 2, Tries)).Map(shift => this with { Along = double.Clamp(Along + shift * step, 0d, Reach), Return = corner }))
            .Map(held => (Held: held, Least: double.Min(held.Least(bond, lead, perpends, ends), bond.Half - Slack(bond))))
            .OrderByDescending(row => double.Round(row.Least / Slack(bond))).ThenBy(row => double.Abs(row.Held.Along - Along) + double.Abs(row.Held.Return - Return)))
            .Head.Map(static row => row.Held).IfNone(this);
    }
}
