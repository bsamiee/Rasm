using System.Numerics;
using MaterialStudio.Editing;
using MaterialStudio.Surfaces;
using Rasm.Editing.Fields;
using Rasm.Geometry.Curves;
using Rasm.Masonry;
using Rasm.Materials.Designs;
using Rasm.Materials.Layouts;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling.Solids;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Notices;
using Rasm.Traversals;
using Rhino.DocObjects;

namespace MaterialStudio.Delivery;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record SolidBrick(MaterialPiece Piece, OutlineSolid Solid) {
    private const double Sliver = 0.02;

    internal static DictionaryCodec<Seq<Placed<MasonryOpening>>> Openings { get; } = DictionaryCodec.Placed<MasonryOpening>(nameof(MasonryOpening), version: 1);

    // --- [READING]

    internal static IO<Seq<SolidBrick>> Read(StudioState state, MaterialFinish finish, PlacedObject placed, KeptUnits units) {
        double tolerance = state.Units.Tolerances.Absolute;
        return from openings in IO.lift(() => Openings.Read(placed.Object).Map(static held => held.IfNone([]))).OnMainThread
               from faces in IO.lift(() => Faces(state, placed, openings, tolerance)).OnMainThread
               from onto in finish.Lying(state.Document, placed, faces.Map(static face => new Rectangle3d(face.Frame, face.Across, face.Up)).Strict())
               let laid = faces.Zip(onto).Choose(static row => row.Second.Map(to => (Face: row.First, To: to))).Strict()
               from flat in IO.lift(Fault.Unless(!laid.IsEmpty, RhinoReason.Unsupported, nameof(WallFace)))
               from bricks in MaterialBake.InBackground(laid.MapM(row =>
                   Of(finish.Design, units, placed.Placement, row.Face, row.To, openings.Filter(opening => Lines(row.Face, opening, tolerance)).Strict(), tolerance)))
               select bricks.Flatten().Strict();
    }

    private static Fin<Seq<WallFace>> Faces(StudioState state, PlacedObject placed, Seq<Placed<MasonryOpening>> openings, double tolerance) {
        Seq<SurfaceTarget> chosen = state.Selected.Map(static row => row.Target).Filter(target => target.Face.IsSet && placed.Path == Seq(target.Object)).Strict();
        return (chosen.IsEmpty ? Seq(SurfaceTarget.Whole(placed.Object.Id)) : chosen).Traverse(target => WallFace.Read(placed.Object, target, tolerance)).As().Map(read => {
            Seq<WallFace> faces = read.Flatten().Strict();
            Seq<WallFace> lined = faces.Filter(face => openings.Exists(opening => Lines(face, opening, tolerance))).Strict();
            return (chosen.IsEmpty, lined.IsEmpty) switch {
                (false, _) => faces,
                (true, false) => lined,
                (true, true) => Optional(faces.MaxBy(static face => face.Parts.Sum(static part => part.Across.Length * part.Up.Length))).ToSeq(),
            };
        });
    }

    private static bool Lines(WallFace face, Placed<MasonryOpening> opening, double tolerance)
        => double.Abs(face.Frame.DistanceTo(opening.Origin)) <= tolerance && opening.Z * face.Frame.ZAxis < 0d;

    // --- [CUTTING]

    private static IO<Seq<SolidBrick>> Of(MaterialDesign design, KeptUnits units, Transform placement, WallFace face, Transform to, Seq<Placed<MasonryOpening>> openings, double tolerance) {
        double slack = (to * (tolerance * face.Frame.XAxis)).Length;
        double joint = UnitLayout.Of(design).Last.Map(static layout => layout.Numbers.Beside).IfNone(0d);
        Seq<ArcPolygon> regions = openings.Map(opening => Lining(to * opening.ToModel, opening.Value.Outline).Inflated(joint))
            .Fold(Seq(new ArcPolygon(Ring(face.Loops[0]), face.Loops.Tail.Map(Ring).Strict())), (held, ring) => held.Bind(region => region.Difference(ring, slack)).Strict());
        return from back in IO.lift(() => to.TryGetInverse(out Transform inverse) ? Fin.Succ(placement * inverse) : Fault.Of(RhinoReason.Declined, to))
               from read in regions.MapM(region => MaterialPieces.Of(design, new LayoutRequest(new LayoutFace(
                   new((float)region.Bounds.Min.X, (float)region.Bounds.Min.Y, 0f), new((float)region.Bounds.Max.X, (float)region.Bounds.Max.Y, 0f))) {
                   Instance = MaterialInstance.Of(units.On(new LayoutWall { Outline = Some(region) })),
               }))
               let origin = back * Point3d.Origin
               let along = back * new Point3d(1d, 0d, 0d) - origin
               let frame = new Plane(origin, along, back * new Point3d(0d, 1d, 0d) - origin)
               let outward = double.Sign(frame.ZAxis * (placement * face.Frame.ZAxis)) * along.Length
               select read.Bind(static part => part.Pieces).Filter(static piece => piece.Outline.Area > Sliver * piece.Size.Length * piece.Size.Height)
                   .Map(piece => new SolidBrick(piece, new OutlineSolid(frame, new Interval(-outward * Inward(piece, joint), outward * piece.Projection)) { Scale = along.Length })).Strict();

        Seq<ArcVertex> Ring(Seq<Point2d> corners) => corners.Map(corner => new ArcVertex(Flat(to * face.Frame.PointAt(corner.X, corner.Y)))).Strict();

        static ArcPolygon Lining(Transform onto, ArcPolygon outline) {
            Complex origin = Flat(onto * Point3d.Origin);
            return outline.Placed(origin, Flat(onto * new Point3d(1d, 0d, 0d)) - origin);
        }

        static Complex Flat(Point3d at) => new(at.X, at.Y);
    }

    private static double Inward(MaterialPiece piece, double joint)
        => Seq(piece.Depth, piece.Size.Depth).Find(static depth => depth > 0d).IfNone((piece.Size.Length - joint) / 2d);
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class BrickSolids {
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
        => (from walls in state.Laid.MapM(held => SolidBrick.Read(state, finish, held.Placed, held.Units)
                .Map(bricks => (Wall: string.Join('/', held.Placed.Path), Bricks: bricks.Filter(brick => !state.Bench.CutsAlone || brick.Piece.IsCut).Strict())))
            from made in walls.MapM(wall => Scopes.Acquired(MaterialBake.InBackground(Scopes.Transfer(wall.Bricks.Map(brick => brick.Solid.Run(state.Units.Tolerances, brick.Piece.Outline)).Strict())))
                .Map(solids => (wall.Wall, Parts: solids.Zip(wall.Bricks, (solid, brick) => (Shape: (GeometryBase)solid, Drawn: Drawn(state, finish.Design, brick.Piece))).Strict())))
            from written in Commits.Commit(state.Document, "Model the Bricks", s_bricks.Replace(state.Document, made))
            from told in Notice.Tell(Messages.Of(typeof(BrickSolids).Assembly).Write(LocalText.Culture,
                "{count, plural, =0 {No brick of these walls is cut.} one {# brick is on the layer Bricks. Hide the wall to see it alone.} other {# bricks are on the layer Bricks. Hide the wall to see them alone.}}", ("count", written)))
            select unit).Bracket();

    private static Action<ObjectAttributes> Drawn(StudioState state, MaterialDesign design, MaterialPiece piece) {
        Option<string> lot = piece.Lot.Bind(static held => held.Name);
        Option<System.Drawing.Color> color = lot.Bind(name => Blend.Of(design).Choose(blend => blend.Colored(state, name)).Head).Map(RhinoTheme.ToColor);
        return attributes => {
            attributes.Name = Conversions.Unset(piece.Kind.Bind(static kind => kind.Name) || lot);
            _ = color.Iter(held => (attributes.ColorSource, attributes.ObjectColor) = (ObjectColorSource.ColorFromObject, held));
        };
    }
}
