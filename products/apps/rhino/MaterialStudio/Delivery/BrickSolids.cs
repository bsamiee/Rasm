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

    internal static IO<Seq<SolidBrick>> Read(StudioState state, MaterialFinish finish, PlacedObject placed, MaterialOverrides overrides)
        => from openings in IO.lift(() => Openings.Read(placed.Object).Map(static held => held.IfNone([]))).OnMainThread
           let chosen = state.Selected.Map(static row => row.Target).Filter(target => target.Face.IsSet && placed.Path == Seq(target.Object)).Map(static target => target.Face).Strict()
           from faces in LaidFace.Worn(state.Document, state.Units, finish, new ReachedSurface(placed, chosen))
           from flat in IO.lift(Fault.Unless(!faces.IsEmpty, RhinoReason.Unsupported, nameof(WallFace)))
           let lined = faces.Filter(laid => openings.Exists(opening => Lines(laid.Face, opening))).Strict()
           let modeled = (chosen.IsEmpty, lined.IsEmpty) switch {
               (false, _) => faces,
               (true, false) => lined,
               (true, true) => Optional(faces.MaxBy(static laid => laid.Outline.Area)).ToSeq(),
           }
           from bricks in MaterialBake.InBackground(modeled.MapM(laid =>
               Of(finish, laid with { Own = laid.Own.Map(_ => overrides) }, placed.Placement, openings.Filter(opening => Lines(laid.Face, opening)).Strict())))
           select bricks.Flatten().Strict();

    private static bool Lines(WallFace face, Placed<MasonryOpening> opening)
        => double.Abs(face.Frame.DistanceTo(opening.Origin)) <= face.Tolerance && opening.Z * face.Frame.ZAxis < 0d;

    // --- [CUTTING]

    private static IO<Seq<SolidBrick>> Of(MaterialFinish finish, LaidFace laid, Transform placement, Seq<Placed<MasonryOpening>> openings) {
        double joint = UnitLayout.Of(finish.Design).Last.Map(static layout => layout.Numbers.Beside).IfNone(0d);
        Seq<ArcPolygon> regions = openings.Map(opening => Lining(laid.Onto * placement * opening.ToModel, opening.Value.Outline).Inflated(joint))
            .Fold(Seq(laid.Outline), (held, ring) => held.Bind(region => region.Difference(ring, laid.Slack)).Strict());
        Point3d origin = laid.Standing * Point3d.Origin;
        Plane frame = new(origin, laid.Standing * Vector3d.XAxis, laid.Standing * Vector3d.YAxis);
        double outward = double.Sign(frame.ZAxis * (placement * laid.Face.Frame.ZAxis)) * laid.PerMeter;
        return regions.MapM(region => (laid with { Outline = region }).Laid(finish)).Map(read => read.Bind(static part => part.Pieces)
            .Filter(static piece => piece.Outline.Area > Sliver * piece.Size.Length * piece.Size.Height)
            .Map(piece => new SolidBrick(piece, new OutlineSolid(frame, new Interval(-outward * Inward(piece, joint), outward * piece.Projection)) { Scale = laid.PerMeter })).Strict());

        static ArcPolygon Lining(Transform onto, ArcPolygon outline) {
            (Point3d middle, Vector3d along) = (onto * Point3d.Origin, onto * Vector3d.XAxis);
            return outline.Placed(new Complex(middle.X, middle.Y), new Complex(along.X, along.Y));
        }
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
        => (from walls in state.Laid.MapM(held => SolidBrick.Read(state, finish, held.Placed, held.Overrides)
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
