using Rasm.Geometry;
using Rasm.Materials.Designs;
using Rasm.Materials.Layouts;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.Traversals;
using Rhino;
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
            (scale * LaidRun.Width(read.Joints, beside: true), scale * LaidRun.Width(read.Joints, beside: false)), read.Pieces.Map(static piece => piece.Place.Course).Distinct().Count));
    }
}

internal sealed record LaidCount(
    (MaterialDesign Design, UnitsNet.Length Formed, double Along, double Up, double Return) At, LaidRun Run, Seq<(string Name, double Along, double Narrowest, int Bought)> Starts);

internal sealed record SettingOut(Seq<WallFace> Faces, Seq<WallFace> Apart, LengthUnit Units, double Tolerance) {
    public double Along { get; init; }
    public double Up { get; init; }
    public double Return { get; init; }
    public HashMap<(MaterialDesign Design, UnitsNet.Length Formed), Fin<LaidBond>> Bonds { get; init; }
    public Option<LaidCount> Counted { get; init; }
    internal int Left { get; private init; }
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
        => (from read in targets.Distinct().Strict().MapM(target => Calls.Of(() => doc.Objects.FindId(target.Object)).Bind(owner => WallFace.Read(owner, target, units.Tolerances.Absolute)))
            let parts = read.Flatten().Strict()
            let run = Joined(parts.Choose(static part => part.Flat).Strict(), units).Map(held => held with { Left = parts.Count(static part => part.Flat.IsNone) })
            from kept in run.Bind(held => worn.Map(row => (Held: held.With(row.Finish, row.Bond), row.Finish))).Traverse(row => row.Held.Kept(doc, row.Finish)).As()
            select kept.Bind(identity) || run).Bracket().OnMainThread;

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

    internal Option<(double Joint, int Count)> Sill(LaidBond bond) => Ledges.Filter(static ledge => ledge.Below).Choose(ledge => Fitted(bond, ledge)).Head;

    internal Option<(double Joint, int Count)> Fitted(LaidBond bond, (double At, bool Below) ledge) {
        double rise = ledge.At - Up - (ledge.Below ? bond.Brick.Height : 0d);
        int count = (int)double.Round(rise / (bond.Brick.Height + bond.Joint.Above), MidpointRounding.ToEven);
        return Conversions.Present(count > 1 && rise > count * bond.Brick.Height, (rise / int.Max(count, 1) - bond.Brick.Height, count + (ledge.Below ? 1 : 0)));
    }

    internal Seq<(double At, bool Below)> Ledges
        => toSeq(Faces.Bind(face => face.Ledges).DistinctBy(ledge => (double.Round(ledge.At / Tolerance, MidpointRounding.ToEven), ledge.Below)).OrderBy(static ledge => ledge.At)).Strict();

    // --- [CUTS]

    internal double PerUnit(MaterialFinish finish) => Quantities.From(1d, Units).Meters.ToDouble() / finish.Scale;

    internal LaidSurface Placed(MaterialFinish finish, LaidBond bond) {
        double meters = PerUnit(finish);
        return new LaidSurface(Started(bond.Lead).Choose(wall => LaidFace.Of(wall.Face, Transform.Diagonal(meters, meters, -meters)
            * Transform.Translation(-wall.Start.X, -wall.Start.Y, 0d) * Transform.PlaneToPlane(wall.Face.Frame, Plane.WorldXY), Transform.Identity)).Strict(), [], Left);
    }

    internal IO<LaidRun> Laid(MaterialFinish finish, LaidBond bond) => LaidRun.Read(finish, Placed(finish, bond));

    internal IO<Seq<(string Name, double Along, double Narrowest, int Bought)>> Starts(MaterialFinish finish, LaidBond bond)
        => toSeq(Uprights(Some(bond)).DistinctBy(line => double.Round(Wrapped((this with { Along = line.At }).Start(0, bond.Lead).X, bond.Side) / double.Max(Tolerance, bond.Joint.Beside / 2d), MidpointRounding.ToEven))).Strict()
            .MapM(line => (this with { Along = line.At }).Laid(finish, bond).Map(run => (line.Name, Along: line.At, run.Narrowest, run.Bought)))
            .Map(static starts => toSeq(starts.OrderByDescending(static start => start.Narrowest)).Strict());
}
