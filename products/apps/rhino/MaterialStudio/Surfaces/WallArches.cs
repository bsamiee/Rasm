using System.Globalization;
using System.Numerics;
using System.Runtime.CompilerServices;
using MaterialStudio.Editing;
using Rasm.Editing.Fields;
using Rasm.Geometry;
using Rasm.Geometry.Curves;
using Rasm.Masonry;
using Rasm.Materials.Layouts;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Materials;
using Rasm.RhinoCommon.PlugIns.Notices;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Units;
using Rhino;
using Rhino.Collections;
using Rhino.DocObjects;

namespace MaterialStudio.Surfaces;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record LaidUnit(MasonryUnit Unit, int Ring, int Voussoir, int From, int To);

internal sealed record LaidLine(LayoutZone Zone, Seq<LaidUnit> Units, double Open = 0d) {
    private const double Fit = 1e-4;
    private const double Closed = 1e-9;
    private const double Leaning = 0.05;
    private const double Longer = 1.05;

    // --- [READING]

    internal static Seq<LaidLine> Of(MasonryOpening opening, double joint)
        => toSeq(opening.Units.GroupBy(static unit => (unit.Work, unit.Address.Layer, Side: unit.Kind.Is(UnitKind.Jamb) || (unit.Kind.Is(UnitKind.Mortar) && unit.Address.Course < 0) ? unit.Address.Place : 0)))
            .Choose(alike => (alike.Key.Side is 0 ? Ringing(toSeq(alike).Strict(), joint) : Standing(toSeq(alike).Strict(), alike.Key.Side, joint)).ToOption().Map(line => line with {
                Zone = line.Zone with {
                    Name = LayoutEntry.Of(string.Create(CultureInfo.InvariantCulture, $"arch {alike.Key.Work:x8} {alike.Key.Layer} {alike.Key.Side}")),
                    Limits = (opening.Ends.Left.Map(left => new LayoutLimit(-opening.Span / 2d - left, -Complex.One)).ToSeq()
                        + opening.Ends.Right.Map(right => new LayoutLimit(opening.Span / 2d + right, Complex.One)).ToSeq()).Strict(),
                },
            })).Strict();

    private static Fin<LaidLine> Ringing(Seq<MasonryUnit> units, double joint) {
        Seq<(int Course, Seq<MasonryUnit> Stones)> courses = toSeq(units.Filter(static unit => unit.IntradosSides > 0).GroupBy(static unit => unit.Address.Course).OrderBy(static row => row.Key))
            .Map(static row => (Course: row.Key, Stones: toSeq(row.OrderBy(static unit => unit.Address.Place)).Strict())).Strict();
        int end = units.Map(static unit => unit.Address.Course).Max(0) + 1;
        return courses.Head.ToFin(Fault.Of(RhinoReason.Missing, nameof(MasonryUnit))).Bind(first => {
            Seq<(int Course, Seq<MasonryUnit> Stones)> orders = courses.Tail.Fold(Seq(first), static (held, next) => IsBonded(held[^1].Stones, next.Stones) ? held : held.Add(next)).Strict();
            Seq<int> ends = orders.Tail.Map(static order => order.Course).Add(end).Strict();
            double open = first.Stones.Zip(first.Stones.Tail).Filter(static pair => pair.Second.Address.Place == pair.First.Address.Place + 1)
                .Map(static pair => Complex.Abs(pair.Second.Beds[0].Intrados - pair.First.Beds[1].Intrados)).DefaultIfEmpty().Min();
            return from soffit in Soffit(first.Stones)
                   from shown in soffit.Offset(-joint / 2d, ArcCorner.Extended) | Fin.Succ(soffit)
                   let aim = Aimed(shown, first.Stones)
                   let rings = orders.Zip(ends).Map((row, index) => Ring(soffit, units.Filter(unit => unit.Address.Course >= row.First.Course && unit.Address.Course < row.Second).Strict(),
                       row.First.Stones, (row.First.Course, row.Second), index, ((index is 0 ? joint : open) + (index == orders.Count - 1 ? joint : open)) / 2d)).Strict()
                   select new LaidLine(new LayoutZone(shown, rings.Map(static row => row.Ring).Strict()) {
                       Aim = aim.Map(static point => UnitsNet.Length.FromMeters(-point.Imaginary)),
                       AimAlong = aim.Map(static point => UnitsNet.Length.FromMeters(point.Real)),
                   },
                       rings.Map(static row => row.Units).Flatten().Strict(), open);
        });
    }

    private static bool IsBonded(Seq<MasonryUnit> first, Seq<MasonryUnit> next)
        => !first[0].Kind.Is(UnitKind.Mortar) && !next[0].Kind.Is(UnitKind.Mortar) && next.Zip(next.Tail).ForAll(static pair => pair.Second.Address.Place > pair.First.Address.Place + 1)
            && next.ForAll(stone => first.Exists(under => under.Address.Place == stone.Address.Place && stone.Lengths.Intrados < 2d * under.Lengths.Extrados))
            && first.Exists(under => !under.Kind.Is(UnitKind.Key) && !next.Exists(stone => stone.Address.Place == under.Address.Place));

    private static (LayoutRing Ring, Seq<LaidUnit> Units) Ring(ArcChain soffit, Seq<MasonryUnit> own, Seq<MasonryUnit> stones, (int From, int End) courses, int ring, double beside) {
        int places = stones[^1].Address.Place - stones[0].Address.Place + 1;
        (double from, double to) = (Along(stones[0].Beds[0].Intrados), Along(stones[^1].Beds[1].Intrados));
        int count = int.Max(places, to > from ? (int)double.Round(places / (to - from), MidpointRounding.ToEven) : places);
        int start = stones[0].Address.Place - int.Min(count - places, (int)double.Round(from * count, MidpointRounding.ToEven));
        Seq<(double Bend, double Thick)> whole = stones.Filter(stone => !stone.Kind.Is(UnitKind.Key) && own.Filter(unit => unit.Address.Place == stone.Address.Place).ForAll(IsWhole)).Choose(Measured).Strict();
        Seq<(double Bend, double Thick)> measured = whole.IsEmpty ? stones.Choose(Measured).Strict() : whole;
        ((double Bend, double Thick) crown, (double Bend, double Thick) foot) = (measured.MinBy(static row => row.Bend), measured.MaxBy(static row => row.Bend));
        double slope = foot.Bend - crown.Bend is > 0.25d and var apart ? (foot.Thick - crown.Thick) / apart : 0d;
        return (new LayoutRing {
            Crown = Some(UnitsNet.Length.FromMeters(crown.Thick - slope * crown.Bend + beside)), Springing = Some(UnitsNet.Length.FromMeters(crown.Thick + slope * (1d - crown.Bend) + beside)),
            Mortar = stones[0].Kind.Is(UnitKind.Mortar),
            Voussoirs = Some(count), Headers = Conversions.Present(courses.End - courses.From > 1, courses.End - courses.From),
        }, own.Map(unit => new LaidUnit(unit, ring, unit.Address.Place - start, unit.Address.Course - courses.From,
            own.Filter(other => other.Address.Place == unit.Address.Place && other.Address.Course > unit.Address.Course).Map(static other => other.Address.Course).Min(courses.End) - courses.From))
            .Filter(unit => unit.Voussoir >= 0 && unit.Voussoir < count).Strict());

        double Along(Complex at) => soffit.Closest(at).Map(static near => near.Along).IfNone(0d);

        Option<(double Bend, double Thick)> Measured(MasonryUnit stone) {
            double share = (double)(stone.Address.Place - start) / count;
            return from foot in stone.Beds.Head
                   from back in toSeq(own.Filter(unit => unit.Address.Place == stone.Address.Place).OrderByDescending(static unit => unit.Address.Course)).Head.Bind(static unit => unit.Beds.Head)
                   select (double.Abs(2d * share - 1d), (back.Extrados - foot.Intrados).Dot(Complex.ImaginaryOne * soffit.Locate(share).Tangent));
        }

        static bool IsWhole(MasonryUnit unit) {
            (double length, double height) = MasonryUnit.Of(unit.Kind, unit.Address, unit.Face, unit.Along).Size;
            return double.Abs(length - unit.Size.Length) <= Fit && double.Abs(height - unit.Size.Height) <= Fit;
        }
    }

    private static Fin<ArcChain> Soffit(Seq<MasonryUnit> stones) {
        return from whole in Chained(stones.Bind(static stone => stone.Face.Shell.Take(stone.IntradosSides + 1)).Strict())
               from smooth in Chained(ArcPolygon.Traced(at => whole.Locate(at).Point, [0d, 0.5d, 1d], Fit))
               select smooth;

        static Fin<ArcChain> Chained(Seq<ArcVertex> path)
            => ArcChain.Validated(path.Zip(path.Tail, static (from, to) => CircularArc.Between(from.Position, to.Position, from.Bulge)).Filter(static side => side.Length > Closed).Strict(), Fit);
    }

    private static Option<Complex> Aimed(ArcChain soffit, Seq<MasonryUnit> stones) {
        (Complex foot, Complex along) = (stones[0].Beds[0].Intrados, soffit.Locate(0d).Tangent);
        Complex bed = stones[0].Beds[0].Extrados - foot;
        Complex chord = soffit.End - soffit.Start;
        Complex aim = foot - bed * (foot.Real / bed.Real);
        Complex local = (aim - (soffit.Start + soffit.End) / 2d) * Complex.Abs(chord) / chord;
        return Conversions.Present(double.Abs(bed.Dot(along)) > Leaning * Complex.Abs(bed) && Complex.IsFinite(local) && local.Imaginary < 0d
            && stones.Bind(static stone => stone.Beds).ForAll(joint => IsToward(joint.Intrados - aim, joint.Extrados - joint.Intrados)), local);

        static bool IsToward(Complex ray, Complex bed) => double.Abs(bed.Cross(ray)) <= Leaning * Complex.Abs(bed) * Complex.Abs(ray);
    }

    private static Fin<LaidLine> Standing(Seq<MasonryUnit> blocks, int side, double joint) {
        Seq<MasonryUnit> rows = toSeq(blocks.OrderBy(block => -side * block.Address.Course)).Strict();
        Seq<Bounds> boxes = rows.Map(static block => block.Face.Bounds).Strict();
        double inner = side < 0 ? boxes.Map(static box => box.Max.X).Max(double.NegativeInfinity) + joint / 2d : boxes.Map(static box => box.Min.X).Min(double.PositiveInfinity) - joint / 2d;
        (double low, double high) = (boxes.Map(static box => box.Min.Y).Min(double.PositiveInfinity), boxes.Map(static box => box.Max.Y).Max(double.NegativeInfinity));
        (Complex from, Complex to) = side < 0 ? (new Complex(inner, low), new Complex(inner, high)) : (new Complex(inner, high), new Complex(inner, low));
        return ArcChain.Validated([CircularArc.Between(from, to)], Fit).Map(face => new LaidLine(new LayoutZone(face, new LayoutRing {
            Crown = Some(UnitsNet.Length.FromMeters(boxes.Map(static box => box.Size.X).Max(0d) + joint)), Voussoirs = Some(rows.Count), Mortar = rows[0].Kind.Is(UnitKind.Mortar),
        }), rows.Map(static (block, row) => new LaidUnit(block, 0, row, 0, 1)).Strict()));
    }

    // --- [CELLS]

    private (Complex Middle, Complex Outward, double Across, double Through) Cell(LaidUnit unit) {
        LayoutRing own = Zone.Rings[unit.Ring];
        (double count, double headers) = (own.Voussoirs.IfNone(1), own.Headers.IfNone(1));
        double share = (unit.Voussoir + 0.5d) / count;
        double below = Zone.Rings.Take(unit.Ring).Sum(ring => Thick(ring, share));
        (double low, double high) = (below + unit.From / headers * Thick(own, share), below + unit.To / headers * Thick(own, share));
        (Complex from, Complex to, Complex back, Complex step) = (Raised(unit.Voussoir / count, low).Place, Raised((unit.Voussoir + 1d) / count, low).Place, Raised(share, high).Place, Raised(share, high).Step);
        Complex outward = step / Complex.Abs(step);
        return ((from + to) / 4d + back / 2d, outward, double.Abs(outward.Cross(Raised((unit.Voussoir + 1d) / count, (low + high) / 2d).Place - Raised(unit.Voussoir / count, (low + high) / 2d).Place)), (high - low) * Complex.Abs(step));

        (Complex Place, Complex Step) Raised(double at, double height) {
            (Complex point, Complex tangent, _) = Zone.Soffit.Locate(at);
            (Complex normal, Complex chord) = (Complex.ImaginaryOne * tangent, Zone.Soffit.End - Zone.Soffit.Start);
            Complex way = Zone.Aim.Match(
                Some: depth => point - (Zone.Soffit.Start + Zone.Soffit.End) / 2d + new Complex(-Zone.AimAlong.Map(static shift => shift.Meters.ToDouble()).IfNone(0d), depth.Meters.ToDouble()) * chord / Complex.Abs(chord),
                None: () => normal);
            Complex up = way / way.Dot(normal);
            return (point + height * up, up);
        }

        static double Thick(LayoutRing ring, double at) {
            double crown = ring.Crown.Map(static thick => thick.Meters.ToDouble()).IfNone(0d);
            return double.Lerp(crown, ring.Springing.Map(static thick => thick.Meters.ToDouble()).IfNone(crown), double.Abs(2d * at - 1d));
        }
    }

    internal Option<WallSetting> Around(Placed<MasonryOpening> opening, MasonryUnit stone, MasonryUnit shape, double joint)
        => Units.Find(unit => ReferenceEquals(unit.Unit, stone)).Map(unit => {
            LayoutRing own = Zone.Rings[unit.Ring];
            (int headers, int seen) = (own.Headers.IfNone(1), Vector3d.CrossProduct(opening.X, opening.Y) * opening.Z > 0d ? own.Voussoirs.IfNone(1) - 1 - unit.Voussoir : unit.Voussoir);
            bool alone = (unit.From is not 0 && int.IsOddInteger(unit.From - seen)) || unit.To != int.Min(unit.From + (unit.From is 0 && int.IsOddInteger(seen) ? 1 : 2), headers);
            LaidUnit held = alone ? unit with { From = 0, To = 1 } : unit;
            LaidLine line = alone ? Ringed(static ring => ring with { Headers = None }) : this;
            (_, Complex direction, double across, double through) = line.Cell(held);
            (double front, double back) = stone.Through(opening.Value.Depth);
            double wide = double.Max(across, shape.Face.Area / shape.Size.Length + Open);
            Placed<LayoutZone> face = Laid(through * Longer < shape.Size.Length ? shape.Size.Length + joint : through);
            Vector3d upward = face.X * direction.Real + face.Y * direction.Imaginary;
            return new WallSetting(face) {
                Stone = Some(new WallStone(new Rhino.Geometry.Plane(At(shape.Middle), upward, Vector3d.CrossProduct(opening.Z, upward)), wide * opening.X.Length, Laid(double.Max(shape.Size.Length, back - front) + joint))),
            };

            LaidLine Ringed(Func<LayoutRing, LayoutRing> change)
                => this with { Zone = Zone with { Rings = Zone.Rings.Map((ring, index) => index == unit.Ring ? change(ring) : ring).Strict() } };

            Placed<LayoutZone> Laid(double length) {
                LaidLine laid = Ringed(ring => ring with {
                    Headers = alone ? None : ring.Headers,
                    Crown = ring.Crown.Map(thick => thick * (length / through)),
                    Springing = ring.Springing.Map(thick => thick * (length / through)),
                });
                (Complex middle, Complex outward, _, _) = laid.Cell(held);
                Complex turn = wide / across * (shape.Along.Dot(outward) < 0d ? -shape.Along : shape.Along) / outward;
                return new(At(shape.Middle - turn * middle), Way(turn), Way(Complex.ImaginaryOne * turn), opening.Z, laid.Zone);
            }

            Point3d At(Complex place) => opening.Origin + Way(place);

            Vector3d Way(Complex way) => way.Real * opening.X + way.Imaginary * opening.Y;
        });

    internal Seq<ArcPolygon> Region(ArcPolygon outline) {
        Seq<ArcVertex> soffit = Zone.Soffit.Vertices;
        double floor = double.Min(outline.Bounds.Min.Y, soffit.Map(static corner => corner.Position.Imaginary).Min(double.PositiveInfinity)) - Zone.Soffit.Length;
        return outline.Difference(new ArcPolygon((soffit + Seq(new ArcVertex(new Complex(soffit[^1].Position.Real, floor)), new ArcVertex(new Complex(soffit[0].Position.Real, floor)))).Strict()), Fit);
    }
}

internal sealed record LaidStone(RhinoObject Wall, Placed<MasonryOpening> Opening, MasonryUnit Unit, Seq<Placed<MasonryOpening>> Beside, Func<double, Seq<LaidLine>> Lines) {
    private const double Joined = 1.25;
    private const double Slack = 1e-6;

    internal Option<WallSetting> Setting(RhinoObject found, double joint)
        => (Unit.Kind.Is(UnitKind.Mortar) ? Lip(joint) : Lines(joint).Choose(line => line.Around(Opening, Unit, Shape(found.Geometry), joint)).Head).Map(setting => setting with {
            Wall = Some<PlacedObject>(Wall),
            Set = Some(Unit.Work),
            Sides = found.Geometry is Brep solid ? Seen(solid) : [],
        });

    private Option<WallSetting> Lip(double joint) {
        Bounds box = Unit.Face.Bounds;
        double side = double.Max(double.Max(box.Size.X, box.Size.Y), Unit.Depth.IfNone(Opening.Value.Depth)) + joint;
        Point3d middle = Opening.Origin + box.Center.X * Opening.X + box.Center.Y * Opening.Y;
        return ArcChain.Validated([CircularArc.Between(new Complex(-side, -side), new Complex(side, -side))], Slack).ToOption().Map(line => {
            LayoutZone zone = new(line, new LayoutRing { Mortar = true, Crown = Some(UnitsNet.Length.FromMeters(2d * side)), Voussoirs = Some(1) });
            Placed<LayoutZone> face = new(middle, Opening.X, Opening.Y, Opening.Z, zone);
            return new WallSetting(face) {
                Stone = Some(new WallStone(new Rhino.Geometry.Plane(middle, Opening.X, Vector3d.CrossProduct(Opening.Z, Opening.X)), side * Opening.X.Length, face)),
            };
        });
    }

    private Rhino.Geometry.Plane Front => new(Opening.Origin, Opening.X, Opening.Y);

    private MasonryUnit Shape(GeometryBase solid) {
        double meters = 1d / Opening.X.Length;
        BoundingBox box = solid.GetBoundingBox(Front);
        return box.IsValid && Opening.Value.Back.IsNone && meters * (box.Max.X - box.Min.X) > Joined * Unit.Face.Bounds.Size.X
            ? MasonryUnit.Of(Unit.Kind, Unit.Address, ArcPolygon.Rectangle(meters * box.Min.X, meters * box.Min.Y, meters * box.Max.X, meters * box.Max.Y), Complex.ImaginaryOne) with { Depth = Unit.Depth }
            : Unit;
    }

    private Seq<ComponentIndex> Seen(Brep solid) {
        (Rhino.Geometry.Plane front, double reach) = (Front, Unit.Size.Height / 2d * Opening.X.Length);
        (double start, double end) = Unit.Through(Opening.Value.Depth);
        BoundingBox wall = Wall.Geometry.GetBoundingBox(front);
        Point3d middle = Opening.ToModel * new Point3d(Unit.Middle.Real, Unit.Middle.Imaginary, 0d);
        Seq<(MasonryOpening Opening, Transform Into, Seq<MasonryUnit> Units)> near = Beside.Choose(other => other.ToModel.TryGetInverse(out Transform into)
            ? Some((other.Value, into, other.Value.Units.Filter(unit => !ReferenceEquals(unit, Unit) && Covers(unit, other.Value) && Complex.Abs(unit.Middle - On(into, middle)) < unit.Size.Length + unit.Size.Height + Unit.Size.Length + Unit.Size.Height).Strict()))
            : None).Strict();
        return toSeq(solid.Faces).Filter(face => !Seq(1d / 6d, 0.5d, 5d / 6d).ForAll(share => IsCovered(face, share))).Map(static face => face.ComponentIndex()).Strict();

        bool IsCovered(BrepFace face, double share) {
            (double u, double v) = (face.Domain(0).ParameterAt(share), face.Domain(1).ParameterAt(share));
            Point3d at = face.PointAt(u, v) + (face.OrientationIsReversed ? -reach : reach) * face.NormalAt(u, v);
            return near.Exists(row => row.Units.Exists(unit => unit.Face.Contains(On(row.Into, at)))) || (start >= -Slack && near.ForAll(row => !row.Opening.Outline.Contains(On(row.Into, at)))
                && front.RemapToPlaneSpace(at, out Point3d inside) && inside.X > wall.Min.X && inside.X < wall.Max.X && inside.Y > wall.Min.Y && inside.Y < wall.Max.Y);
        }

        bool Covers(MasonryUnit unit, MasonryOpening opening) {
            (double from, double to) = unit.Through(opening.Depth);
            return from <= start + Slack && to >= end - Slack;
        }

        static Complex On(Transform into, Point3d at) {
            Point3d local = into * at;
            return new(local.X, local.Y);
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class WallArches {
    private static readonly DictionaryCodec<Seq<Placed<MasonryOpening>>> s_openings = DictionaryCodec.Placed<MasonryOpening>(nameof(MasonryOpening), version: 1);

    private static readonly ConditionalWeakTable<RhinoObject, Lazy<int>> s_ringed = [];

    internal static Fin<Seq<Placed<MasonryOpening>>> Openings(RhinoObject wall) => s_openings.Read(wall).Map(static held => held.IfNone([]));

    private static double Joint(MaterialFinish finish) => UnitLayout.Of(finish.Design).Last.Map(static layout => layout.Numbers.Beside).IfNone(0d) * finish.Scale;

    // --- [LAYOUTS]

    internal static LayoutWall Wall(MaterialFinish finish, Seq<LaidFace> faces) {
        double joint = Joint(finish);
        Seq<(Placed<MasonryOpening> Opening, Seq<LaidLine> Lines)> arches = faces.Bind(static face => face.Openings)
            .Map(opening => (Opening: opening, Lines: LaidLine.Of(opening.Value, joint).Filter(IsFront).Strict())).Filter(static row => !row.Lines.IsEmpty).Strict();
        return new LayoutWall {
            Outlines = (faces.Map(static face => face.Outline) + arches.Bind(static row => row.Lines.Filter(static line => line.Units.Exists(static unit => unit.Unit.IntradosSides > 0)).Take(1)
                .Bind(line => line.Region(row.Opening.Value.Outline)).Map(region => region.Placed(Flat((Vector3d)row.Opening.Origin), Flat(row.Opening.X))))).Strict(),
            Zones = toSeq(arches.Bind(static row => row.Lines.Choose(line => line.Zone.Placed(Flat((Vector3d)row.Opening.Origin), Flat(row.Opening.X), Flat(row.Opening.Y)).ToOption()))
                .DistinctBy(static zone => zone.Name)).Strict(),
        };

        static Complex Flat(Vector3d at) => new(at.X, at.Y);
    }

    private static bool IsFront(LaidLine line) => line.Units.ForAll(static unit => unit.Unit.Address.Layer is 0);

    // --- [STONES]

    internal static FrozenDictionary<Guid, LaidStone> Stones(RhinoDoc doc) {
        Seq<RhinoObject> solids = Conversions.Rows(doc.Objects.GetObjectList(new ObjectEnumeratorSettings {
            HiddenObjects = true, LockedObjects = true, ReferenceObjects = false, ObjectTypeFilter = ObjectType.Brep | ObjectType.Extrusion,
        })).Strict();
        ILookup<UnitAddress, (Guid Id, BoundingBox Box)> loose = solids.Choose(static found => Addressed(found).Map(address => (Address: address, found.Id, Box: found.Geometry.GetBoundingBox(accurate: false))))
            .ToLookup(static row => row.Address, static row => (row.Id, row.Box));
        return (loose.Count is 0 ? [] : solids).Bind(wall => Stood(wall, Openings(wall).IfFail([]))).DistinctBy(static row => row.Id).ToFrozenDictionary(static row => row.Id, static row => row.Stone);

        Seq<(Guid Id, LaidStone Stone)> Stood(RhinoObject wall, Seq<Placed<MasonryOpening>> openings)
            => openings.Filter(static opening => !opening.Value.Units.IsEmpty).Bind(opening => {
                Func<double, Seq<LaidLine>> lines = memoUnsafe((double joint) => LaidLine.Of(opening.Value, joint));
                return opening.Value.Units.Choose(unit => {
                    (double front, double back) = unit.Through(opening.Value.Depth);
                    Point3d at = opening.ToModel * new Point3d(unit.Face.Bounds.Center.X, unit.Face.Bounds.Center.Y, (front + back) / 2d);
                    return toSeq(loose[unit.Address].Where(row => row.Box.Contains(at)).OrderBy(row => row.Box.Center.DistanceToSquared(at))).Head
                        .Map(row => (row.Id, Stone: new LaidStone(wall, opening, unit, openings, lines)));
                });
            }).Strict();

        static Option<UnitAddress> Addressed(RhinoObject found)
            => from stone in found.Attributes.AttachedDictionary.Find<ArchivableDictionary>("Stone").ToOption().Bind(identity)
               from place in stone.Find<int>(nameof(UnitAddress.Place)).ToOption().Bind(identity)
               from course in stone.Find<int>(nameof(UnitAddress.Course)).ToOption().Bind(identity)
               from layer in stone.Find<int>(nameof(UnitAddress.Layer)).ToOption().Bind(identity)
               select new UnitAddress(place, course, layer);
    }

    internal static Func<PlacedObject, MaterialFinish, IO<WallSetting>> Settings(RhinoDoc doc) {
        Lazy<FrozenDictionary<Guid, LaidStone>> stones = new(() => Stones(doc));
        return (placed, finish) => IO.lift(() => {
            double joint = Joint(finish);
            return placed.Within.IsEmpty && stones.Value.TryGetValue(placed.Object.Id, out LaidStone? stone)
                ? stone.Setting(placed.Object, joint).IfNone(static () => new WallSetting())
                : Openings(placed.Object).Map(rows => new WallSetting(rows.Bind(row => LaidLine.Of(row.Value, joint).Filter(IsFront).Map(line => new Placed<LayoutZone>(row.Origin, row.X, row.Y, row.Z, line.Zone))
                    .Bind(zone => Seq(zone, zone with { Origin = zone.Origin + row.Value.Depth * zone.Z }))).Strict()));
        }).OnMainThread;
    }

    // --- [ROWS]

    private static int Count(StudioState state)
        => state.Laid.Filter(static wall => wall.Placed.Within.IsEmpty).Sum(static wall => s_ringed.GetValue(wall.Placed.Object, static held => new(() => Openings(held).Map(static rows => rows.Count(static row => !row.Value.Units.IsEmpty)).IfFail(0))).Value);

    internal static Group<StudioState> Rows { get; } = new(
        StudioTools.Note("Rings", static state => Some(LocalText.Write(
            "{count, plural, one {One arch has} other {{count, number} arches have}} a ring of its own in these walls.", ("count", Count(state))))),
        Row.Run<StudioState>("Lay the Arches With the Wall", static state => (
            from finish in IO.lift(state.Finish.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialFinish))))
            from stones in IO.lift(() => Stones(state.Document)).OnMainThread
            let walls = toHashSet(state.Laid.Map(static wall => wall.Placed.Object.Id))
            let ring = toSeq(stones).Filter(row => walls.Contains(row.Value.Wall.Id)).Strict()
            from first in IO.lift(ring.Head.ToFin(Fault.Of(RhinoReason.Missing, nameof(MasonryOpening))))
            let rows = ring.Map(static row => SurfaceTarget.Whole(row.Key)).Strict()
            let front = first.Value.Opening
            from forming in Building.Forming(state.Document)
            from laid in Commits.Commit(state.Document, "Lay the Arches With the Wall",
                state.Assign(state.Shown, new MaterialTarget.Surfaces(rows), Conversions.Present<MaterialPlacement>(finish.IsMapped, new UnfoldedPlacement {
                    Frame = new Rhino.Geometry.Plane(front.Origin, front.X, front.Y), Width = Some(finish.Width / Quantities.Exact(finish.MappedScale)), Channel = Some(finish.MappingChannel),
                })) >> new MaterialTarget.Surfaces(state.Targets + rows).Reached(state.Document).Bind(reached => forming.Assign(state.Document, reached)).Map(static _ => unit))
            from told in Notice.Tell(LocalText.Write("{count, plural, one {One stone is} other {{count, number} stones are}} laid as bricks of the wall.", ("count", rows.Count)))
            select unit).Bracket()) with {
            Shown = static state => DesignMaterial.Forming.IsSucc && state.Finish.Exists(static finish => !UnitLayout.Of(finish.Design).IsEmpty),
            Help = "Gives the stones and jambs of every arch in the selected walls the material of the wall, each as one brick of its bond. A lip behind a rough ring takes the mortar of the wall. They share its mix, its age and its repairs, and count with its bricks. Arches keeps their shape.",
        }) {
        Name = "Arches",
        Shown = static state => Count(state) > 0,
    };
}
