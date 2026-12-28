using System.Globalization;
using System.Numerics;
using System.Runtime.CompilerServices;
using System.Runtime.Intrinsics;
using MaterialStudio.Library;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Geometry.Curves;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;
using Rasm.Materials;
using Rasm.Materials.Designs;
using Rasm.Materials.Layouts;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Materials;
using Rasm.RhinoCommon.PlugIns.Input;
using Rasm.RhinoCommon.Render.Materials;
using Rasm.RhinoCommon.Units;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Interactions;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using SkiaSharp;
using Wacton.Unicolour;

namespace MaterialStudio.Editing;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record UnitLayout(MaterialDesign Design, MaterialControl<material_units> Units) {
    private const double Smallest = 0.004;
    private const float Lengths = 4f;
    private const float Weight = 1f / 96f;
    private const double Quarter = 0.25;

    private static readonly SKColor s_ink = new(0x80, 0x80, 0x80);

    private readonly MaterialControl<material_bond> _bond = Units.Control(static (ref material_units units) => ref units.bond);

    internal static Func<MaterialDesign, Seq<UnitLayout>> Of { get; } = memo<MaterialDesign, Seq<UnitLayout>>(static design =>
        design.Controls<material_units>().Map(units => new UnitLayout(design, units)).Filter(static layout => layout.Numbers is ( > 0d, > 0d, _, _)).Strict());

    internal bool IsTurned => Units.Read(Design).Exists(static units => units.angle is not 0f);

    // --- [SIZES]

    private Option<material_division> Outer => _bond.Rows(static (ref material_bond bond) => ref bond.divisions).In<material_division>(Design).Head.Map(static outer => outer.Row);

    private Option<int> Bed
        => Outer.Bind(outer => Drawing.Match(Some: drawing => drawing.Read(Design).Map(static drawn => drawn.bed), None: () => outer.joint)).Map(static joint => int.Max(0, (int)joint - 1));

    internal Field<MaterialDesign, double> Length => Sized("Length", Smallest, Units.Control(static (ref material_units units) => ref Unsafe.As<Vector64<float>, Vector2>(ref units.size).X));

    internal Field<MaterialDesign, double> Height => Sized("Height", Smallest, Units.Control(static (ref material_units units) => ref Unsafe.As<Vector64<float>, Vector2>(ref units.size).Y));

    internal Field<MaterialDesign, double> Beside => Jointed("Upright joint", Bed.Map(static _ => 0), static (ref material_units units) => ref Unsafe.As<Vector64<float>, Vector2>(ref units.joint).X);

    internal Field<MaterialDesign, double> Above => Jointed("Bed joint", Bed, static (ref material_units units) => ref Unsafe.As<Vector64<float>, Vector2>(ref units.joint).Y);

    internal Field<MaterialDesign, double> Least {
        get {
            Seq<MaterialControl<float>> rows = _bond.Rows(static (ref material_bond bond) => ref bond.divisions).In<material_division>(Design).Map(static (entry, index) => (entry.Row.axis, index))
                .Filter(static row => row.axis == MaterialAxis.Along)
                .Map(row => _bond.Rows(static (ref material_bond bond) => ref bond.divisions).Row<material_division>(string.Create(CultureInfo.InvariantCulture, $"[{row.index}]")).Control(static (ref material_division division) => ref division.least.X)).Strict();
            return Row.Of<MaterialDesign, double>("Least cut", design => rows.Head.Bind(row => row.Read(design)).Map(static share => share > 0f ? share : Quarter),
                (design, share) => design.Edit(rows.Fold(MaterialEdit.Empty, (held, row) => held + row.Set((float)share))),
                static _ => new Domain<double>.Measured(Scale.Percent.Above(double.Epsilon)));
        }
    }

    internal FrozenDictionary<uint, Seq<ArcVertex>> Sections {
        get {
            MaterialRows kinds = _bond.Rows(static (ref material_bond bond) => ref bond.kinds);
            return kinds.In<material_unit_kind>(Design).Map((kind, index) => (kind.Row.name, Profile: Profiled(kinds.Row<material_unit_kind>(string.Create(CultureInfo.InvariantCulture, $"[{index}]"))
                    .Rows(static (ref material_unit_kind held) => ref held.section.corners).In<field_section_corner>(Design).Map(static corner => (new Complex(corner.Row.place, corner.Row.height), (double)corner.Row.radius)).Strict(),
                    kind.Row.section.mirrored is not 0u))).Filter(static kind => !kind.Profile.IsEmpty).DistinctBy(static kind => kind.name).ToFrozenDictionary(static kind => kind.name, static kind => kind.Profile);

            static Seq<ArcVertex> Profiled(Seq<(Complex At, double Radius)> stated, bool mirrored) {
                Seq<(Complex At, double Radius)> corners = mirrored
                    ? [.. stated.Filter(static corner => corner.At.Real is not 0d).Rev().Map(static corner => (-Complex.Conjugate(corner.At), corner.Radius)), .. stated] : stated;
                return corners.Count < 2 ? [] : Rounded([(corners[0].At - 1d, 0d), .. corners, (corners[^1].At + 1d, 0d)]);
            }

            static Seq<ArcVertex> Rounded(Seq<(Complex At, double Radius)> path) {
                const double Same = 1e-4;
                Seq<Complex> ways = path.Zip(path.Tail, static (from, to) => to.At - from.At).Strict();
                Seq<double> turns = ways.Zip(ways.Tail, static (come, go) => (go / come).Phase).Strict();
                Seq<double> backs = 0d.Cons(turns.Zip(path.Tail, static (turn, corner) => corner.Radius * double.Tan(double.Abs(turn) / 2d))).Add(0d).Strict();
                Seq<double> shares = ways.Map((way, side) => double.Min(1d, Complex.Abs(way) / (backs[side] + backs[side + 1]))).Strict();
                Seq<ArcVertex> drawn = (new ArcVertex(path[0].At).Cons(turns.Map((turn, side) => (Turn: turn, Back: backs[side + 1] * double.Min(shares[side], shares[side + 1]), path[side + 1].At,
                        Come: ways[side] / Complex.Abs(ways[side]), Go: ways[side + 1] / Complex.Abs(ways[side + 1])))
                    .Bind(static corner => corner.Back > 0d ? Seq(new ArcVertex(corner.At - corner.Back * corner.Come, double.Tan(corner.Turn / 4d)), new ArcVertex(corner.At + corner.Back * corner.Go)) : Seq(new ArcVertex(corner.At))))
                    + new ArcVertex(path[^1].At)).Strict();
                return (drawn.Zip(drawn.Tail).Filter(static side => Complex.Abs(side.Second.Position - side.First.Position) > Same).Map(static side => side.First) + drawn.Last.ToSeq()).Strict();
            }
        }
    }

    internal (Option<(double Low, double High)> Beside, Option<(double Low, double High)> Above) Give {
        get {
            return (Taken(Bed.Map(static _ => 0), Numbers.Beside), Taken(Bed, Numbers.Above));

            Option<(double Low, double High)> Taken(Option<int> row, double width)
                => row.Bind(entry => _bond.Rows(static (ref material_bond bond) => ref bond.joints).In<material_joint_width>(Design).At(entry)).Map(static held => held.Row)
                    .Filter(static held => held.most > held.least).Map(held => (width * held.least, width * held.most));
        }
    }

    internal (double Length, double Height, double Beside, double Above) Numbers {
        get {
            return (Read(Length), Read(Height), Read(Beside), Read(Above));

            double Read(Field<MaterialDesign, double> member) => member.Member.Read(Design).IfNone(0d);
        }
    }

    private Field<MaterialDesign, double> Jointed(string name, Option<int> row, MaterialMember<material_units, float> gap)
        => Sized(name, 0d, row.Map(entry => _bond.Rows(static (ref material_bond bond) => ref bond.joints).Row<material_joint_width>(string.Create(CultureInfo.InvariantCulture, $"[{entry}]")).Control(static (ref material_joint_width joint) => ref joint.width))
            .Filter(own => own.Read(Design).Exists(static width => width > 0f)).IfNone(() => Units.Control(gap)));

    private Field<MaterialDesign, double> Sized(string name, double least, MaterialControl<float> control) {
        Option<Field<MaterialDesign>> listed = control.Field(Design);
        Property<MaterialDesign, double> size = control.Property.Mapped(static held => (double)held, static meters => (float)meters,
            Some<Func<MaterialDesign, Domain<double>>>(design => new Domain<double>.Measured(listed.Bind(field => field.Property.Measure(design)).IfNone(Scale.Length).Above(least))));
        return Row.Of(size with {
            Write = size.Write.Map<Func<MaterialDesign, double, Fin<MaterialDesign>>>(static write => (design, length) => write(design, length).Bind(resized => Blend.Refilled(design, resized))),
        }) with {
            Name = name,
            Key = new Key.Named(name).Under(Units.Property.Key),
            Help = listed.Bind(static field => field.Help),
        };
    }

    // --- [DRAWINGS]

    internal Option<MaterialControl<material_bond_drawing>> Drawing
        => Outer.Filter(static outer => outer.drawing > 0u).Map(outer => _bond.Rows(static (ref material_bond bond) => ref bond.drawings).Row<material_bond_drawing>($"[{outer.drawing - 1u}]"));

    internal float Proportion(material_bond_drawing drawing) {
        (double length, double height, double beside, double above) = Numbers;
        double breadth = Units.Read(Design).Map(static held => (double)held.breadth).Filter(static depth => depth > 0d).IfNone((length - beside) / 2d);
        Vector3 unit = new((float)length, (float)height, (float)breadth);
        return (Vector3.Dot(drawing.across, unit) + (float)beside) / (Vector3.Dot(drawing.rise, unit) + (float)above);
    }

    // --- [BONDS]

    internal Seq<Field<MaterialDesign, double>> Sizes => [Length, Height, Beside, Above];

    internal Field<MaterialDesign, MaterialPreset> Pattern {
        get {
            (double Length, double Height, double Beside, double Above) numbers = Numbers;
            Field<MaterialDesign, MaterialPreset> preset = _bond.Preset;
            Seq<MaterialPreset> bonds = toSeq(_bond.Presets.OrderBy(Interlocks)).Strict();
            return (preset with {
                Member = preset.Member with { Domain = _ => new Domain<MaterialPreset>.Offered(bonds) },
                Name = "Pattern",
                Face = (design, bond) => (preset.Face(design, bond) with { Section = Interlocks(bond) ? "Patterns" : "Bonds" })
                    .Styled(picture: Some<ItemPicture>(new ItemPicture.Live((bond.Name, numbers), size => Drawn(bond, size)))),
                Help = "Each is drawn at the size and joints of this material. Rest on one to see it on the wall. A new bond lets go of kept bricks.",
            }).Styled(arrangement: Some<Arrangement>(MaterialGallery.Tiles));
        }
    }

    private static bool Interlocks(MaterialPreset bond) => bond.Read(static (ref material_bond held) => ref held.divisions).Exists(static divisions => divisions.count is 0u);

    private IO<SKImage> Drawn(MaterialPreset bond, SKSizeI size)
        => (from held in IO.lift(Units.Read(Design).ToFin(Fault.Of(RhinoReason.Missing, nameof(material_units))))
            let unit = held.size[0] + held.joint[0]
            let scale = size.Width / (Lengths * unit)
            from plain in IO.lift(() => MaterialDesign.Of(nameof(material_units), new material_units { size = held.size, breadth = held.breadth, joint = held.joint }))
            from layout in IO.lift(Of(plain).Head.ToFin(Fault.Of(RhinoReason.Missing, nameof(material_units))))
            from laid in IO.lift(() => plain.Edit(layout._bond.Set(bond)))
            from read in MaterialPieces.Of(laid, new LayoutRequest(new LayoutFace(new(-unit, -unit, 0f), new((Lengths + 1f) * unit, size.Height / scale + unit, 0f))))
            from surface in Scopes.Acquired(Calls.Of(() => SKSurface.Create(new SKImageInfo(size.Width, size.Height))))
            from outlines in Scopes.Acquired(Calls.Of(() => SKPath.ParseSvgPathData(read.Drawing().Transformed(new(scale, 0f, 0f, -scale, 0f, size.Height)).To())))
            from pen in use(() => new SKPaint { Color = s_ink, IsAntialias = true, Style = SKPaintStyle.Stroke, StrokeWidth = Weight * size.Width })
            from stroked in IO.lift(() => surface.Canvas.DrawPath(outlines, pen))
            from image in Calls.Of(() => surface.Snapshot())
            select image).Bracket();
}

internal sealed record DrawnBond(CellGrid<string> Squares, CellPen<string> Pen);

internal sealed record PickedUnit(FaceHit Hit) {
    public Option<(SelectedWalls On, LaidWall Wall, MaterialPiece Unit)> Seen { get; init; }

    internal IO<Option<(SelectedWalls On, LaidWall Wall, MaterialPiece Unit)>> Read(StudioState state, SelectedWalls walls)
        => state.Laid.Find(held => held.Placed.Path == Hit.Piece.Path).Traverse(held => LaidWall.Read(state, walls.Finish, held.Placed, held.Overrides)).As()
                .Map(read => from wall in read
                             from landed in wall.Lands(Hit)
                             select (On: walls, Wall: wall, Unit: landed.Piece))
            | @catch(static error => error.Only(RhinoReason.Unsupported), static _ => IO.pure(Option<(SelectedWalls On, LaidWall Wall, MaterialPiece Unit)>.None));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class BondEditor {
    private const string Open = "";
    private const double Darkest = 0.3;
    private const double Lightest = 0.9;

    private static readonly StateScope<StudioState, MaterialDesign> s_bonded = new(static state => state.Finish.Map(static finish => finish.Design)) {
        Write = Some<Func<StudioState, MaterialDesign, Fin<StudioState>>>(static (state, design) => StudioState.Designed.Written(state, design)
            .Map(next => state.IsDraft ? next : next.With(static (_, own) => own with { Units = [] }, everywhere: true))),
    };

    private static Seq<UnitLayout> Layouts(StudioState state) => state.Finish.ToSeq().Bind(static finish => UnitLayout.Of(finish.Design));

    internal static IO<StudioState> Closed(StudioState before, StudioState after)
        => (from prior in before.Finish
            from finish in after.Finish
            where prior.Design != finish.Design && prior.Width.Equals(finish.Width) && before.Identity == after.Identity
            from old in UnitLayout.Of(prior.Design).Last
            from current in UnitLayout.Of(finish.Design).Find(layout => layout.Units.Property.Key == old.Units.Property.Key)
            where !old.Numbers.Equals(current.Numbers)
            select Closed(after.Document, finish, (old.Numbers.Height, old.Numbers.Above).Equals((current.Numbers.Height, current.Numbers.Above))))
            .Map(read => read.Map(held => after.With(held))).IfNone(() => IO.pure(after));

    private static IO<MaterialFinish> Closed(Rhino.RhinoDoc document, MaterialFinish finish, bool across)
        => (from extent in IO.lift(PixelExtent.Validated(finish.Texels, finish.Texels))
            from design in DesignMaterial.Resolve(finish.Design, Some(document))
            from library in MaterialLibrary.For(design)
            from program in use(library.Compile(design))
            from spacings in program.Spacings
            let tile = finish.Tile(extent) with { Stretch = Some(0f) }
            let sizes = across ? spacings.Widths(tile) : spacings.Heights(tile)
            let width = toSeq((sizes.Shorter.ToSeq() + sizes.Longer.ToSeq()).OrderBy(side => double.Abs((side - finish.Formed).Meters.ToDouble()))).Head
            select width.Map(side => finish with {
                Placed = Some(side * finish.Scale),
                MappedScale = finish.IsMapped ? finish.MappedScale * (side / finish.Formed).ToDouble() : finish.MappedScale,
            }).IfNone(finish)).Bracket().OffMainThread;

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
               state => state.Finish.Bind(finish => squares.Read(finish.Design)).Map(cells => new DrawnBond(cells, state.Bench.Pen.Filter(pen => pen.Kind is Open || letters.Exists(letter => string.Equals(letter, pen.Kind, StringComparison.Ordinal))).IfNone(new CellPen<string>(first)))),
               (state, drawn) => Drawn(state with { Bench = state.Bench with { Pen = Some(drawn.Pen) } }, squares, drawn.Squares),
               key: Some(new Key.Named(nameof(DrawnBond)).Under(layout.Units.Property.Key)))
               .Drawn(bound => new CellEditor<string>(
                   bound.Focused(static bond => Some(bond.Squares), static (bond, squares) => bond with { Squares = squares }),
                   bound.Focused(static bond => Some(bond.Pen), static (bond, pen) => bond with { Pen = pen }), Open) {
                   Kinds = Some(letters.Add(Open)),
                   Face = static letter => new Item<string>(letter is Open ? "Open" : letter),
                   Color = Some<Func<string, Option<Unicolour>>>(letter => letters.Map(static (name, index) => (Name: name, Index: index)).Find(row => string.Equals(row.Name, letter, StringComparison.Ordinal))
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
        Content = static (snapshot, _) => snapshot.Committed.Head.ToSeq().Bind(static state => (Layouts(state) switch {
            [var only] => Rows(only),
            var several => several.Map(static Row<StudioState> (layout) => new Group<StudioState>(Rows(layout)) { Name = layout.Units.Property.Name, Key = layout.Units.Property.Key }),
        }).Add(StudioTools.Note(nameof(StudioState.Unformed), static state => state.Unformed))),
    };

    // --- [WALL]

    internal static Widget Model(WidgetState<StudioState> state) {
        StudioState studio = state.Value;
        Seq<SurfaceTarget> walls = !studio.Bench.Original && !studio.Bench.Laying.Picks && !Layouts(studio).IsEmpty
            && state.Session.Shows(StudioTools.Edit)
                ? studio.Selected.Filter(static row => row.Block.IsNone).Map(static row => row.Target).Strict() : [];
        return walls.IsEmpty ? Widget.Empty : studio.Picking(walls, new SurfaceTool(
                hit => hit.Piece.Within.IsEmpty && walls.Exists(wall => Covers(wall, hit)),
                (hit, _) => studio.Bring(bench => bench with { Picked = Some(new PickedUnit(hit)) })) {
            Tooltip = static _ => Some("Click to drag its sides and joints"),
        }, static bench => bench with { Picked = None })
            + (from picked in studio.Bench.Picked.Filter(picked => walls.Exists(wall => Covers(wall, picked.Hit)))
               from finish in studio.Held.Finish
               let stands = SelectedWalls.Of(studio, finish)
               select picked.Seen.Bind(seen => UnitLayout.Of(seen.On.Finish.Design).Last.Map(layout => Sided(state, layout, seen.Wall, seen.Unit))).IfNone(Widget.Empty)
                   + (state.Held || picked.Seen.Exists(seen => seen.On == stands) ? Widget.Empty
                       : studio.Brought((stands, picked.Hit), picked.Read(studio, stands), (bench, seen) => bench with {
                           Picked = bench.Picked.Map(held => held.Hit == picked.Hit ? held with { Seen = seen } : held),
                       }))).IfNone(Widget.Empty);

        static bool Covers(SurfaceTarget wall, FaceHit hit) => wall.Object == hit.Object.Id && (!wall.Face.IsSet || wall.Face == hit.Face);
    }

    private static Widget Sided(WidgetState<StudioState> state, UnitLayout layout, LaidWall wall, MaterialPiece unit) {
        (Rhino.Geometry.Plane corner, double shown) = wall.Frame(unit);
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
            return (Handles.Along(bound, path, shown / units).Arrowed(new Rhino.Geometry.Plane(path.Position, way), 6d, 18d), extent + shown / units * ((Scalar)bound - units * value));
        }
    }
}
