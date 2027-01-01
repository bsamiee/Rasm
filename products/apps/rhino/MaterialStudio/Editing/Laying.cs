using System.Numerics;
using MaterialStudio.Surfaces;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Materials.Layouts;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Materials;
using Rasm.RhinoCommon.PlugIns.Input;
using Rasm.RhinoCommon.PlugIns.Notices;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interactions;
using Rasm.Skia.Controls.Forms;
using Rasm.Traversals;
using Rhino.DocObjects;

namespace MaterialStudio.Editing;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class LaidWall {
    private readonly Seq<LaidFace> _faces;
    private readonly HashSet<LayoutPlace> _places;
    private readonly HashSet<Guid> _stones;

    internal Seq<Guid> Path { get; }
    internal MaterialOverrides Overrides { get; }
    internal Seq<MaterialPiece> Pieces { get; }

    private LaidWall(Seq<Guid> path, MaterialOverrides overrides, Seq<LaidFace> faces, HashSet<Guid> stones) {
        (Path, Overrides, _faces, _stones) = (path, overrides, faces, stones);
        Pieces = faces.Map(static (face, index) => face.Pieces.Map(piece => piece with { Face = index })).Flatten().Strict();
        _places = toHashSet(Pieces.Map(static piece => piece.Place));
    }

    internal static IO<LaidWall> Read(StudioState state, MaterialFinish finish, PlacedObject placed, MaterialOverrides overrides)
        => from surface in LaidSurface.Worn(state.Document, state.Units, finish, new ReachedSurface(placed, []))
           from flat in IO.lift(Fault.Unless(!surface.Faces.IsEmpty, RhinoReason.Unsupported, nameof(WallFace)))
           from laid in surface.Faces.MapM(face => (face with { Own = face.Own.Map(_ => overrides) }).Laid(finish)).OffMainThread
           from stones in IO.lift(() => WallArches.Stones(state.Document)).OnMainThread
           select new LaidWall(placed.Path, overrides, laid, toHashSet(toSeq(stones).Filter(row => row.Value.Wall.Id == placed.Object.Id).Map(static row => row.Key)));

    internal Option<(Complex At, MaterialPiece Piece)> Lands(FaceHit hit)
        => hit.Piece.Path == Path || _stones.Contains(hit.Piece.Object.Id)
            ? _faces.Map((face, index) => from at in face.Lands(hit.At)
                                          from piece in face.Read.At(at)
                                          select (at, piece with { Face = index })).Somes().Head : None;

    internal Seq<MaterialPiece> Between(int face, Complex first, Complex second) => _faces[face].Read.Between(first, second).Map(piece => piece with { Face = face }).Strict();

    internal Point3d Standing(MaterialPiece piece, Complex at) => _faces[piece.Face].Standing * new Point3d(at.Real, at.Imaginary, 0d);

    internal (Rhino.Geometry.Plane Corner, double PerMeter) Frame(MaterialPiece piece) {
        Point3d corner = Standing(piece, Corner(piece));
        Vector3d along = Standing(piece, Corner(piece) + piece.Along) - corner;
        return (new Rhino.Geometry.Plane(corner, along, Standing(piece, Corner(piece) + piece.Along * Complex.ImaginaryOne) - corner), along.Length);
    }

    internal Seq<Seq<Vector2d>> Shape(MaterialPiece piece)
        => piece.Outline.Flattened(_faces[piece.Face].Slack).Map(ring => ring.Map(at => (at - Corner(piece)) / piece.Along)
            .Map(at => new Vector2d(at.Real / piece.Size.Length, at.Imaginary / piece.Size.Height)).Strict()).Strict();

    internal Seq<Primitive> Outlined(HashSet<LayoutPlace> places)
        => Pieces.Filter(piece => places.Contains(piece.Place)).Bind(piece => piece.Outline.Flattened(_faces[piece.Face].Slack)
            .Map<Primitive>(ring => new Primitive.Path(ring.Map(ScalarPoint (corner) => Standing(piece, corner)).Strict()) { Closed = true })).Strict();

    internal Seq<LayoutPlace> Lost(MaterialOverrides held) => held.Units.Map(static row => row.Place).Filter(place => !_places.Contains(place)).Strict();

    private static Complex Corner(MaterialPiece piece) => piece.Middle - piece.Along * new Complex(piece.Size.Length / 2d, piece.Size.Height / 2d);
}

internal sealed record Laying {
    internal bool Picks { get; private init; }
    private Seq<LaidWall> Walls { get; init; }
    private Option<Error> Refusal { get; init; }
    private HashSet<(Seq<Guid> Wall, LayoutPlace Place)> Picked { get; init; }
    private Option<(LaidWall Wall, Seq<MaterialPiece> Bricks, bool Carried)> Dragged { get; init; }
    private HashMap<MaterialSeed, MaterialSeed> Before { get; init; }
    private HashMap<MaterialSeed, MaterialSeed> After { get; init; }

    internal Seq<string> Lots => Picked.IsEmpty ? [] : Walls.Bind(On).Choose(static piece => piece.Lot.Bind(static lot => lot.Name));

    internal Laying Rested() => this with { Picks = false, Picked = [], Dragged = None };

    // --- [DRAWS]

    private static Seq<MaterialSeed> Draws(MaterialSeed seed, HashMap<MaterialSeed, MaterialSeed> steps)
        => toSeq(LanguageExt.List.unfold(seed, held => steps.Find(held)).Take(steps.Count + 1));

    private static (int At, int Of) Position(StudioState state)
        => (from wall in state.Laid
            let seed = wall.Overrides.Seed
            let at = Draws(seed, state.Bench.Laying.Before).Count
            select (At: at, Of: at + Draws(seed, state.Bench.Laying.After).Count - 1))
            .Fold((At: 1, Of: 1), static (longest, next) => next.Of > longest.Of ? next : longest);

    private static StudioState Drawn(StudioState state, Option<int> at = default) {
        Laying laying = state.Bench.Laying.Rested() with { Picks = true };
        int move = at.Map(position => position - Position(state).At).IfNone(0);
        HashMap<MaterialSeed, MaterialSeed> steps = move < 0 ? laying.Before : laying.After;
        Seq<(MaterialSeed From, MaterialSeed To)> draws = at.IsSome ? [] : state.Laid.Map(wall => Draws(wall.Overrides.Seed, steps).Last.IfNone(wall.Overrides.Seed))
            .Distinct().Map(static seed => (seed, seed.Next)).Strict();
        HashMap<MaterialSeed, MaterialSeed> after = laying.After.TryAddRange(draws);
        StudioState laid = state.With((_, own) => own with {
            Stated = at.IsSome ? Draws(own.Seed, steps).Take(int.Abs(move) + 1).Last : Draws(own.Seed, after).Last,
        });
        return With(laid, laying with { After = after, Before = laying.Before.TryAddRange(draws.Map(static row => (row.To, row.From))) });
    }

    // --- [BRICKS]

    private Option<LaidWall> Wall(PlacedObject placed) => Walls.Find(wall => wall.Path == placed.Path);
    private Seq<MaterialPiece> On(LaidWall wall) => wall.Pieces.Filter(piece => Picked.Contains((wall.Path, piece.Place))).Strict();

    private static bool IsFormed(StudioState state, (PlacedObject Placed, MaterialOverrides Overrides) held) => state.Selected.Exists(row => row.IsFormed && held.Placed.Path == Seq(row.Target.Object));

    private static bool Keeps(StudioState state, (Seq<Guid> Wall, LayoutPlace Place) brick)
        => state.Laid.Exists(held => held.Placed.Path == brick.Wall && held.Overrides.Units.Exists(row => row.Place == brick.Place));

    private static int Lost(StudioState state) => state.Laid.Sum(held => state.Bench.Laying.Wall(held.Placed).Map(wall => wall.Lost(held.Overrides).Count).IfNone(0));

    private static StudioState With(StudioState state, Laying laying) => state.With(bench => bench with { Laying = laying });

    private static StudioState Changed(StudioState state, Func<LaidWall, MaterialOverrides, MaterialOverrides> change)
        => state.With((placed, own) => state.Bench.Laying.Wall(placed).Map(wall => change(wall, own)).IfNone(own));

    // --- [GESTURES]

    private Option<(LaidWall Wall, Complex At, MaterialPiece Brick)> Found(FaceHit hit)
        => Walls.Choose(wall => wall.Lands(hit).Map(found => (Wall: wall, found.At, Brick: found.Piece))).Head;

    private Laying Over(FaceHit pressed, Option<FaceHit> onto)
        => this with {
            Dragged = from start in Found(pressed)
                      from end in onto.Bind(Found)
                      where ReferenceEquals(start.Wall, end.Wall)
                      let carried = Picked.Contains((start.Wall.Path, start.Brick.Place)) || start.Wall.Overrides.Units.Exists(row => row.Place == start.Brick.Place)
                      select (start.Wall, toSeq((carried ? Seq(start.Brick, end.Brick) : start.Brick.Face == end.Brick.Face ? start.Wall.Between(start.Brick.Face, start.At, end.At) : Seq(start.Brick)).DistinctBy(static brick => brick.Place)).Strict(), carried),
        };

    private static StudioState Dropped(StudioState state, FaceHit pressed, Option<FaceHit> onto) {
        Laying rested = state.Bench.Laying with { Dragged = None };
        return rested.Over(pressed, onto).Dragged.Map(held => {
            Seq<(Seq<Guid> Wall, LayoutPlace Place)> places = held.Bricks.Map(brick => (held.Wall.Path, brick.Place)).Strict();
            return (held.Carried, held.Bricks) switch {
                (true, [var first, var second]) => With(
                    Changed(state, (wall, own) => ReferenceEquals(wall, held.Wall) ? own.Swap(first, second) : own), rested with { Picked = rested.Picked.Except(places) }),
                (true, _) => With(state, rested),
                (false, _) => With(state, rested with { Picked = rested.Picked.TryAddRange(places) }),
            };
        }).IfNone(() => With(state, rested));
    }

    // --- [ROWS]

    internal static Group<StudioState> Again { get; } = new(
        Row.Change<StudioState>("Lay Again", static state => Drawn(state)) with {
            Help = "Another draw of the same mix on the selected walls. Bricks you keep stay as they are.",
        },
        Row.Of<StudioState, int>("Wall", static state => Some(Position(state).At),
            static (state, at) => Drawn(state, at),
            static state => {
                int count = Position(state).Of;
                return new Domain<int>.Measured(new Scale(new Notation.Number(0) { Suffix = LocalText.Write(" of {count, number}", ("count", count)) }).Within(1d, count).Stepped(1d));
            }).Styled(control: ControlKind.Stepper) with {
            Shown = static state => Position(state).Of > 1,
            Help = "Walls you have seen so far.",
        },
        Row.Run<StudioState>("Hold the Mix", static state => (
            from finish in IO.lift(state.RequiredFinish)
            from mix in IO.lift(Blend.Mixed(finish.Design).ToFin(Fault.Of(RhinoReason.Missing, nameof(LayoutLot))))
            from walls in state.Laid.MapM(held =>
                from surface in LaidSurface.Worn(state.Document, state.Units, finish, new ReachedSurface(held.Placed, []))
                from run in LaidRun.Read(finish, surface)
                from found in run.Runs.IsEmpty ? IO.pure(Option<(Seq<LayoutLot> Lots, int Off)>.None) : MaterialOrder.Weighed(finish.Design,
                    run.Runs.Map(faces => LaidSurface.Request(finish, Some(held.Overrides), faces)).Strict(), mix).OffMainThread.Map(static weighed => Some(weighed))
                select (held.Placed.Path, Found: found, surface.Left))
            from flat in IO.lift(Fault.Unless(walls.Exists(static wall => wall.Found.IsSome), RhinoReason.Unsupported, nameof(WallFace)))
            let lots = toHashMap(walls.Choose(static wall => wall.Found.Map(found => (wall.Path, found.Lots))))
            let selected = SelectedWalls.Of(state, finish)
            from written in state.Commit("Hold the Mix", now =>
                from current in now.RequiredFinish
                from same in Fault.Unless(SelectedWalls.Of(now, current) == selected, RhinoReason.Mismatched, state.Title)
                select now.With((placed, own) => own with { Lots = lots.Find(placed.Path).IfNone(own.Lots) }))
            from told in Notice.Tell(LocalText.Write("{count, plural, =0 {Every lot comes out at its count.} one {Each lot is within {count, number} brick of its count.} other {Each lot is within {count, number} bricks of its count.}}",
                ("count", walls.Choose(static wall => wall.Found).Fold(0, static (most, found) => int.Max(most, found.Off))))
                + LaidSurface.Told(walls.Sum(static wall => wall.Left), "bricks are counted on flat faces alone"))
            select unit).Bracket()) with {
            Shown = static state => state.Finish.Exists(static finish => Blend.Mixed(finish.Design).IsSome),
            Help = "Draws the selected walls to bring each lot close to its promised count. Kinds with their own mix count separately. Do this once the bricks are ordered, as bricks change places all over the wall. Those you keep stay and count.",
        },
        StudioTools.Note("Held", static state =>
            from finish in state.Finish
            from mix in Blend.Mixed(finish.Design)
            where state.Laid.Exists(static wall => !wall.Overrides.Lots.IsEmpty)
            from order in state.Order
            from read in order.Found.ToOption()
            from held in MaterialOrder.Held(read.Orders, mix).ToOption()
            select LocalText.Write("{off, plural, =0 {Every lot lies on these walls at its count.} one {Every lot lies on these walls within {off, number} brick of its count.} other {Every lot lies on these walls within {off, number} bricks of its count.}} After another draw, or a change of the wall or the bond, Hold the Mix brings them back to it.",
                ("off", held.Fold(0, static (most, row) => int.Max(most, int.Abs(row.Laid - row.Asked)))))),
        Row.Change<StudioState>("Let the Mix Fall", static state => state.With(static (_, own) => own with { Lots = [] })) with {
            Shown = static state => state.Laid.Exists(static wall => !wall.Overrides.Lots.IsEmpty),
            Help = "The draw goes by the mix alone again, which keeps its counts on average.",
        },
        Row.Of<StudioState, bool>("Pick bricks", static state => Some(state.Bench.Laying.Picks), static (state, picks) => With(state, state.Bench.Laying.Rested() with { Picks = picks })) with {
            Shown = static state => DesignMaterial.Forming.IsSucc && state.Laid.Exists(held => IsFormed(state, held)),
            Help = "Click bricks you like on the wall, or drag over them. Drag an outlined brick onto another to swap the two.",
        },
        StudioTools.Note("Bricks", static state => (state.Bench.Laying.Picks, DesignMaterial.Forming.IsSucc, state.Laid.Exists(held => IsFormed(state, held)),
            state.Bench.Laying.Refusal, state.Bench.Laying.Picked.Count, state.Laid.Sum(static wall => wall.Overrides.Units.Count)) switch {
                (false, _, _, _, _, 0) => None,
                (_, false, _, _, _, _) => "Saved. The wall shows it once this model is opened where materials can form.",
                (_, _, false, _, _, _) => "Saved. This still shows the bricks it shares with other walls.",
                (_, _, _, { IsSome: true } refusal, _, _) => refusal.Map(static error => error.HasReason(RhinoReason.Unsupported) ? "Bricks can be picked on flat faces alone." : error.Message),
                (_, _, _, _, 0, 0) => "Click a brick you like, or drag over several.",
                (_, _, _, _, 0, var kept) => LocalText.Write("{kept, number} kept", ("kept", kept)),
                (_, _, _, _, var picked, var kept) => LocalText.Write("{picked, number} picked, {kept, number} kept", ("picked", picked), ("kept", kept)),
            }),
        Row.Change<StudioState>("Keep These", static state => With(Changed(state, (wall, own) => own.Keep(state.Bench.Laying.On(wall))), state.Bench.Laying with { Picked = [] })) with {
            Shown = static state => toSeq(state.Bench.Laying.Picked).Exists(brick => !Keeps(state, brick)),
            Help = "The next draw leaves these bricks alone, and so does a change of shares.",
        },
        Row.Change<StudioState>("Let Go", static state => With(
            Changed(state, (wall, own) => own.Release(state.Bench.Laying.On(wall).Map(static piece => piece.Place).Strict())), state.Bench.Laying with { Picked = [] })) with {
            Shown = static state => toSeq(state.Bench.Laying.Picked).Exists(brick => Keeps(state, brick)),
            Help = "The draw decides again what lies here.",
        },
        StudioTools.Note("Lost", static state => Some(Lost(state)).Filter(static lost => lost > 0).Map(static lost
            => LocalText.Write("{count, plural, one {{count, number} kept brick has} other {{count, number} kept bricks have}} no place in this bond", ("count", lost)))),
        Row.Change<StudioState>("Let Them Go", static state => Changed(state, static (wall, own) => own.Release(wall.Lost(own)))) with { Shown = static state => Lost(state) > 0 }) {
        Shown = static state => !state.Laid.IsEmpty && state.Finish.Exists(static finish => !Blend.Of(finish.Design).IsEmpty),
    };

    // --- [WALL]

    internal static Widget Model(WidgetState<StudioState> state) {
        StudioState studio = state.Value;
        Laying laying = studio.Bench.Laying;
        bool open = !studio.Bench.Original && Again.Shown(studio)
            && state.Session.Shows(StudioTools.Edit);
        Seq<Widget> parts = [
            .. open && !state.Held && (laying.Picks || studio.Laid.Exists(static wall => !wall.Overrides.Units.IsEmpty))
                ? studio.Held.Finish.Map(finish => studio.Brought(SelectedWalls.Of(studio, finish),
                    studio.Laid.Filter(held => IsFormed(studio, held)).Map<K<IO, LaidWall>>(held => LaidWall.Read(studio, finish, held.Placed, held.Overrides)).PartitionFallible().As(),
                    static (bench, read) => bench with {
                        Laying = bench.Laying with {
                            Walls = read.Succs,
                            Refusal = read.Succs.IsEmpty ? read.Fails.Head : None,
                            Picked = bench.Laying.Picked.Filter(brick => read.Succs.Exists(wall => wall.Path == brick.Wall)),
                            Dragged = None,
                        },
                    })).ToSeq() : [],
            .. open && laying.Picks ? studio.Laid.Choose(held => laying.Wall(held.Placed).Map(wall =>
                Traced(WidgetRole.Trace, wall.Outlined(toHashSet(held.Overrides.Units.Map(static row => row.Place))))
                + Traced(WidgetRole.Preview, wall.Outlined(toHashSet(laying.On(wall).Map(static piece => piece.Place)))))) : [],
            .. laying.Dragged.Filter(_ => open && laying.Picks).Map(held => Traced(held.Carried ? WidgetRole.Candidate : WidgetRole.Preview,
                held.Wall.Outlined(toHashSet(held.Bricks.Map(static brick => brick.Place)))
                + (held.Carried && held.Bricks is [var first, var second] ? Seq<Primitive>(new Primitive.Path(held.Wall.Standing(first, first.Middle), held.Wall.Standing(second, second.Middle)) {
                    Start = DimensionStyle.ArrowType.OpenArrow, End = DimensionStyle.ArrowType.OpenArrow,
                }) : []))).ToSeq(),
            .. open && laying is { Picks: true, Walls.IsEmpty: false } ? Seq(studio.Picking(laying.Walls, new SurfaceTool(
                hit => laying.Found(hit).IsSome,
                (hit, _) => Bring(studio, held => held.Found(hit).Map(found => (found.Wall.Path, found.Brick.Place))
                    .Map(brick => held with { Picked = held.Picked.Contains(brick) ? held.Picked.Remove(brick) : held.Picked.Add(brick) }).IfNone(held))) {
                Tooltip = hit => laying.Found(hit).Bind(static found => found.Brick.Lot).Bind(static lot => lot.Name),
            }.Dragging((pressed, onto, phase) => phase == EditPhase.Commit
                ? studio.Commit("Swap Two Bricks", now => Dropped(now, pressed, onto))
                : Bring(studio, held => phase == EditPhase.Cancel ? held with { Dragged = None } : held.Over(pressed, onto))), identity)) : [],
        ];
        return Monoid.combine(parts);

        static IO<Unit> Bring(StudioState studio, Func<Laying, Laying> change) => studio.Bring(bench => bench with { Laying = change(bench.Laying) });

        static Widget Traced(WidgetRole role, Seq<Primitive> lines) => lines.IsEmpty ? Widget.Empty : new WidgetPart(lines) { Role = role };
    }
}
