using System.Globalization;
using Rasm.Editing;
using Rasm.Geometry;
using Rasm.Masonry;
using Rasm.Materials.Designs;
using Rasm.Materials.Layouts;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Materials;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Units;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.Traversals;
using Rhino;
using Rhino.Render;

namespace MaterialStudio.Surfaces;

// --- [TYPES] ---------------------------------------------------------------------------

internal enum WallCorner { Bonded, Mitered, Square }

internal sealed record LaidBond(double Side, (double Length, double Height, double Depth) Brick, Vector2d Lead, (double Beside, double Above) Joint, int Courses) {
    private const double Longest = 0.9;

    internal static (MaterialDesign Design, UnitsNet.Length Formed, double Scale) Pattern(MaterialFinish finish) => (finish.Design, finish.Formed, finish.Scale);

    internal static IO<LaidBond> Read(MaterialFinish finish, LengthUnit units)
        => MaterialPieces.Of(finish.Design, new LayoutRequest { Tile = Some((finish.Formed, finish.Formed)) }).Bind(read => IO.lift(
            Of(read, Quantities.As(finish.Width, units), finish.Formed.Meters.ToDouble()).ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialPiece)))));

    internal double Half => (Brick.Length - Joint.Beside) / 2d;
    private bool IsThin => Brick.Depth > 0d && Brick.Depth < Half - Joint.Beside;
    internal Seq<WallCorner> Corners => IsThin ? [WallCorner.Bonded, WallCorner.Mitered, WallCorner.Square] : [WallCorner.Bonded, WallCorner.Mitered];

    internal WallCorner Corner(double shift)
        => shift < Joint.Beside / 2d ? WallCorner.Mitered : IsThin && shift <= Brick.Depth + Joint.Beside / 2d ? WallCorner.Square : WallCorner.Bonded;

    internal double Shift(WallCorner corner)
        => corner switch {
            WallCorner.Mitered => -Joint.Beside,
            WallCorner.Square => Brick.Depth,
            WallCorner.Bonded => Half,
        };

    internal double Closing(double joint) => Side + Courses * (joint - Joint.Above);

    private static Option<LaidBond> Of(MaterialPieces read, double side, double formed) {
        double scale = side / formed;
        Seq<Bounds> boxes = read.Pieces.Map(static piece => piece.Outline.Bounds).Strict();
        double least = Longest * boxes.Map(static box => box.Size.X).Max(0d);
        return toSeq(boxes.Filter(box => box.Size.X > least).OrderBy(static box => box.Min.Y).ThenBy(static box => box.Min.X)).Head.Map(first => new LaidBond(side,
            (first.Size.X * scale, first.Size.Y * scale, scale * read.Pieces.Map(static piece => piece.Size.Depth).Max(0d)), new Vector2d(first.Min.X * scale, first.Min.Y * scale),
            (scale * LaidRun.Width(read.Joints, beside: true), scale * LaidRun.Width(read.Joints, beside: false)), read.Pieces.Map(static piece => piece.Place.Course).Distinct().Count));
    }
}

internal sealed record WallEdge(string Name, int Face, bool IsLevel, double At, bool Ends) {
    internal Key Key => new Key.Named(string.Create(CultureInfo.InvariantCulture, $"{Name} {Face} {At:R}"));
}

internal sealed record BrickCorner(WallFace Face, double At, double Up, bool IsRight, bool IsTop, double Length) {
    internal Point3d Place => Face.Frame.PointAt(At, Up);

    internal Seq<(double At, string Name)> Beside(double joint) {
        double inward = IsRight ? -1d : 1d;
        Seq<Interval> piers = Face.Piers;
        return (piers.Map(pier => IsRight ? (At: pier.T1, Name: "Brick ends here") : (At: pier.T0, Name: "Brick starts here"))
            + (piers + Face.Openings).Bind(span => Seq((At: span.Mid + inward * joint / 2d, Name: "Joint centered"), (At: span.Mid - inward * Length / 2d, Name: "Brick centered")))).Distinct().Strict();
    }
}

internal readonly record struct LaidAt((MaterialDesign Design, UnitsNet.Length Formed, double Scale) Pattern, Seq<SurfaceTarget> Targets, double Along, double Up, double Return, Seq<WallEdge> Met);
internal sealed record LaidStart(string Name, double Along, double Narrowest, int Bought, bool IsShort);
internal sealed record LaidCount(LaidAt At, LaidRun Run, Seq<LaidStart> Starts, Seq<(WallEdge Edge, Option<CutPiece> Cut)> Edges);

internal sealed record SettingOut(Seq<WallFace> Faces, Seq<WallFace> Apart, LengthUnit Units, double Tolerance) {
    private readonly Seq<int> _corners = Faces.Zip(Faces.Tail, static (face, next) => face.Turns(next) ? 1 : 0).Scan(0, static (count, turn) => count + turn).Strict();

    public double Along { get; init; }
    public double Up { get; init; }
    public double Return { get; init; }
    public HashMap<(MaterialDesign Design, UnitsNet.Length Formed, double Scale), Fin<LaidBond>> Bonds { get; init; }
    public Option<LaidCount> Counted { get; init; }
    public Seq<WallEdge> Met { get; init; }
    public Option<BrickCorner> Taken { get; init; }
    public Option<double> Before { get; init; }
    internal int Left { get; private init; }
    private Option<LaidBond> Latest { get; init; }
    private Option<(int Face, double Along)> Fixed { get; init; }

    internal bool HasCorners => _corners.Exists(static count => count > 0);
    internal double Reach => Faces.Last.Map(static face => face.Across.T1).IfNone(0d);
    internal double Height => Faces.Map(static face => face.Up.T1).Max(0d);
    internal Seq<SurfaceTarget> Targets { get; } = (Faces + Apart).Map(static face => face.Target).Distinct().Strict();
    internal WallFace Starting => Faces[Home(Along)];
    private int Home(double along) => toSeq(Range(0, Faces.Count)).Find(index => along < Faces[index].Across.T1 - Tolerance).IfNone(Faces.Count - 1);

    internal Seq<double> Lengths
        => toSeq(Faces.Zip(_corners).GroupBy(static row => row.Second)).Map(static wall => wall.Sum(static row => row.First.Across.Length)).Distinct().Strict();

    internal (Seq<WallFace> Faces, Seq<double> Ends) Wall(WallFace face) {
        Seq<int> same = Place(face).ToSeq()
            .Bind(place => toSeq(Range(0, Faces.Count)).Filter(index => _corners[index] == _corners[place])).Strict();
        return same.IsEmpty ? ([face], face.Piers.Bind(static pier => Seq(pier.T0, pier.T1)).Distinct().Strict())
            : (same.Map(index => Faces[index]).Strict(), same.Bind(index => Faces[index].Piers.Bind(pier => {
                (_, _, bool starts, bool ends, _) = Ends(index, pier);
                return Seq(Conversions.Present(starts, pier.T0), Conversions.Present(ends, pier.T1)).Somes();
            })).Distinct().Strict());
    }

    internal bool Covers(ReachedSurface surface)
        => surface.Placed.Within.IsEmpty && WallFace.Targets(surface).ForAll(part => Targets.Exists(held => held.Object == part.Object && (!held.Face.IsSet || held.Face == part.Face)));

    internal Plane Start(double along) {
        Plane frame = Faces[Home(along)].Frame;
        return frame with { Origin = frame.PointAt(along, Up) };
    }

    internal Primitive.Path Course(double up)
        => new([Faces[0].Frame.PointAt(Faces[0].Across.T0, up), .. Faces.Map<ScalarPoint>(face => face.Frame.PointAt(face.Across.T1, up))]);

    internal LaidAt At(MaterialFinish finish) => new(LaidBond.Pattern(finish), Targets, Along, Up, Return, Met);
    internal Option<LaidBond> Bond(MaterialFinish finish) => Bonds.Find(LaidBond.Pattern(finish)).Bind(static read => read.ToOption());
    internal Option<LaidBond> Nearest(MaterialFinish finish) => Bond(finish) || Latest;

    internal SettingOut With(MaterialFinish finish, Fin<LaidBond> bond)
        => this with { Bonds = Bonds.AddOrUpdate(LaidBond.Pattern(finish), bond), Latest = bond.ToOption() || Latest };

    private bool Follows(int index) => index > 0 && index < Faces.Count && _corners[index] == _corners[index - 1];
    private double Shift(int from, int to) => (_corners[to] - _corners[from]) * Return;
    private Option<int> Place(WallFace face) => toSeq(Range(0, Faces.Count)).Find(index => ReferenceEquals(Faces[index], face));
    private double Wrapped(double value, double period) => value - period * double.Floor((value + Tolerance) / period);

    // --- [READING]

    internal static IO<Option<SettingOut>> Read(RhinoDoc doc, DocumentUnits units, Seq<SurfaceTarget> targets, Option<(MaterialFinish Finish, Fin<LaidBond> Bond)> worn = default)
        => (from read in targets.Distinct().Strict().MapM(target => Calls.Of(() => doc.Objects.FindId(target.Object)).Bind(owner => WallFace.Read(owner, target, units.Tolerances)))
            let parts = read.Flatten().Strict()
            let run = Joined(parts.Choose(static part => part.Flat).Strict(), units).Map(held => held with { Left = parts.Count(static part => part.Flat.IsNone) })
            from kept in run.Bind(held => worn.Map(row => (Held: held.With(row.Finish, row.Bond), row.Finish))).Traverse(row => row.Held.Kept(doc, row.Finish)).As()
            select kept.Bind(identity) || run).Bracket().OnMainThread;

    internal IO<Option<SettingOut>> With(RhinoDoc doc, DocumentUnits units, Seq<SurfaceTarget> more)
        => Read(doc, units, Targets + more).Map(read => read.Map(next => {
            Point3d start = Start(Along).Origin;
            SettingOut same = next with { Up = Up, Return = Return, Bonds = Bonds, Latest = Latest };
            return next.Faces.Choose(face => face.Frame.RemapToPlaneSpace(start, out Point3d at) && double.Abs(at.Z) <= Tolerance
                    && at.X >= face.Across.T0 - Tolerance && at.X <= face.Across.T1 + Tolerance ? Some(at) : None).Head
                .Map(at => same with { Along = at.X, Up = at.Y }).IfNone(same);
        }));

    private static Option<SettingOut> Joined(Seq<WallFace> flats, DocumentUnits units) {
        Seq<Seq<WallFace>> chains = LaidRun.Chains(flats, static (face, next) => face.Meets(next));
        return chains.Head.Map(run => Set(run, chains.Tail.Flatten().Strict()));

        SettingOut Set(Seq<WallFace> run, Seq<WallFace> apart) {
            Vector3d up = flats[0].Frame.YAxis;
            double foot = run.Map(face => Elevation(face, up)).Min(double.PositiveInfinity);
            Seq<double> starts = run.Scan(0d, static (at, face) => at + face.Across.Length).Strict();
            return new SettingOut(run.Zip(starts, (face, start) => Footed(face, start, foot)).Strict(),
                apart.Map(face => Footed(face, 0d, face.Frame.YAxis.IsParallelTo(up, units.Tolerances.Angle) is 1 ? foot : Elevation(face, face.Frame.YAxis))).Strict(), units.Length, units.Tolerances.Absolute) {
                Along = toSeq(Range(1, run.Count - 1)).Find(index => run[index - 1].Turns(run[index])).Map(index => starts[index]).IfNone(0d),
            };
        }

        static double Elevation(WallFace face, Vector3d up) => (Vector3d)face.Frame.PointAt(0d, face.Up.T0) * up;
        static WallFace Footed(WallFace face, double start, double foot) => face.Moved(start, Elevation(face, face.Frame.YAxis) - foot - face.Up.T0);
    }

    private IO<Option<SettingOut>> Kept(RhinoDoc doc, MaterialFinish finish)
        => from starts in Faces[0].Cons(Faces.Zip(_corners).Filter(static row => row.Second > 0).Map(static row => row.First).Take(1)).Strict().MapM(face =>
               from owner in Calls.Of(() => doc.Objects.FindId(face.Target.Object)).OnMainThread
               from lies in finish.Lying(doc, owner, [new Rectangle3d(face.Frame, face.Across, face.Up)])
               select lies.Head.Bind(identity).Bind(to => to.TryGetInverse(out Transform back) && face.Frame.RemapToPlaneSpace(back * Point3d.Origin, out Point3d at) ? Some(at) : None))
           let side = Quantities.As(finish.Width, Units)
           let bond = Bond(finish)
           let lead = bond.Map(static held => held.Lead).IfNone(Vector2d.Zero)
           let joint = bond.Map(static held => held.Joint.Beside).IfNone(0d)
           select starts[0].Map(start => {
               SettingOut turned = this with {
                   Up = Wrapped(start.Y + lead.Y, side),
                   Return = starts.At(1).Bind(identity).Map(next => Wrapped(next.X - start.X + joint, side) - joint).IfNone(0d),
               };
               return turned with { Along = turned.Beginning(side, 0, start.X + lead.X) };
           });

    // --- [MOVING]

    internal (Seq<SurfaceTarget> Targets, double Along, double Up, double Return, Seq<WallEdge> Met) Stated => (Targets, Before.IfNone(Along), Up, Return, Met);

    internal SettingOut Rested() => this with { Along = Before.IfNone(Along), Before = None, Taken = None };
    internal SettingOut Begun(double along) => this with { Along = along, Before = None, Taken = None, Fixed = None, Met = Met.Filter(static edge => edge.IsLevel).Strict() };

    private SettingOut Begun(LaidBond bond, int face, double along)
        => this with { Along = Beginning(bond.Side, face, along), Before = None, Taken = None, Fixed = Some((face, along)) };

    internal SettingOut Turned(LaidBond bond, double shift) {
        SettingOut turned = this with { Return = shift, Taken = None };
        return Fixed.Map(held => turned.Begun(bond, held.Face, held.Along)).IfNone(turned);
    }

    internal SettingOut Moved(LaidBond bond, BrickCorner corner, double at, double up) {
        int home = Home(Along);
        int face = Place(corner.Face).IfNone(home);
        (bool aside, bool rises) = (double.Abs(at - corner.At) > Tolerance, double.Abs(up - corner.Up) > Tolerance);
        return Begun(bond, face, Along + Shift(home, face) + at - corner.At) with {
            Up = rises ? Wrapped(Up + up - corner.Up, bond.Side) : Up,
            Met = Met.Filter(edge => edge.IsLevel ? !rises : !aside).Strict(),
            Taken = Some(corner with { At = at, Up = rises ? up : corner.Up }),
        };
    }

    internal SettingOut Meeting(LaidBond bond, WallEdge edge) {
        Seq<WallEdge> beside = Met.Filter(held => held != edge && held.IsLevel == edge.IsLevel && (edge.IsLevel || _corners[held.Face] == _corners[edge.Face])).Strict();
        return Aligned(bond, (Met.Filter(held => held.IsLevel != edge.IsLevel) + (Met.Exists(held => held == edge) ? beside : toSeq(beside.TakeLast(1)).Add(edge))).Strict());
    }

    private double Beginning(double side, int face, double along)
        => toSeq(toSeq(Range(0, Faces.Count)).OrderBy(index => int.Abs(index - face))).Choose(index => {
            double foot = Faces[index].Across.T0;
            double at = foot + Wrapped(along + Shift(face, index) - foot, side);
            return Conversions.Present(at < Faces[index].Across.T1 - Tolerance, at);
        }).Head.IfNone(along);

    private SettingOut Aligned(LaidBond bond, Seq<WallEdge> met) {
        Option<WallEdge> foot = toSeq(met.Filter(static edge => edge.IsLevel).OrderBy(static edge => edge.At)).Head;
        SettingOut begun = toSeq(met.Filter(static edge => !edge.IsLevel).OrderBy(static edge => edge.At)).Strict() switch {
            [var only] => Begun(bond, only.Face, only.Ends ? only.At - bond.Brick.Length : only.At),
            [var left, var right] => Begun(bond, left.Face, Centered(bond, left, right)),
            _ => this,
        };
        return begun with {
            Up = foot.Map(edge => edge.Ends ? edge.At - bond.Brick.Height : edge.At).IfNone(Up),
            Before = None,
            Taken = None,
            Met = met,
        };
    }

    private double Centered(LaidBond bond, WallEdge left, WallEdge right) {
        (double middle, double half) = ((left.At + right.At) / 2d, (right.At - left.At) / 2d);
        (double joint, double brick) = (middle + bond.Joint.Beside / 2d, middle - bond.Brick.Length / 2d);
        return Shown(half - bond.Joint.Beside / 2d) >= Shown(half + bond.Brick.Length / 2d) ? joint : brick;

        double Shown(double past) {
            double part = Wrapped(past, bond.Brick.Length + bond.Joint.Beside);
            return part <= Tolerance || part >= bond.Brick.Length ? bond.Brick.Length : left.Ends ? bond.Brick.Length - part : part;
        }
    }

    // --- [PLACING]

    internal IO<Unit> Courses(RhinoDoc doc, MaterialTarget target, Option<MaterialFinish> finish) {
        Option<LaidBond> bond = finish.Bind(Bond);
        return target is MaterialTarget.Surfaces surfaces
            ? toSeq(Started(Vector2d.Zero).Filter(wall => surfaces.Rows.Exists(target => target == wall.Face.Target)).GroupBy(static wall => wall.Face.Target.Object))
                .IterM(wall => {
                    Seq<Placed<WallCourses>> levels = toSeq(wall).Choose(row => bond.Map(laid => {
                        Plane frame = row.Face.Frame;
                        double step = laid.Brick.Height + laid.Joint.Above;
                        (double first, WallCourses rows) = WallCourses.Between((row.Face.Up.T0, row.Face.Up.T1), step, row.Start.Y);
                        return new Placed<WallCourses>(frame.PointAt(row.Start.X, first), frame.XAxis, frame.YAxis * step, frame.ZAxis, rows);
                    })).Strict();
                    return DictionaryCodec.Placements<WallCourses>().Edit(doc, new ObjectTarget.Ids([wall.Key]), before => {
                        Seq<Placed<WallCourses>> kept = before.IfNone([]).Filter(course => !wall.Any(row =>
                            row.Face.Frame.ZAxis.IsParallelTo(course.Z, row.Face.Tolerances.Angle) is 1 && double.Abs(row.Face.Frame.DistanceTo(course.Origin)) <= Tolerance)).Strict();
                        return Conversions.Present(!levels.IsEmpty || !kept.IsEmpty, (kept + levels).Strict());
                    }).Map(unit);
                })
            : unitIO;
    }

    internal Option<MaterialTarget> Walls(Option<MaterialTarget> other = default) {
        Seq<SurfaceTarget> taken = other.Map(static target => target is MaterialTarget.Surfaces { Rows: var rows } ? rows : []).IfNone([]);
        return Some(toSeq(Targets.AsEnumerable().Except(taken)).Strict()).Filter(static rows => !rows.IsEmpty)
            .Map<MaterialTarget>(static rows => new MaterialTarget.Surfaces(rows));
    }

    internal (MaterialAppearance Appearance, MaterialTarget Target, Option<MaterialPlacement> Placement) On(MaterialAppearance appearance, MaterialTarget target) {
        Option<MaterialFinish> finish = Optional(appearance as MaterialFinish);
        Option<MaterialFinish> shared = finish.Filter(static held => held is { IsMapped: true, Across: 0d, Up: 0d } && held.Rotation == UnitsNet.Angle.Zero);
        return (shared.IsSome ? appearance : finish.Map<MaterialAppearance>(static held => held with { Across = 0d, Up = 0d, Rotation = UnitsNet.Angle.Zero, MappedScale = 1d }).IfNone(appearance), target,
            new MappedPlacement(TextureMappingType.MeshMappingPrimitive) {
                Faces = Started(finish.Bind(Nearest).Map(static bond => bond.Lead).IfNone(Vector2d.Zero)).Map(static wall => Papered(wall.Face, wall.Start)).Strict(),
                Width = shared.Map(static held => held.Width / Quantities.Exact(held.MappedScale)) || appearance.Repeat,
                Channel = shared.Map(static held => held.MappingChannel),
            });

        static PlacedFace Papered(WallFace face, Vector2d start)
            => new(face.Frame with { Origin = face.Frame.PointAt(start.X, start.Y) }, new Interval(face.Across.T0 - start.X, face.Across.T1 - start.X),
                new Interval(face.Up.T0 - start.Y, face.Up.T1 - start.Y));
    }

    private Seq<(WallFace Face, Vector2d Start)> Started(Vector2d lead) {
        int home = Home(Along);
        Vector2d start = new(Along - lead.X, Up - lead.Y);
        return (Faces.Map((face, index) => (Face: face, Start: new Vector2d(start.X + Shift(home, index), start.Y))) + Apart.Map(face => (Face: face, Start: start))).Strict();
    }

    // --- [LINES]

    internal Seq<(double At, bool Below)> Ledges
        => toSeq(Faces.Bind(face => face.Ledges).DistinctBy(ledge => (Rounded(ledge.At), ledge.Below)).OrderBy(static ledge => ledge.At)).Strict();

    internal Seq<WallEdge> Edges {
        get {
            Seq<(double At, bool Below)> ledges = Ledges;
            return toSeq((ledges.Map((ledge, index) => new WallEdge((ledge.Below, index) switch {
                (true, var at) when at == ledges.Count - 1 => "Top",
                (true, _) => "Sill",
                (false, 0) => "Foot",
                _ => "Head",
            }, 0, IsLevel: true, ledge.At, ledge.Below))
                + Faces.Map((face, index) => face.Piers.Bind(pier => {
                    (_, bool to, bool starts, _, string name) = Ends(index, pier);
                    return Seq(Conversions.Present(starts, new WallEdge(name, index, IsLevel: false, pier.T0, Ends: false)),
                        Conversions.Present(to || index == Faces.Count - 1, new WallEdge(to ? "Jamb" : "Right end", index, IsLevel: false, pier.T1, Ends: true))).Somes();
                })).Flatten()).DistinctBy(edge => (edge.Face, edge.IsLevel, edge.Ends, Rounded(edge.At)))).Strict();
        }
    }

    internal Seq<(double At, string Name)> Uprights(Option<LaidBond> bond) {
        (double brick, double joint) = bond.Map(static held => (held.Brick.Length, held.Joint.Beside)).IfNone((0d, 0d));
        Seq<WallEdge> met = toSeq(Met.Filter(static edge => !edge.IsLevel).OrderBy(static edge => edge.At)).Strict();
        return toSeq(((met is [var left, var right] ? Middles((left.At + right.At) / 2d, "Joint centered between the two edges", "Brick centered between the two edges") : [])
            + Faces.Map((face, index) => face.Piers.Bind(pier => {
                (bool from, bool to, bool starts, bool ends, string name) = Ends(index, pier);
                return Seq(Conversions.Present(starts, (At: pier.T0, Name: name)),
                    Conversions.Present(brick > 0d && pier.Length > brick && ends, (At: pier.T1 - brick, Name: to ? "Ends at the jamb" : index == Faces.Count - 1 ? "Ends at the right" : "Ends at the corner"))).Somes()
                    + (from && to ? Middles(pier.Mid, "Joint centered between openings", "Brick centered between openings") : []);
            }) + face.Openings.Bind(opening => Middles(opening.Mid, "Joint centered on an opening", "Brick centered on an opening"))).Flatten()).DistinctBy(line => (Rounded(line.At), line.Name))).Strict();

        Seq<(double At, string Name)> Middles(double middle, string jointed, string whole)
            => [(middle + joint / 2d, jointed), .. brick > 0d ? [(middle - brick / 2d, whole)] : Seq<(double At, string Name)>()];
    }

    internal Seq<WallFace> Beside(WallEdge edge) => edge.IsLevel ? Faces : [Faces[edge.Face]];

    internal Option<(double Joint, int Count)> Sill(LaidBond bond) => Ledges.Filter(static ledge => ledge.Below).Choose(ledge => Fitted(bond, ledge)).Head;

    internal Option<(double Joint, int Count)> Fitted(LaidBond bond, (double At, bool Below) ledge) {
        double rise = ledge.At - Up - (ledge.Below ? bond.Brick.Height : 0d);
        int count = (int)double.Round(rise / (bond.Brick.Height + bond.Joint.Above), MidpointRounding.ToEven);
        return count > 1 && rise > count * bond.Brick.Height ? Some((rise / count - bond.Brick.Height, count + (ledge.Below ? 1 : 0))) : None;
    }

    internal static Option<(Option<double> Under, double Over)> OffModule(double size, (double Part, double Joint, double Step) unit, (double Low, double High) give, double tolerance) {
        double count = (size + unit.Joint) / (unit.Part + unit.Joint);
        (double near, double under) = (unit.Step * double.Round(count / unit.Step, MidpointRounding.ToEven), unit.Step * double.Floor(count / unit.Step));
        return Conversions.Present(double.Abs(Sized(near) - size) > tolerance && !(near > 1d && (size - near * unit.Part) / (near - 1d) is var joint && joint >= give.Low && joint <= give.High),
            (Conversions.Present(under > 0d, Sized(under)), Sized(under + unit.Step)));

        double Sized(double parts) => parts * (unit.Part + unit.Joint) - unit.Joint;
    }

    private (bool From, bool To, bool Left, bool Right, string Name) Ends(int index, Interval pier) {
        Interval wall = Faces[index].Across;
        bool from = pier.T0 > wall.T0 + Tolerance;
        bool to = pier.T1 < wall.T1 - Tolerance;
        return (from, to, from || !Follows(index), to || !Follows(index + 1), from ? "Jamb" : index is 0 ? "Left end" : "Corner");
    }

    private double Rounded(double at) => double.Round(at / Tolerance, MidpointRounding.ToEven);

    // --- [CUTS]

    internal double PerUnit(MaterialFinish finish) => Quantities.From(1d, Units).Meters.ToDouble() / finish.Scale;

    internal LaidSurface Placed(MaterialFinish finish, LaidBond bond) {
        double meters = PerUnit(finish);
        return new LaidSurface(Started(bond.Lead).Choose(wall => LaidFace.Of(wall.Face, Transform.Diagonal(meters, meters, -meters)
            * Transform.Translation(-wall.Start.X, -wall.Start.Y, 0d) * Transform.PlaneToPlane(wall.Face.Frame, Plane.WorldXY), Transform.Identity)).Strict(), [], Left);
    }

    internal IO<LaidRun> Laid(MaterialFinish finish, LaidBond bond) => LaidRun.Read(finish, Placed(finish, bond));

    internal IO<Seq<LaidStart>> Starts(MaterialFinish finish, LaidBond bond, LaidRun current)
        => toSeq(Uprights(Some(bond)).DistinctBy(line => double.Round(Wrapped(line.At - bond.Lead.X + Shift(Home(line.At), 0), bond.Side) / double.Max(Tolerance, bond.Joint.Beside / 2d), MidpointRounding.ToEven))).Strict()
            .MapM(line => (line.At == Along ? IO.pure(current) : (this with { Along = line.At }).Laid(finish, bond))
                .Map(run => new LaidStart(line.Name, line.At, run.Narrowest, run.Bought, run.Cuts.Exists(run.IsShort))))
            .Map(static starts => toSeq(starts.OrderBy(static start => start.IsShort).ThenByDescending(static start => start.Narrowest)).Strict());
}
