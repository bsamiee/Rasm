using System.Numerics;
using MaterialStudio.Editing;
using MaterialStudio.Surfaces;
using Rasm.Editing.Fields;
using Rasm.Geometry.Curves;
using Rasm.Masonry;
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
using Rasm.RhinoCommon.Modeling.Solids;
using Rasm.RhinoCommon.PlugIns.Notices;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.Traversals;
using Rhino.DocObjects;

namespace MaterialStudio.Delivery;

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class BrickSolids {
    private const double Sliver = 0.02;

    private static readonly DictionaryCodec<Seq<Placed<MasonryOpening>>> s_openings = DictionaryCodec.Placed<MasonryOpening>(nameof(MasonryOpening), version: 1);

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

    private static IO<Unit> Model(StudioState state, MaterialFinish finish) {
        FrozenSet<uint> molded = UnitLayout.Of(finish.Design).Bind(static layout => layout.Molded).ToFrozenSet();
        return (from walls in state.Laid.MapM(held => Read(state, finish, held.Placed))
                from made in walls.MapM(wall => Scopes.Acquired(Scopes.Transfer(wall.Bricks.Map(brick => brick.Solid.Run(state.Units.Tolerances, brick.Piece.Outline)).Strict()).OffMainThread)
                    .Map(solids => (wall.Wall, Parts: solids.Zip(wall.Bricks, (solid, brick) => (Shape: (GeometryBase)solid, Drawn: Some(Drawn(state, finish.Design, brick.Piece)))).Strict())))
                from written in Commits.Commit(state.Document, "Model the Bricks", s_bricks.Replace(state.Document, walls.Map(static wall => wall.Wall), made))
                from told in Notice.Tell(LocalText.Write(
                    "{count, plural, =0 {There is no brick to model on these walls.} one {{count, number} brick is on the layer Bricks. Hide the wall to see it alone.} other {{count, number} bricks are on the layer Bricks. Hide the walls to see them alone.}}", ("count", written))
                    + (walls.Sum(wall => wall.Bricks.Count(brick => brick.Piece.Kind.Exists(kind => molded.Contains(kind.Number)))) switch {
                        0 => "",
                        var count => LocalText.Write(" {count, plural, one {One molded brick stands as a plain block, without its section.} other {{count, number} molded bricks stand as plain blocks, without their sections.}}", ("count", count)),
                    })
                    + LaidSurface.Told(walls.Sum(static wall => wall.Left), "bricks are modeled on flat faces alone"))
                select unit).Bracket();
    }

    // --- [READING]

    private static IO<(string Wall, Seq<(MaterialPiece Piece, OutlineSolid Solid)> Bricks, int Left)> Read(StudioState state, MaterialFinish finish, PlacedObject placed)
        => from openings in IO.lift(() => s_openings.Read(placed.Object).Map(static held => held.IfNone([]))).OnMainThread
           let chosen = state.Selected.Map(static row => row.Target).Filter(target => target.Face.IsSet && placed.Path == Seq(target.Object)).Map(static target => target.Face).Strict()
           from surface in Placement.Surface(state, finish, [new ReachedSurface(placed, chosen)])
           let lined = surface.Faces.Map(face => (Face: face, Openings: openings.Filter(opening => double.Abs(face.Face.Frame.DistanceTo(opening.Origin)) <= face.Face.Tolerance && opening.Z * face.Face.Frame.ZAxis < 0d).Strict())).Strict()
           let modeled = (chosen.IsEmpty, lined.Filter(static row => !row.Openings.IsEmpty).Strict()) switch {
               (false, _) => lined,
               (true, { IsEmpty: false } arched) => arched,
               (true, _) => toSeq(lined.OrderByDescending(static row => row.Face.Outline.Area)).Take(1),
           }
           from bricks in modeled.MapM(row => Laid(finish, row.Face, placed.Placement, row.Openings)).OffMainThread
           select (string.Join('/', placed.Path), bricks.Flatten().Filter(brick => !state.Bench.CutsAlone || brick.Piece.IsCut).Strict(), surface.Left);

    private static IO<Seq<(MaterialPiece Piece, OutlineSolid Solid)>> Laid(MaterialFinish finish, LaidFace laid, Transform placement, Seq<Placed<MasonryOpening>> openings) {
        double joint = UnitLayout.Of(finish.Design).Last.Map(static layout => layout.Numbers.Beside).IfNone(0d);
        Seq<ArcPolygon> regions = openings.Map(opening => Lining(laid.Onto * placement * opening.ToModel, opening.Value.Outline).Inflated(joint))
            .Fold(Seq(laid.Outline), (held, ring) => held.Bind(region => region.Difference(ring, laid.Slack)).Strict());
        Plane frame = new(laid.Standing * Point3d.Origin, laid.Standing * Vector3d.XAxis, laid.Standing * Vector3d.YAxis);
        double outward = double.Sign(frame.ZAxis * (placement * laid.Face.Frame.ZAxis)) * laid.PerMeter;
        return regions.MapM(region => (laid with { Outline = region }).Laid(finish)).Map(read => read.Bind(static part => part.Pieces)
            .Filter(static piece => piece.Outline.Area > Sliver * piece.Size.Length * piece.Size.Height)
            .Map(piece => (piece, new OutlineSolid(frame, new Interval(-outward * Inward(piece), outward * piece.Projection)) { Scale = laid.PerMeter })).Strict());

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
