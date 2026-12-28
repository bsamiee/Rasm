using System.Globalization;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Materials;
using Rasm.Materials.Designs;
using Rasm.Materials.Layouts;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Input;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interaction;
using Rasm.Skia;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using Wacton.Unicolour;

namespace MaterialStudio.Editing;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record DrawnBond(CellGrid<string> Squares, CellPen<string> Pen);

internal sealed record PickedUnit(FaceHit Hit) {
    public Option<(MaterialFinish Finish, LaidWall Wall, MaterialPiece Unit)> Seen { get; init; }

    internal IO<Option<(MaterialFinish Finish, LaidWall Wall, MaterialPiece Unit)>> Read(StudioState state, MaterialFinish finish)
        => +(state.Laid.Find(held => held.Placed.Path == Hit.Piece.Path).Traverse(held => LaidWall.Read(state, finish, held.Placed, held.Overrides)).As()
                .Map(read => from wall in read
                             from landed in wall.Lands(Hit)
                             select (finish, wall, landed.Piece))
            | @catch(static error => error.Only(RhinoReason.Unsupported), static _ => IO.pure(Option<(MaterialFinish, LaidWall, MaterialPiece)>.None)));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class BondEditor {
    private const string Open = "";
    private const double Darkest = 0.3;
    private const double Lightest = 0.9;

    private static readonly StateScope<StudioState, MaterialDesign> s_bonded = new(static state => state.Finish.Map(static finish => finish.Design)) {
        Write = Some<Func<StudioState, MaterialDesign, Fin<StudioState>>>(static (state, design) => StudioState.Designed.Written(state, design)
            .Map(next => state.IsDraft ? next : next with { Laid = next.Laid.Map(static held => held with { Overrides = held.Overrides with { Units = [] } }).Strict() })),
    };

    private static Seq<UnitLayout> Layouts(StudioState state) => state.Finish.ToSeq().Bind(static finish => UnitLayout.Of(finish.Design));

    private static Seq<Row<StudioState>> Rows(UnitLayout layout)
        => [layout.Pattern.Under(s_bonded), .. Drawing(layout).ToSeq(), .. layout.Sizes.Map(static Row<StudioState> (size) => size.Under(StudioState.Designed))];

    private static Option<Row<StudioState>> Drawing(UnitLayout layout)
        => from drawing in layout.Drawing
           from held in drawing.Read(layout.Design)
           let squares = drawing.Rows(static (ref material_bond_drawing drawn) => ref drawn.marks).Squares
           let letters = drawing.Rows(static (ref material_bond_drawing drawn) => ref drawn.letters).In<material_bond_letter>(layout.Design)
               .Map(static (letter, index) => letter.Name.IfNone(() => string.Create(CultureInfo.InvariantCulture, $"[{index}]"))).Strict()
           from first in letters.Head
           select (Row<StudioState>)(Row.Of<StudioState, DrawnBond>(nameof(Drawing),
               state => state.Finish.Bind(finish => squares.Read(finish.Design)).Map(cells => new DrawnBond(cells, state.Bench.Pen.Filter(pen => pen.Kind is Open || letters.Exists(letter => letter == pen.Kind)).IfNone(new CellPen<string>(first)))),
               (state, drawn) => Drawn(state with { Bench = state.Bench with { Pen = Some(drawn.Pen) } }, squares, drawn.Squares),
               key: Some(new Key.Named(nameof(DrawnBond)).Under(layout.Units.Property.Key)))
               .Drawn(bound => new CellEditor<string>(
                   bound.Focused(static bond => Some(bond.Squares), static (bond, squares) => bond with { Squares = squares }),
                   bound.Focused(static bond => Some(bond.Pen), static (bond, pen) => bond with { Pen = pen }), Open) {
                   Kinds = Some(letters.Add(Open)),
                   Face = static letter => new Item<string>(letter is Open ? "Open" : letter),
                   Color = Some<Func<string, Option<Unicolour>>>(letter => letters.Map(static (name, index) => (Name: name, Index: index)).Find(row => row.Name == letter)
                       .Map(row => new Unicolour(ColourSpace.Oklch, double.Lerp(Darkest, Lightest, (row.Index + 0.5d) / letters.Count), 0d, 0d))),
                   Aspect = Factor.Validated(layout.Proportion(held)).ToOption().IfNone(Factor.Unit),
               }) with {
               Help = "One repeat of the bond on squared paper, from the top course down. Pick a brick and draw with it. Kept bricks are let go of.",
           });

    private static Fin<StudioState> Drawn(StudioState state, Property<MaterialDesign, CellGrid<string>> member, CellGrid<string> squares)
        => state.Finish.Bind(finish => member.Read(finish.Design)) == Some(squares) ? state : s_bonded.Changed(state, design => member.Written(design, squares));

    // --- [ROWS]

    internal static Group<StudioState> Bond { get; } = new() {
        Name = nameof(Bond),
        Help = "Select a wall, then click a brick, a board or a tile on it to drag its sides and its joints.",
        Shown = static state => !Layouts(state).IsEmpty,
        Content = static (snapshot, _) => snapshot.Committed.Head.ToSeq().Bind(static state => Layouts(state) switch {
            [var only] => Rows(only),
            var several => several.Map(static Row<StudioState> (layout) => new Group<StudioState>(Rows(layout)) { Name = layout.Units.Property.Name, Key = layout.Units.Property.Key }),
        }).Add(Row.Show<StudioState>("Unformed", static _ => new View.Text("Saved. The wall shows it once a Mac opens this model.") { Role = TypeRole.Note }) with {
            Shown = static state => state.AwaitsForming,
        }),
    };

    // --- [WALL]

    internal static Widget Model(WidgetState<StudioState> state) {
        StudioState studio = state.Value;
        Seq<SurfaceTarget> walls = !studio.Bench.Original && !studio.Bench.Laying.Picks && !Layouts(studio).IsEmpty
            && state.Session.Exists(static session => !session.Hidden && session.Panel != PanelState.Closed && session.Tool == StudioTools.Edit)
                ? studio.Selected.Filter(static row => row.Block.IsNone).Map(static row => row.Target).Strict() : [];
        return walls.IsEmpty ? Widget.Empty : Widget.Deferred(walls, new SurfaceTool(
                hit => hit.Piece.Within.IsEmpty && walls.Exists(wall => Covers(wall, hit)),
                (hit, _) => studio.Bring(bench => bench with { Picked = Some(new PickedUnit(hit)) })) {
            Tooltip = static _ => Some("Click to drag its sides and joints"),
        }.Hold(studio.Document, studio.Bring(static bench => bench with { Picked = None })).Map(static _ => Widget.Empty), requiredForPresentation: false)
            + (from picked in studio.Bench.Picked.Filter(picked => walls.Exists(wall => Covers(wall, picked.Hit)))
               from finish in studio.Held.Appearance.Bind(static held => Optional(held as MaterialFinish))
               select picked.Seen.Bind(seen => UnitLayout.Of(seen.Finish.Design).Last.Map(layout => Sided(state, layout, seen.Wall, seen.Unit))).IfNone(Widget.Empty)
                   + (state.Held || picked.Seen.Exists(seen => seen.Finish == finish) ? Widget.Empty
                       : Widget.Deferred((finish, picked.Hit), picked.Read(studio, finish).Bind(seen => studio.Bring(bench => bench with {
                           Picked = bench.Picked.Map(held => held.Hit == picked.Hit ? held with { Seen = seen } : held),
                       })).Map(static _ => Widget.Empty), requiredForPresentation: false))).IfNone(Widget.Empty);

        static bool Covers(SurfaceTarget wall, FaceHit hit) => wall.Object == hit.Object.Id && (!wall.Face.IsSet || wall.Face == hit.Face);
    }

    private static Widget Sided(WidgetState<StudioState> state, UnitLayout layout, LaidWall wall, MaterialPiece unit) {
        (Plane corner, double shown) = wall.Frame(unit);
        (double width, double rise) = (shown * unit.Size.Length, shown * unit.Size.Height);
        (Point3d middle, Point3d foot) = (corner.PointAt(0d, rise / 2d), corner.PointAt(width / 2d, 0d));
        double units = Quantities.As(UnitsNet.Length.FromMeters(1d), state.Value.Units.Length);
        (double length, double height, double beside, double above) = layout.Numbers;
        (Handle right, Scalar across) = Side(layout.Length, length, width, middle, corner.XAxis);
        (Handle top, Scalar up) = Side(layout.Height, height, rise, foot, corner.YAxis);
        (Handle left, Scalar gap) = Side(layout.Beside, beside, shown * beside, middle, -corner.XAxis);
        (Handle bottom, Scalar bed) = Side(layout.Above, above, shown * above, foot, -corner.YAxis);
        Seq<Widget> parts = [
            right, top, left, bottom,
            new WidgetPart(wall.Shape(unit).Map<Primitive>(ring => new Primitive.Path(ring.Map(at => ScalarPoint.On(corner, at.X * across, at.Y * up)).Strict()) { Closed = true }).Strict()) {
                Role = WidgetRole.Line,
            },
            new WidgetPart(new Primitive.Path(ScalarPoint.On(corner, -gap, up), ScalarPoint.On(corner, -gap, -bed), ScalarPoint.On(corner, across, -bed))) { Role = WidgetRole.Guide },
        ];
        return Monoid.combine(parts);

        (Handle Grip, Scalar Reach) Side(Field<MaterialDesign, double> field, double value, double extent, Point3d at, Vector3d way) {
            Bound<double> bound = state.Of(field.Under(StudioState.Designed).Member);
            Ray3d path = new(at + (extent - shown * value) * way, way);
            return (Handles.Along(bound, path, shown / units).Arrowed(new Plane(path.Position, way), 6d, 18d), extent + shown / units * ((Scalar)bound - units * value));
        }
    }
}
