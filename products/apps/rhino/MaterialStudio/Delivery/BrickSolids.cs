using System.Numerics;
using MaterialStudio.Editing;
using MaterialStudio.Surfaces;
using Rasm.Editing.Fields;
using Rasm.Geometry;
using Rasm.Geometry.Curves;
using Rasm.Masonry;
using Rasm.Materials;
using Rasm.Materials.Designs;
using Rasm.Materials.Layouts;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.RhinoCommon.Materials;
using Rasm.RhinoCommon.Modeling.Booleans;
using Rasm.RhinoCommon.Modeling.Solids;
using Rasm.RhinoCommon.PlugIns.Notices;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Units;
using Rasm.Traversals;
using Rhino.DocObjects;
using Wacton.Unicolour;

namespace MaterialStudio.Delivery;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class BrickSolids {
    private const double Sliver = 0.02;
    private const double Clear = 0.25;
    private const int Through = 4096;

    private static readonly WallGeometry s_bricks = new("Bricks", "brick-of");

    internal static Group<StudioState> Rows { get; } = new(
        Row.Of(static (StudioState state) => state.Bench.CutsAlone) with {
            Name = "Cut bricks alone",
            Help = "Models the bricks a saw has to cut, at an arch, an opening or the end of a wall. Off models every brick of the wall.",
        },
        Row.Run<StudioState>("Model the Bricks", static state => state.Finish.ToFin(Fault.Of(RhinoReason.Missing, nameof(MaterialFinish))).Map(finish => Model(state, finish))) with {
            Shown = static state => !state.Laid.IsEmpty,
            Help = "Closed solids on the layer Bricks, as deep as each brick reaches in, with a joint left open around them and around the ring of an arch. Modeling again replaces them. A solid wall takes as many leaves as its thickness holds. Pick a face to start the bond there.",
        }) {
        Name = "Bricks as solids",
        Shown = static state => state.Finish.Exists(static finish => !UnitLayout.Of(finish.Design).IsEmpty),
    };

    private static IO<Unit> Model(StudioState state, MaterialFinish finish)
        => (from walls in state.Laid.MapM(held => Read(state, finish, held.Placed))
            let colors = Blend.Colors(state, finish.Design)
            from made in walls.MapM(wall => Scopes.Acquired(Scopes.Transfer(wall.Bricks.Map(brick => brick.Solid(state.Units.Tolerances)).Strict()).OffMainThread)
                .Map(solids => (wall.Wall, Parts: solids.Zip(wall.Bricks, (solid, brick) => (Shape: (GeometryBase)solid, Drawn: Some(Drawn(brick.Piece, colors)))).Strict())))
            from written in Commits.Commit(state.Document, "Model the Bricks", s_bricks.Replace(state.Document, walls.Map(static wall => wall.Wall), made))
            from told in Notice.Tell(LocalText.Write(
                "{count, plural, =0 {There is no brick to model on these walls.} one {{count, number} brick is on the layer Bricks. Hide the wall to see it alone.} other {{count, number} bricks are on the layer Bricks. Hide the walls to see them alone.}}", ("count", written))
                + LaidSurface.Told(walls.Sum(static wall => wall.Left), "bricks are modeled on flat faces alone"))
            select unit).Bracket();

    // --- [READING]

    private static IO<(string Wall, Seq<(MaterialPiece Piece, Func<Conditions, IO<Brep>> Solid)> Bricks, int Left)> Read(StudioState state, MaterialFinish finish, PlacedObject placed)
        => from openings in IO.lift(() => WallArches.Openings(placed.Object)).OnMainThread
           let chosen = state.Selected.Map(static row => row.Target).Filter(target => target.Face.IsSet && placed.Path == Seq(target.Object)).Map(static target => target.Face).Strict()
           from surface in Placement.Surface(state, finish, [new ReachedSurface(placed, chosen)])
           let lined = surface.Faces.Map(face => (Face: face, Openings: openings.Filter(opening => double.Abs(face.Face.Frame.DistanceTo(opening.Origin)) <= face.Face.Tolerance && opening.Z * face.Face.Frame.ZAxis < 0d).Strict())).Strict()
           let modeled = (chosen.IsEmpty, lined.Filter(static row => !row.Openings.IsEmpty).Strict()) switch {
               (false, _) => lined,
               (true, { IsEmpty: false } arched) => arched,
               (true, _) => toSeq(lined.OrderByDescending(static row => row.Face.Outline.Area)).Take(1),
           }
           from backs in IO.lift(() => placed.Object.IsSolid).OnMainThread.Bind(solid => solid
               ? WallFace.Read(placed.Object, SurfaceTarget.Whole(placed.Object.Id), state.Units.Tolerances.Absolute)
                   .Map(static rows => rows.Choose(static row => row.Flat).Strict()).Bracket().OnMainThread
               : IO.pure(Seq<WallFace>()))
           let fronts = modeled.Filter(row => !modeled.TakeWhile(other => !ReferenceEquals(row.Face, other.Face))
               .Exists(other => Opposite(other.Face.Face, row.Face.Face))).Strict()
           from bricks in fronts.MapM(row => Laid(finish, row.Face, placed.Placement, row.Openings, state.Bench.Delivery.Units,
               backs.Filter(back => Opposite(row.Face.Face, back)).Map(back => -row.Face.Face.Frame.DistanceTo(back.Frame.Origin)
                   * (placed.Placement * row.Face.Face.Frame.ZAxis).Length / row.Face.PerMeter).Min(double.PositiveInfinity))).OffMainThread
           select (string.Join('/', placed.Path), bricks.Flatten().Filter(brick => !state.Bench.CutsAlone || brick.Piece.IsCut).Strict(), surface.Left);

    private static bool Opposite(WallFace front, WallFace back) {
        Point3d center = front.Frame.PointAt(front.Across.Mid, front.Up.Mid);
        return front.Frame.ZAxis.IsParallelTo(back.Frame.ZAxis) is -1 && front.Frame.DistanceTo(back.Frame.Origin) < -front.Tolerance
            && back.Frame.RemapToPlaneSpace(center, out Point3d at) && back.Across.IncludesParameter(at.X) && back.Up.IncludesParameter(at.Y);
    }

    private static IO<Seq<(MaterialPiece Piece, Func<Conditions, IO<Brep>> Solid)>> Laid(MaterialFinish finish, LaidFace laid, Transform placement, Seq<Placed<MasonryOpening>> openings, MaterialUnitState units, double thickness) {
        UnitLayout layout = UnitLayout.Of(finish.Design)[^1];
        (double length, double height, double joint, _) = layout.Numbers;
        double breadth = layout.Units.Read(finish.Design).Map(static row => (double)row.breadth).Filter(static side => side > 0d).IfNone((length - joint) / 2d);
        bool divided = double.IsFinite(thickness) && layout.Units.Control(static (ref material_units row) => ref row.bond)
            .Rows(static (ref material_bond bond) => ref bond.divisions).In<material_division>(finish.Design).Exists(static entry => entry.Row.axis == material_axis.through);
        Option<uint> header = MaterialPresets.material_unit_kind_header.Read(static (ref material_unit_kind kind) => ref kind.name);
        Seq<ArcPolygon> regions = openings.Map(opening => Lining(laid.Onto * placement * opening.ToModel, opening.Value.Outline).Inflated(joint))
            .Fold(Seq(laid.Outline), (held, ring) => held.Bind(region => region.Difference(ring, laid.Slack)).Strict());
        Rhino.Geometry.Plane frame = new(laid.Standing * Point3d.Origin, laid.Standing * Vector3d.XAxis, laid.Standing * Vector3d.YAxis);
        double outward = double.Sign(frame.ZAxis * (placement * laid.Face.Frame.ZAxis)) * laid.PerMeter;
        FrozenDictionary<uint, Seq<ArcVertex>> sections = layout.Sections;
        return regions.MapM(Leaves).Map(read => read.Bind(parts => parts
            .Filter(static piece => piece.Outline.Area > Sliver * piece.Size.Length * piece.Size.Height)
            .Map(piece => (piece, piece.Kind.Bind(kind => Optional(sections.GetValueOrDefault(kind.Number))).Filter(static section => !section.IsEmpty)
                .Match(Some: section => Molded(piece, section, Upward(piece, parts)), None: () => Plain(piece, piece.Projection))))).Strict());

        IO<Seq<MaterialPiece>> Leaves(ArcPolygon region) {
            LayoutWall wall = new() { Outlines = [region], High = divided ? new Vector3(0f, 0f, (float)thickness) : Vector3.Zero };
            Bounds box = region.Bounds;
            int slices = divided ? (int)double.Ceiling(thickness / double.Min(height, breadth)) : 1;
            Seq<LayoutFace> faces = divided ? toSeq(Range(0, slices)).Map(index => {
                float at = (float)(thickness * index / slices);
                return new LayoutFace(new Vector3((float)box.Min.X, (float)box.Min.Y, at), new Vector3((float)box.Max.X, (float)box.Max.Y, at));
            }).Strict() : [];
            return MaterialPieces.Of(finish.Design, LaidSurface.Request(finish, laid.Own, wall) with { State = units, Faces = faces })
                .Map(read => toSeq(read.Pieces.DistinctBy(static piece => (piece.Place, piece.Element, piece.Part))).Bind(ThroughWall).Strict());
        }

        Seq<MaterialPiece> ThroughWall(MaterialPiece piece) {
            double depth = Inward(piece);
            double pitch = depth + joint;
            int count = divided || !double.IsFinite(thickness) || piece.Place.Leaf < 0 ? 1 : int.Max(1, (int)double.Ceiling((thickness - laid.Slack) / pitch));
            return toSeq(Range(0, count)).Map(index => piece with {
                Place = piece.Place with { Leaf = piece.Place.Leaf + index },
                Inset = piece.Inset + index * pitch,
                Depth = double.Min(depth, thickness - piece.Inset - index * pitch),
            }).Filter(part => part.Depth > laid.Slack).Strict();
        }

        Func<Conditions, IO<Brep>> Plain(MaterialPiece piece, double front) {
            double depth = piece.Depth;
            OutlineSolid solid = new(frame, new Interval(outward * (piece.Projection - piece.Inset - depth), outward * (front - piece.Inset))) {
                Scale = laid.PerMeter,
                Drafted = piece.Splay is (0d, 0d, 0d, 0d) ? None : Some<Func<ArcPolygon, double, ArcPolygon>>(Draft),
            };
            return conditions => solid.Run(conditions, piece.Outline);

            ArcPolygon Draft(ArcPolygon outline, double distance) {
                double share = (piece.Projection - piece.Inset - distance / outward) / (piece.Size.Depth is > 0d and < double.PositiveInfinity ? piece.Size.Depth : depth);
                (double left, double right, double foot, double head) = piece.Splay;
                return new(Moved(outline.Shell), outline.Holes.Map(Moved));

                Seq<ArcVertex> Moved(Seq<ArcVertex> ring) => ring.Map(vertex => {
                    Complex local = (vertex.Position - piece.Middle) / piece.Along;
                    Complex shift = new(double.Lerp(-left, right, local.Real / piece.Size.Length + 0.5d),
                        double.Lerp(-foot, head, local.Imaginary / piece.Size.Height + 0.5d));
                    return vertex with { Position = vertex.Position + share * piece.Along * shift };
                }).Strict();
            }
        }

        Func<Conditions, IO<Brep>> Molded(MaterialPiece piece, Seq<ArcVertex> section, (Complex Middle, Complex Way, double Tall) up) {
            double most = section.Map(static corner => corner.Position.Imaginary).Max(0d) + Clear;
            Vector3d outside = double.Sign(outward) * frame.ZAxis;
            Rhino.Geometry.Plane across = new(laid.Standing * new Point3d(up.Middle.Real, up.Middle.Imaginary, 0d) + double.Abs(outward) * (piece.Projection - piece.Inset) * outside,
                laid.Standing * new Vector3d(up.Way.Real, up.Way.Imaginary, 0d), outside);
            double beyond = laid.PerMeter * (Complex.Abs(piece.Middle - up.Middle) + piece.Size.Length + piece.Size.Height);
            ArcPolygon above = new((section + Seq(new ArcVertex(new Complex(section[^1].Position.Real, most + Clear)), new ArcVertex(new Complex(section[0].Position.Real, most + Clear)))).Strict());
            return conditions => Scopes.Acquired(Plain(piece, piece.Projection + most * up.Tall)(conditions))
                .Bind(block => new PartwiseDifference(_ => Scopes.Transfer(Seq(new OutlineSolid(across, new Interval(-beyond, beyond)) { Scale = laid.PerMeter * up.Tall }.Run(conditions, above)))).Run(conditions, block)).Bracket();
        }

        (Complex Middle, Complex Way, double Tall) Upward(MaterialPiece piece, Seq<MaterialPiece> all) {
            return piece.Place.Leaf < 0 ? Outward() : (piece.Middle, Complex.ImaginaryOne, piece.Extent.Imaginary);

            (Complex Middle, Complex Way, double Tall) Outward() {
                Seq<MaterialPiece> ring = all.Filter(other => other.Place.Leaf < 0 && other.Place.Zone == piece.Place.Zone && other.Place.Course % Through == piece.Place.Course % Through).Strict();
                bool upright = toSeq(ring.Filter(other => int.Abs(other.Place.Along - piece.Place.Along) is 2).Map(other => other.Middle - piece.Middle).OrderBy(Complex.Abs)).Head
                    .ForAll(beside => double.Abs(beside.Dot(piece.Along)) <= double.Abs(beside.Cross(piece.Along)));
                Complex way = upright ? piece.Along : piece.Along / Complex.ImaginaryOne;
                Seq<(double Middle, double Half)> bricks = ring.Filter(other => other.Place.Along == piece.Place.Along)
                    .Map(other => (Middle: other.Middle.Dot(way), Half: (upright ? other.Size.Length : other.Size.Height) / 2d)).Strict();
                (double low, double high) = (bricks.Map(static brick => brick.Middle - brick.Half).Min(double.PositiveInfinity), bricks.Map(static brick => brick.Middle + brick.Half).Max(double.NegativeInfinity));
                return (piece.Middle + ((low + high) / 2d - piece.Middle.Dot(way)) * way, way, high - low + joint);
            }
        }

        static ArcPolygon Lining(Transform onto, ArcPolygon outline) {
            (Point3d middle, Vector3d along) = (onto * Point3d.Origin, onto * Vector3d.XAxis);
            return outline.Placed(new Complex(middle.X, middle.Y), new Complex(along.X, along.Y));
        }

        double Inward(MaterialPiece piece) => Seq(piece.Depth, piece.Size.Depth).Find(static depth => depth is > 0d and < double.PositiveInfinity)
            .IfNone(() => header.IsSome && piece.Kind.Map(static kind => kind.Number) == header ? length : breadth);
    }

    private static Action<ObjectAttributes> Drawn(MaterialPiece piece, Func<string, Option<Unicolour>> colors) {
        Option<string> lot = piece.Lot.Bind(static held => held.Name);
        Option<System.Drawing.Color> color = lot.Bind(colors).Map(RhinoTheme.ToColor);
        return attributes => {
            attributes.Name = Conversions.Unset(piece.Kind.Bind(static kind => kind.Name) || lot);
            _ = color.Iter(held => (attributes.ColorSource, attributes.ObjectColor) = (ObjectColorSource.ColorFromObject, held));
        };
    }
}
