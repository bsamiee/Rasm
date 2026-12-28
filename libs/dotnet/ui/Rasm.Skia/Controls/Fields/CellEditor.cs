using System.Collections.Generic;
using System.ComponentModel;
using System.Globalization;
using System.Numerics;
using System.Numerics.Tensors;
using System.Runtime.InteropServices;
using CommunityToolkit.HighPerformance.Buffers;
using IconPacks.Lucide;
using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Controls.Images;
using Rasm.Skia.Figures;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Layout;
using Rasm.Skia.Media;
using Rasm.Skia.Styling;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.Skia.Controls.Fields;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Draws on squares, each naming a kind. Every stroke is one edit, previewed as it is drawn")]
public sealed record CellEditor<T>(Bound<CellGrid<T>> Value, Bound<CellPen<T>> Pen, T Ground) : View.Component where T : notnull {
    private static readonly Key s_first = new Key.Ordinal(0u);
    private static readonly Key s_last = new Key.Ordinal(1u);
    private static readonly Grips<CellSpan> s_part = new(
        static part => [new Grip(s_first, Middle(part.First)), new Grip(s_last, Middle(part.Last))],
        static (part, targets, _) => CellSpan.Between(
            targets.Find(static target => target.Key == s_first).Map(static target => Square(target.At)).IfNone(part.First),
            targets.Find(static target => target.Key == s_last).Map(static target => Square(target.At)).IfNone(part.Last))) {
        Placed = Some(static (CellSpan _, Vector2 at, Option<Key> _, KeyModifiers _) => Some((Value: CellSpan.Between(Square(at), Square(at)), Key: s_last))),
    };

    [Description("Kinds a person draws with. Unstated, those already in the drawing")]
    public Option<Seq<T>> Kinds { get; init; }

    public Func<T, Item<T>> Face { get; init; } = Item.Of;

    [Description("Color of a kind. Without one its squares stay open. Unstated, every kind but the ground is drawn in the color of text")]
    public Option<Func<T, Option<Unicolour>>> Color { get; init; }

    [Description("The line that holds one drawn square alone, as a warp end lies on one shaft")]
    public Option<CellLine> Alone { get; init; }

    [Description("Width of a square by its height, as of a brick with its joint")]
    public Factor Aspect { get; init; } = Factor.Unit;

    [Description("The square whose column and row are marked, from this drawing or one that shares a line with it")]
    public Option<CellPlace> Pointed { get; init; }

    public Option<Func<Option<CellPlace>, IO<Unit>>> Hovered { get; init; }

    [Description("How a person moves over a large drawing. Drawings that share an axis stay in line by sharing its part of the plane")]
    public Option<Interaction.Navigate> Navigation { get; init; }

    [Description("Whether the tools stand above the drawing. Several drawings with one pen show them once")]
    public bool Tools { get; init; } = true;

    public override View Build(BuildContext context)
        => Value.Value.Filter(static grid => grid.Rows > 0).Map(grid => {
            View canvas = Canvas(grid, context);
            return Tools && Value.Settable ? new Flex(PhysicalAxis.Vertical, Bar(context.Format.Culture), canvas) {
                Gap = Gap.Row, BoxSizing = BoxSizing.Content with { Width = Sizing.Fill },
            } : canvas;
        }).IfNone(Bound.Blank).Showing(Value);

    // --- [TOOLS]

    [Description("Tools, kinds, repeats and commands on the part, for a toolbar, a menu or a form of the caller's")]
    public Seq<Row<CellPen<T>>> Rows(CultureInfo culture) {
        Seq<T> kinds = Kinds.IfNone(() => Value.Value.Map(static grid => toSeq(grid.Cells.Distinct())).IfNone([]));
        return [
            Row.Of(static (CellPen<T> pen) => pen.Tool) with { Name = Said("Cells.Tool"), Face = (_, tool) => tool.Map(
                    pen: Offered("Cells.Pen", Regular.Pencil), line: Offered("Cells.Line", Regular.Slash), box: Offered("Cells.Box", Regular.Square),
                    fill: Offered("Cells.Fill", Regular.PaintBucket), part: Offered("Cells.Part", Regular.SquareDashedMousePointer)) },
            new Field<CellPen<T>, T>(Property.Of(static (CellPen<T> pen) => pen.Kind) with { Domain = _ => new Domain<T>.Offered(kinds) }) {
                Name = Said("Cells.Kind"), Face = (_, kind) => Pictured(kind),
            },
            new Group<CellPen<T>>(
                Row.Of(static (CellPen<T> pen) => pen.Repeats) with { Name = Said("Cells.Repeats") },
                Row.Of(static (CellPen<T> pen) => pen.Symmetry) with { Name = Said("Cells.Symmetry"), Face = (_, symmetry) => new Item<CellSymmetry>(Said(symmetry.Map(
                        none: "Cells.Symmetry.None", mirrorAcross: "Cells.Symmetry.MirrorAcross", mirrorDown: "Cells.Symmetry.MirrorDown", mirrorBoth: "Cells.Symmetry.MirrorBoth",
                        halfTurn: "Cells.Symmetry.HalfTurn", quarterTurn: "Cells.Symmetry.QuarterTurn"))) },
                Row.Of(static (CellPen<T> pen) => pen.SharesLine) with { Name = Said("Cells.SharesLine"), Shown = static pen => pen.Symmetry.Mirrors },
                Row.Of(static (CellPen<T> pen) => pen.Step) with { Name = Said("Cells.Step") },
                Changing("Cells.Repeat", Regular.Repeat, static (pen, grid) => pen.Repeated(grid))) { Name = Said("Cells.Repeat"), Folded = true },
            new Group<CellPen<T>>(
                Changing("Cells.MirrorAcross", Regular.SquareCenterlineDashedHorizontal, static (pen, grid) => pen.Transformed(grid, CellTransform.MirrorAcross)),
                Changing("Cells.MirrorDown", Regular.SquareCenterlineDashedVertical, static (pen, grid) => pen.Transformed(grid, CellTransform.MirrorDown)),
                Changing("Cells.Turn", Regular.RotateCw, static (pen, grid) => pen.Transformed(grid, CellTransform.QuarterTurn)),
                Changing("Cells.Clear", Regular.Eraser, (pen, grid) => pen.Filled(grid, Ground))) { Name = Said("Cells.Selected") },
        ];

        string Said(string key) => Readout.Words.Write(culture, key);

        Item<CellTool> Offered(string key, string outline) => new Item<CellTool>(Said(key)).Styled(icon: Lucide(outline));

        Command<CellPen<T>> Changing(string key, string outline, Func<CellPen<T>, CellGrid<T>, CellGrid<T>> change)
            => Row.Run<CellPen<T>>(Said(key), pen => Value.Edited(new Edit<CellGrid<T>>(EditPhase.Commit, grid => change(pen, grid))))
                .Styled(icon: Lucide(outline));
    }

    private Toolbar<CellPen<T>> Bar(CultureInfo culture)
        => new(Rows(culture), new Snapshot<CellPen<T>>(Pen.Value.ToSeq(), (_, edit) => Pen.Edited(edit)) { Format = Pen.Format }) { Axis = PhysicalAxis.Horizontal };

    private Item<T> Pictured(T kind)
        => Color.Bind(color => color(kind)).Match(
            Some: color => Face(kind).Styled(picture: new ItemPicture.Drawn(ColorPicker.Patched(new Paint.Solid(color)))),
            None: () => Face(kind));

    private static Icon Lucide(string outline) => new Icon.Outlined(IconGlyph.Of(outline).ShapeFor(IconGrid.Lucide));

    // --- [CANVAS]

    private View Canvas(CellGrid<T> grid, BuildContext context) {
        PlotPlane fit = CellEditor.Plane(grid, Aspect);
        PlotPlane plane = Navigation.Bind(static navigate => navigate.Plane.Value).IfNone(fit);
        Option<CellPen<T>> pen = Pen.Value.Filter(_ => Value.Settable);
        ImageSource cells = context.Remembered(new CellColors(grid, Color, Ground, context.Theme.Over(context.Tier, None).Inked(Ink.Strong)), CellColors.Drawn);
        Seq<Positioned> ground = Seq<Positioned>(
                new Positioned(Vector2.Zero, new Image(cells) { Rules = ImageRules.Default with { Rendering = ImageRendering.Pixelated } }) { Span = new Vector2(grid.Columns, grid.Rows) })
            + toSeq(PhysicalAxis.Items).Bind(static axis => Seq<Positioned>(
                new Mark(new Figure.Grid(axis) { Major = false }) { Style = StyleRole.GridFine, Inspect = false },
                new Mark(new Figure.Grid(axis)) { Style = StyleRole.Grid, Inspect = false }))
            + Pointed.Filter(grid.Holds).ToSeq().Bind(static at => Seq<Positioned>(
                Marked(new Figure.Region { First = new AxisRange(at.Column, at.Column + 1) }), Marked(new Figure.Region { Second = new AxisRange(at.Row, at.Row + 1) })))
            + pen.Bind(static held => held.Part).ToSeq().Map(static Positioned (part) => Marked(new Figure.Region {
                First = new AxisRange(part.First.Column, part.First.Column + part.Columns), Second = new AxisRange(part.First.Row, part.First.Row + part.Rows),
            }));
        return new Plotted(plane, ground + pen.ToSeq().Map(held => (Positioned)Active(held, grid, plane).Grown())) {
            Style = StyleRole.Well,
            Behavior = Behavior.None with {
                Interaction = Navigation.Map<Interaction>(navigate => navigate with {
                    Plane = navigate.Plane with { Default = navigate.Plane.Default || Some(fit) },
                    Bounds = navigate.Bounds || Some(fit),
                }),
            },
            BoxSizing = fit.Proportion.Map(held => BoxSizing.Content with { Width = Sizing.Fill, Aspect = held }).IfNone(BoxSizing.Content),
            Hovered = Hovered.Map<Func<Option<Vector2>, IO<Unit>>>(report => at => report(at.Map(Square).Filter(grid.Holds))),
            Spoken = Accessible.Derived with { Role = AccessRole.Image, Label = Value.Name, Help = Value.Help },
        };
    }

    private View Active(CellPen<T> pen, CellGrid<T> grid, PlotPlane plane)
        => pen.Tool == CellTool.Part
            ? new Interaction.Drag<CellSpan>(Pen.Focused(held => Some(held.Chosen(grid)), static (held, part) => held with { Part = part }), s_part) { Ground = CursorShape.Crosshair }.Drawn(plane)
            : new Plotted(plane) {
                Behavior = Behavior.None with {
                    Interaction = new Interaction.Trace((points, phase) => Value.Edited(new Edit<CellGrid<T>>(phase, held => pen.Drawn(held, Passed(points), Ground, Alone)))),
                },
                Spoken = Accessible.Derived with { Label = Value.Name, Help = Value.Help },
            };

    private static Seq<CellPlace> Passed(Seq<StrokePoint> points) {
        Seq<CellPlace> places = points.Map(static point => Square(point.At)).Strict();
        return (places.Head.ToSeq() + places.Zip(places.Tail).Bind(static pair => pair.First.To(pair.Second).Tail)).Strict();
    }

    private static CellPlace Square(Vector2 at) => new((int)float.Floor(at.X), (int)float.Floor(at.Y));

    private static Vector2 Middle(CellPlace at) => new(at.Column + 0.5f, at.Row + 0.5f);

    private static Mark Marked(Figure figure) => new(figure) { Style = StyleRole.Selection, Inspect = false };

    private sealed record CellColors(CellGrid<T> Grid, Option<Func<T, Option<Unicolour>>> Color, T Ground, Unicolour Ink) {
        internal static ImageSource Drawn(CellColors held) {
            FrozenDictionary<T, SKColorF> palette = held.Grid.Cells.Distinct().ToFrozenDictionary(static kind => kind,
                kind => held.Of(kind).Map(static color => color.ToSKColorF()).IfNone(SKColorF.Empty));
            SKColorF[] colors = [.. held.Grid.Cells.Select(kind => palette[kind])];
            Span<float> lanes = MemoryMarshal.Cast<SKColorF, float>(colors.AsSpan());
            using SpanOwner<Half> pixels = SpanOwner<Half>.Allocate(lanes.Length);
            TensorPrimitives.ConvertToHalf(lanes, pixels.Span);
            return new ImageSource.Still(SKImage.FromPixelCopy(
                new SKImageInfo(held.Grid.Columns, held.Grid.Rows, SKColorType.RgbaF16, SKAlphaType.Unpremul, SKColorSpace.CreateSrgb()), MemoryMarshal.AsBytes(pixels.Span)));
        }

        private Option<Unicolour> Of(T kind)
            => Color.Match(Some: color => color(kind), None: () => EqualityComparer<T>.Default.Equals(kind, Ground) ? None : Some(Ink));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class CellEditor {
    [Description("The plane of a drawing: columns across, rows down, one unit a square")]
    public static PlotPlane Plane<T>(CellGrid<T> grid, Factor aspect) where T : notnull {
        return new PlotPlane.Cartesian(Counted(0f, grid.Columns), Counted(int.Max(1, grid.Rows), 0f)) {
            FrameAspect = Factor.Validated((float)((double)grid.Columns * (float)aspect / int.Max(1, grid.Rows))).ToOption(),
        };

        static Axis Counted(float from, float to) => new Axis.Continuous(new AxisRange(from, to), Scale.Count.Notation);
    }
}
