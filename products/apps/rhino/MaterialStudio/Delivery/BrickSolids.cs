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
            Help = "Closed solids on the layer Bricks, as deep as each brick reaches in, with a joint left open around them and around the ring of an arch. Modeling again replaces them. Select one face to model that side of a wall.",
        }) {
        Name = "Bricks as solids",
        Shown = static state => state.Finish.Exists(static finish => !UnitLayout.Of(finish.Design).IsEmpty),
    };

    private static IO<Unit> Model(StudioState state, MaterialFinish finish)
        => (from walls in state.Laid.MapM(held => Read(state, finish, held.Placed))
            from made in walls.MapM(wall => Scopes.Acquired(Scopes.Transfer(wall.Bricks.Map(brick => brick.Solid(state.Units.Tolerances)).Strict()).OffMainThread)
                .Map(solids => (wall.Wall, Parts: solids.Zip(wall.Bricks, (solid, brick) => (Shape: (GeometryBase)solid, Drawn: Some(Drawn(state, finish.Design, brick.Piece)))).Strict())))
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
           from bricks in modeled.MapM(row => Laid(finish, row.Face, placed.Placement, row.Openings, state.Bench.Delivery.Units)).OffMainThread
           select (string.Join('/', placed.Path), bricks.Flatten().Filter(brick => !state.Bench.CutsAlone || brick.Piece.IsCut).Strict(), surface.Left);

    private static IO<Seq<(MaterialPiece Piece, Func<Conditions, IO<Brep>> Solid)>> Laid(MaterialFinish finish, LaidFace laid, Transform placement, Seq<Placed<MasonryOpening>> openings, MaterialUnitState units) {
        double joint = UnitLayout.Of(finish.Design).Last.Map(static layout => layout.Numbers.Beside).IfNone(0d);
        Seq<ArcPolygon> regions = openings.Map(opening => Lining(laid.Onto * placement * opening.ToModel, opening.Value.Outline).Inflated(joint))
            .Fold(Seq(laid.Outline), (held, ring) => held.Bind(region => region.Difference(ring, laid.Slack)).Strict());
        Plane frame = new(laid.Standing * Point3d.Origin, laid.Standing * Vector3d.XAxis, laid.Standing * Vector3d.YAxis);
        double outward = double.Sign(frame.ZAxis * (placement * laid.Face.Frame.ZAxis)) * laid.PerMeter;
        FrozenDictionary<uint, Seq<ArcVertex>> sections = UnitLayout.Of(finish.Design).Last.Map(static layout => layout.Sections).IfNone(FrozenDictionary<uint, Seq<ArcVertex>>.Empty);
        return regions.MapM(region => (laid with { Outline = region, Openings = [] }).Laid(finish, units)).Map(read => read.Bind(part => part.Pieces
            .Filter(static piece => piece.Outline.Area > Sliver * piece.Size.Length * piece.Size.Height)
            .Map(piece => (piece, piece.Kind.Bind(kind => Optional(sections.GetValueOrDefault(kind.Number))).Filter(static section => !section.IsEmpty)
                .Match(Some: section => Molded(piece, section, Upward(piece, part.Pieces)), None: () => Plain(piece, piece.Projection))))).Strict());

        Func<Conditions, IO<Brep>> Plain(MaterialPiece piece, double front) {
            double depth = Inward(piece);
            OutlineSolid solid = new(frame, new Interval(outward * (piece.Projection - depth), outward * front)) {
                Scale = laid.PerMeter,
                Drafted = piece.Splay is (0d, 0d, 0d, 0d) ? None : Some<Func<ArcPolygon, double, ArcPolygon>>(Draft),
            };
            return conditions => solid.Run(conditions, piece.Outline);

            ArcPolygon Draft(ArcPolygon outline, double distance) {
                double share = (piece.Projection - distance / outward) / (piece.Size.Depth > 0d ? piece.Size.Depth : depth);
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
            Plane across = new(laid.Standing * new Point3d(up.Middle.Real, up.Middle.Imaginary, 0d) + double.Abs(outward) * piece.Projection * outside,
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

        double Inward(MaterialPiece piece) => Seq(piece.Depth, piece.Size.Depth).Find(static depth => depth > 0d).IfNone((piece.Size.Length - joint) / 2d);
    }

    private static Action<ObjectAttributes> Drawn(StudioState state, MaterialDesign design, MaterialPiece piece) {
        Option<string> lot = piece.Lot.Bind(static held => held.Name);
        Option<System.Drawing.Color> color = lot.Bind(name => Blend.Of(design).Choose(blend => blend.Colored(state, name)).Head).Map(RhinoTheme.ToColor);
        return attributes => {
            attributes.Name = Conversions.Unset(piece.Kind.Bind(static kind => kind.Name) || lot);
            _ = color.Iter(held => (attributes.ColorSource, attributes.ObjectColor) = (ObjectColorSource.ColorFromObject, held));
        };
    }
}
