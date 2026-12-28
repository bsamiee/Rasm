using System.Numerics;
using MaterialStudio.Surfaces;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Materials.Layouts;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.Skia;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;

namespace MaterialStudio.Editing;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class LaidWall {
    private readonly Seq<LaidFace> _faces;
    private readonly HashSet<LayoutPlace> _places;

    internal Seq<Guid> Path { get; }
    internal MaterialOverrides Overrides { get; }
    internal Seq<MaterialPiece> Pieces { get; }

    private LaidWall(Seq<Guid> path, MaterialOverrides overrides, Seq<LaidFace> faces) {
        (Path, Overrides, _faces) = (path, overrides, faces);
        Pieces = faces.Map(static (face, index) => face.Pieces.Map(piece => piece with { Face = index })).Flatten().Strict();
        _places = toHashSet(Pieces.Map(static piece => piece.Place));
    }

    internal static IO<LaidWall> Read(StudioState state, MaterialFinish finish, PlacedObject placed, MaterialOverrides overrides)
        => from surface in LaidSurface.Worn(state.Document, state.Units, finish, new ReachedSurface(placed, []))
           from flat in IO.lift(Fault.Unless(!surface.Faces.IsEmpty, RhinoReason.Unsupported, nameof(WallFace)))
           from laid in MaterialBake.InBackground(surface.Faces.MapM(face => (face with { Own = face.Own.Map(_ => overrides) }).Laid(finish)))
           select new LaidWall(placed.Path, overrides, laid);

    internal Option<(Complex At, MaterialPiece Piece)> Lands(FaceHit hit)
        => hit.Piece.Path == Path
            ? _faces.Map((face, index) => from at in face.Lands(hit.At)
                                          from piece in face.Read.At(at)
                                          select (at, piece with { Face = index })).Somes().Head : None;

    internal Seq<MaterialPiece> Between(int face, Complex first, Complex second) => _faces[face].Read.Between(first, second).Map(piece => piece with { Face = face }).Strict();

    internal Point3d Standing(MaterialPiece piece, Complex at) => _faces[piece.Face].Standing * new Point3d(at.Real, at.Imaginary, 0d);

    internal (Plane Corner, double PerMeter) Frame(MaterialPiece piece) {
        Point3d corner = Standing(piece, Corner(piece));
        Vector3d along = Standing(piece, Corner(piece) + piece.Along) - corner;
        return (new Plane(corner, along, Standing(piece, Corner(piece) + piece.Along * Complex.ImaginaryOne) - corner), along.Length);
    }

    internal Seq<Seq<Vector2d>> Shape(MaterialPiece piece)
        => piece.Outline.Flattened(_faces[piece.Face].Slack).Map(ring => ring.Map(at => (at - Corner(piece)) / piece.Along)
            .Map(at => new Vector2d(at.Real / piece.Size.Length, at.Imaginary / piece.Size.Height)).Strict()).Strict();

    private static Complex Corner(MaterialPiece piece) => piece.Middle - piece.Along * new Complex(piece.Size.Length / 2d, piece.Size.Height / 2d);

    internal Seq<Primitive> Outlined(HashSet<LayoutPlace> places)
        => Pieces.Filter(piece => places.Contains(piece.Place)).Bind(piece => piece.Outline.Flattened(_faces[piece.Face].Slack)
            .Map<Primitive>(ring => new Primitive.Path(ring.Map(ScalarPoint (corner) => Standing(piece, corner)).Strict()) { Closed = true })).Strict();

    internal Seq<LayoutPlace> Lost(MaterialOverrides held) => held.Units.Map(static row => row.Place).Filter(place => !_places.Contains(place)).Strict();
}

internal sealed record Laying {
    internal bool Picks { get; private init; }
    private Seq<LaidWall> Walls { get; init; }
    private Option<Error> Refusal { get; init; }
    private HashSet<(Seq<Guid> Wall, LayoutPlace Place)> Picked { get; init; }
    private Option<(LaidWall Wall, Seq<MaterialPiece> Bricks, bool Carried)> Dragged { get; init; }
    private HashSet<MaterialSeed> Seen { get; init; }

    internal Laying Rested() => this with { Picks = false, Picked = [], Dragged = None };

    // --- [DRAWS]

    private (Seq<MaterialSeed> Before, Seq<MaterialSeed> After) Around(MaterialSeed seed) => (
        toSeq(LanguageExt.List.unfold(seed, held => toSeq(Seen).Find(earlier => earlier.Next == held))).Tail.Strict(),
        toSeq(LanguageExt.List.unfold(seed, held => Conversions.Present(Seen.Contains(held.Next), held.Next))).Tail.Strict());

    private static (int At, int Of) Position(StudioState state)
        => state.Laid.Map(wall => state.Bench.Laying.Around(wall.Overrides.Seed)).Map(static seen => (At: seen.Before.Count + 1, Of: seen.Before.Count + 1 + seen.After.Count))
            .Fold((At: 1, Of: 1), static (longest, next) => next.Of > longest.Of ? next : longest);

    private static StudioState Drawn(StudioState state, Func<(Seq<MaterialSeed> Before, Seq<MaterialSeed> After), MaterialSeed, MaterialSeed> next) {
        Laying laying = state.Bench.Laying;
        Seq<(PlacedObject Placed, MaterialOverrides Overrides)> laid = state.Laid.Map(wall => wall with { Overrides = wall.Overrides with { Stated = Some(next(laying.Around(wall.Overrides.Seed), wall.Overrides.Seed)) } }).Strict();
        return With(state with { Laid = laid }, laying.Rested() with { Picks = true, Seen = laying.Seen.TryAddRange((state.Laid + laid).Map(static wall => wall.Overrides.Seed)) });
    }

    // --- [BRICKS]

    private Option<LaidWall> Wall((PlacedObject Placed, MaterialOverrides Overrides) held) => Walls.Find(wall => wall.Path == held.Placed.Path);

    private Seq<MaterialPiece> On(LaidWall wall) => wall.Pieces.Filter(piece => Picked.Contains((wall.Path, piece.Place))).Strict();

    private static bool IsFormed(StudioState state, (PlacedObject Placed, MaterialOverrides Overrides) held) => state.Selected.Exists(row => row.IsFormed && held.Placed.Path == Seq(row.Target.Object));

    private static bool Keeps(StudioState state, (Seq<Guid> Wall, LayoutPlace Place) brick)
        => state.Laid.Exists(held => held.Placed.Path == brick.Wall && held.Overrides.Units.Exists(row => row.Place == brick.Place));

    private static int Lost(StudioState state) => state.Laid.Sum(held => state.Bench.Laying.Wall(held).Map(wall => wall.Lost(held.Overrides).Count).IfNone(0));

    private static StudioState With(StudioState state, Laying laying) => state with { Bench = state.Bench with { Laying = laying } };

    private static StudioState Changed(StudioState state, Func<LaidWall, MaterialOverrides, MaterialOverrides> change)
        => state with { Laid = state.Laid.Map(held => state.Bench.Laying.Wall(held).Map(wall => held with { Overrides = change(wall, held.Overrides) }).IfNone(held)).Strict() };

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

    private static IO<Unit> Bring(RhinoDoc doc, Func<Laying, Laying> change) => StudioState.Bring(doc, bench => bench with { Laying = change(bench.Laying) });

    // --- [DOCUMENT]

    private static IO<Widget> Read(StudioState state, MaterialFinish finish)
        => from read in state.Laid.Filter(held => IsFormed(state, held)).Map<K<IO, LaidWall>>(held => LaidWall.Read(state, finish, held.Placed, held.Overrides)).PartitionFallible().As()
           from kept in Bring(state.Document, held => held with {
               Walls = read.Succs,
               Refusal = read.Succs.IsEmpty ? read.Fails.Head : None,
               Picked = held.Picked.Filter(brick => read.Succs.Exists(wall => wall.Path == brick.Wall)),
               Dragged = None,
           })
           select Widget.Empty;

    internal static IO<Unit> Write(StudioState state, string label, Seq<(PlacedObject Placed, MaterialOverrides Overrides)> laid) {
        FrozenDictionary<Seq<Guid>, MaterialOverrides> changed = state.Laid.Zip(laid).Filter(static row => row.First.Overrides != row.Second.Overrides)
            .ToFrozenDictionary(static row => row.Second.Placed.Path, static row => row.Second.Overrides);
        Seq<PlacedObject> walls = laid.Map(static row => row.Placed).Filter(placed => changed.ContainsKey(placed.Path)).Strict();
        return Building.Write(state, label, walls, MaterialOverrides.Edit(state.Document, walls, (placed, held) =>
            held with { Stated = changed[placed.Path].Stated, Units = changed[placed.Path].Units }).Map(static _ => unit));
    }

    // --- [ROWS]

    internal static Group<StudioState> Again { get; } = new(
        Row.Change<StudioState>("Lay Again", static state => Drawn(state, static (seen, seed) => seen.After.Last.IfNone(seed).Next)) with {
            Help = "Another draw of the same mix on the selected walls. Bricks you keep stay as they are.",
        },
        Row.Of<StudioState, int>("Wall", static state => Some(Position(state).At),
            static (state, at) => Drawn(state, (seen, seed) => (at < Position(state).At ? seen.Before : seen.After).Take(int.Abs(at - Position(state).At)).Last.IfNone(seed)),
            static state => new Domain<int>.Measured(new Scale(new Notation.Number(0) { Suffix = string.Create(LocalText.Culture, $" of {Position(state).Of:N0}") })
                .Within(1d, Position(state).Of).Stepped(1d))).Styled(control: ControlKind.Stepper) with {
            Shown = static state => Position(state).Of > 1,
            Help = "Walls you have seen so far.",
        },
        Row.Of<StudioState, bool>("Pick bricks", static state => Some(state.Bench.Laying.Picks), static (state, picks) => With(state, state.Bench.Laying.Rested() with { Picks = picks })) with {
            Shown = static state => DesignMaterial.Forming.IsSucc && state.Laid.Exists(held => IsFormed(state, held)),
            Help = "Click bricks you like on the wall, or drag over them. Drag an outlined brick onto another to swap the two.",
        },
        Row.Show<StudioState>("Bricks", static state => new View.Text(
            (DesignMaterial.Forming.IsSucc, state.Laid.Exists(held => IsFormed(state, held)),
                state.Bench.Laying.Refusal, state.Bench.Laying.Picked.Count, state.Laid.Sum(static wall => wall.Overrides.Units.Count)) switch {
                    (false, _, _, _, _) => "Saved. The wall shows it once a Mac opens this model.",
                    (_, false, _, _, _) => "Saved. This still shows the bricks it shares with other walls.",
                    (_, _, { IsSome: true } refusal, _, _) => refusal.Map(static error =>
                        error.HasReason(RhinoReason.Unsupported) ? "Bricks can be picked on flat faces alone." : error.Message).IfNone(""),
                    (_, _, _, 0, 0) => "Click a brick you like, or drag over several.",
                    (_, _, _, 0, var kept) => string.Create(LocalText.Culture, $"{kept:N0} kept"),
                    (_, _, _, var picked, var kept) => string.Create(LocalText.Culture, $"{picked:N0} picked, {kept:N0} kept"),
                }) { Role = TypeRole.Note }) with {
            Shown = static state => state.Bench.Laying.Picks || state.Laid.Exists(static wall => !wall.Overrides.Units.IsEmpty),
        },
        Row.Change<StudioState>("Keep These", static state => With(Changed(state, (wall, own) => own.Keep(state.Bench.Laying.On(wall))), state.Bench.Laying with { Picked = [] })) with {
            Shown = static state => toSeq(state.Bench.Laying.Picked).Exists(brick => !Keeps(state, brick)),
            Help = "The next draw leaves these bricks alone, and so does a change of shares.",
        },
        Row.Change<StudioState>("Let Go", static state => With(
            Changed(state, (wall, own) => own.Release(state.Bench.Laying.On(wall).Map(static piece => piece.Place).Strict())), state.Bench.Laying with { Picked = [] })) with {
            Shown = static state => toSeq(state.Bench.Laying.Picked).Exists(brick => Keeps(state, brick)),
            Help = "The draw decides again what lies here.",
        },
        Row.Show<StudioState>("Lost", static state => new View.Text(Messages.Of(typeof(Laying).Assembly).Write(LocalText.Culture,
            "{count, plural, one {# kept brick has} other {# kept bricks have}} no place in this bond", ("count", Lost(state)))) { Role = TypeRole.Note }) with {
            Shown = static state => Lost(state) > 0,
        },
        Row.Change<StudioState>("Let Them Go", static state => Changed(state, static (wall, own) => own.Release(wall.Lost(own)))) with { Shown = static state => Lost(state) > 0 }) {
        Shown = static state => !state.Laid.IsEmpty && state.Finish.Exists(static finish => !Blend.Of(finish.Design).IsEmpty),
    };

    // --- [WALL]

    internal static Widget Model(WidgetState<StudioState> state) {
        StudioState studio = state.Value;
        Laying laying = studio.Bench.Laying;
        bool open = !studio.Bench.Original && Again.Shown(studio)
            && state.Session.Exists(static session => !session.Hidden && session.Panel != PanelState.Closed && session.Tool == StudioTools.Edit);
        Seq<Widget> parts = [
            .. open && !state.Held && (laying.Picks || studio.Laid.Exists(static wall => !wall.Overrides.Units.IsEmpty))
                ? studio.Held.Appearance.Bind(static held => Optional(held as MaterialFinish))
                    .Map(finish => Widget.Deferred((finish, studio.Laid), Read(studio, finish), requiredForPresentation: false)).ToSeq() : [],
            .. open && laying.Picks ? studio.Laid.Choose(held => laying.Wall(held).Map(wall =>
                Traced(WidgetRole.Trace, wall.Outlined(toHashSet(held.Overrides.Units.Map(static row => row.Place))))
                + Traced(WidgetRole.Preview, wall.Outlined(toHashSet(laying.On(wall).Map(static piece => piece.Place)))))) : [],
            .. laying.Dragged.Filter(_ => open && laying.Picks).Map(held => Traced(held.Carried ? WidgetRole.Candidate : WidgetRole.Preview,
                held.Wall.Outlined(toHashSet(held.Bricks.Map(static brick => brick.Place)))
                + (held.Carried && held.Bricks is [var first, var second] ? Seq<Primitive>(new Primitive.Path(held.Wall.Standing(first, first.Middle), held.Wall.Standing(second, second.Middle)) {
                    Start = DimensionStyle.ArrowType.OpenArrow, End = DimensionStyle.ArrowType.OpenArrow,
                }) : []))).ToSeq(),
            .. open && laying is { Picks: true, Walls.IsEmpty: false } ? Seq(Widget.Deferred(laying.Walls, new SurfaceTool(
                hit => laying.Found(hit).IsSome,
                (hit, _) => Bring(studio.Document, held => held.Found(hit).Map(found => (found.Wall.Path, found.Brick.Place))
                    .Map(brick => held with { Picked = held.Picked.Contains(brick) ? held.Picked.Remove(brick) : held.Picked.Add(brick) }).IfNone(held))) {
                Tooltip = hit => laying.Found(hit).Bind(static found => found.Brick.Lot).Bind(static lot => lot.Name),
            }.Dragging((pressed, onto, phase) => phase == EditPhase.Commit
                ? StudioState.Source(studio.Document).Write(new Commit<StudioState>("Swap Two Bricks", now => Dropped(now, pressed, onto)))
                : Bring(studio.Document, held => phase == EditPhase.Cancel ? held with { Dragged = None } : held.Over(pressed, onto))).Hold(studio.Document, unitIO).Map(static _ => Widget.Empty), requiredForPresentation: false)) : [],
        ];
        return Monoid.combine(parts);

        static Widget Traced(WidgetRole role, Seq<Primitive> lines) => lines.IsEmpty ? Widget.Empty : new WidgetPart(lines) { Role = role };
    }
}
