using System.Numerics;
using Arches.Viewport;
using Arches.Viewport.Drawing;
using Arches.Walls;
using Rasm.Drafting;
using Rasm.Drafting.Annotation;
using Rasm.Drafting.Linework;
using Rasm.Drafting.Sheets;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Masonry;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Display.Pages;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.RhinoCommon.PlugIns.Commands;
using Rasm.RhinoCommon.PlugIns.Notices;
using Rasm.RhinoCommon.Units;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;

namespace Arches;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record DrawingOutput(int Scale = 50);

// --- [COMPOSITION] ---------------------------------------------------------------------

internal static class ArchDrawing {
    private const string LayerName = "Setting out";

    public static CommandDefinition Definition { get; } = CommandDefinition.Of(nameof(ArchDrawing), new DrawingOutput(), static (run, output) =>
        from ids in run.Ask(ArchEditing.Arches(run))
        from asked in output.Read
        from scale in IO.lift(DrawingScale.FromTerms(1, asked.Scale))
        from units in DocumentUnits.Read(run.Document)
        from sheets in run.Commit("Draw arches on a sheet", ids.MapM(id => Drawn(run.Document, units, scale, id)))
        from told in Notice.Tell(LocalText.Of("On the layout {0} at {1}. Run the command again after a change", string.Join(", ", sheets.Map(static name => (string)name)), scale).Local)
        select unit, options: [Property.Of(static (DrawingOutput output) => output.Scale) with {
            Name = "Scale 1 to",
            Domain = static _ => new Domain<int>.Measured(Scale.Count.Within(DrawingScale.Full.ModelPerPaper,
                DraftingConvention.Published.Max(static practice => practice.Scales.Smallest.ModelPerPaper))),
        }]) with {
        Presentation = new(nameof(ArchDrawing)) {
            Caption = "Drawing", Help = "Put arches on a sheet to scale, with centers, radii and course heights", Icon = ArchesPlugIn.Icon("Drawing"),
        },
    };

    private static IO<LayoutName> Drawn(RhinoDoc doc, DocumentUnits units, DrawingScale scale, Guid id) {
        string key = $"{nameof(Arch)} {id:N}";
        return from arch in IO.lift(() => Conversions.Required(doc.Objects.FindId(id), subject: id).Bind(static owner => ArchObjects.Definition.State(owner))
                   .Map(held => WallOpening.Current(doc, id, held))).OnMainThread
               from laid in IO.lift(() => Laid(units, scale, arch))
               from earlier in ObjectTarget.UserString(key).In(doc)
               from name in IO.lift(() => LayoutName.Validated(earlier.Choose(mark => Optional(doc.Views.Find(mark.Attributes.ViewportId) as RhinoPageView)).Head
                   .Map(static page => page.PageName).IfNone(() => ArchState.Titled(arch.Shape).Unused(taken =>
                       doc.Views.GetPageViews().Any(page => StringComparer.OrdinalIgnoreCase.Equals(page.PageName, taken)))))).OnMainThread
               from layer in Layers.Table.Put(doc, LayerName, [])
               from lettering in DimensionStyles.Table.Current(doc)
               let style = new MarkStyle(layer.Id, lettering.Id)
               from page in Layouts.Ensure(doc, new LayoutSource.Created(new LayoutSheet(name, laid.Sheet, None, Some(style), None)))
               from drawn in Layouts.Draw(doc, laid.Marks, style with { Key = key }, Some(page))
               from shown in Viewports.Focus(doc).Write(page.MainViewport.Id)
               select name;
    }

    internal static Seq<(Arch Bay, Seq<ArchStone> Stones, int Count)> Elevations(Arch arch, double tolerance)
        => toSeq(ArchGeometry.Shown(arch).GroupBy(row => (row.Bay.Shape, row.Bay.Ring, row.Bay.Stilt, row.Bay.Ends,
            Span: double.Round(row.Bay.Length / tolerance, MidpointRounding.ToEven),
            Springer: row.Stones.Find(static stone => stone.Unit.Kind.Is(UnitKind.Springer)).Map(static stone => stone.Unit.Face)))
            .Select(static alike => {
                (Arch bay, Seq<ArchStone> stones) = alike.First();
                return (bay, stones, alike.Count());
            })).Strict();

    private static Fin<(Sheet Sheet, DrawingMarks Marks)> Laid(DocumentUnits units, DrawingScale scale, Arch arch) {
        DraftingConvention practice = units.Length.IsCustomary.IfNone(noneValue: false) ? DraftingConvention.Ncs : DraftingConvention.Iso;
        Seq<(Arch Bay, Seq<ArchStone> Stones, int Count)> elevations = Elevations(arch, units.Tolerances.Absolute);
        return toSeq(practice.Sizes.OrderBy(static size => size.Area)).Choose(size => {
            StyleMetrics style = new(size, scale, practice);
            DrawingMarks marks = elevations.Map(row => Elevation(units, style, row.Bay, row.Stones, row.Count))
                .Fold(DrawingMarks.Empty, (row, next) => (from before in row.Bounds
                                                          from own in next.Bounds
                                                          select row + next.Moved(before.Right - own.Left + 4 * style.TitleHeight, UnitsNet.Length.Zero)).IfNone(next));
            return from box in marks.Bounds
                   from sheet in Seq(SheetOrientation.Landscape, SheetOrientation.Portrait).Map(way => new Sheet(size, way, practice))
                       .Find(sheet => box.Width <= sheet.DrawingSpace.Width && box.Height + 4 * style.TitleHeight <= sheet.DrawingSpace.Height)
                   let space = sheet.DrawingSpace
                   select (Sheet: sheet, Marks: marks.Moved(space.Center.X - box.Center.X, space.Center.Y - box.Center.Y) + new DrawingMarks(Labels: [new(
                       LocalText.Of("Scale {0}", practice.Scales.Notation(scale).IfNone(scale.ToString)).Local,
                       (space.Right - style.TitleHeight, space.Bottom + style.TitleHeight), style.TitleHeight, LabelAnchor.Right)]));
        }).Head.ToFin(Fault.Of(ArchReason.SheetSmall, scale));
    }

    private static DrawingMarks Elevation(DocumentUnits units, StyleMetrics style, Arch arch, Seq<ArchStone> stones, int count) {
        double size = style.Scale.ToPaper(Quantities.From(arch.Length, units.Length)).Millimeters.ToDouble();
        (double turn, double letter) = (double.CopySign(1d, arch.Shape.Rise), style.Height.Millimeters.ToDouble() / size);
        UnitsNet.Length first = style.Dimensions.FirstOffset;
        Seq<Complex> contour = arch.Envelope;
        double edge = contour.Map(static at => double.Abs(at.Real)).Max(0.5d);
        double top = contour.Map(static at => at.Imaginary).Max(0d);
        Seq<Mark> marks = arch.Shape.Marks(arch.Section);
        Seq<CompassStroke> strokes = arch.Shape.Compass().Filter(static stroke => !stroke.Arc.IsLine).Strict();
        Seq<(Complex At, string Named)> centers = toSeq((strokes.Filter(static stroke => stroke.CenterInReach).Map(stroke => (At: stroke.Arc.Center, Named: Said(stroke.Arc.Radius)))
            + marks.Choose(static mark => mark is Mark.Point { At: var at } ? mark.Subject.Map(subject => (At: at, Named: LocalText.Of(GuideDrawing.Said(subject)).Local)) : None))
            .DistinctBy(static center => center.At)).Strict();

        Seq<double> levels = toSeq(Seq(arch.Floor, -arch.Shape.Slope / 2d, arch.Shape.Slope / 2d, arch.Shape.Profile.Rise, top).Order());
        DrawingMarks drawn = new DrawingMarks([
                .. stones.Map(stone => Line(LineRole.MaterialBoundary, stone.Face)),
                Line(LineRole.Outline, contour),
                Line(LineRole.Center, [new(-edge - letter, (-edge - letter) * arch.Shape.Slope), new(edge + letter, (edge + letter) * arch.Shape.Slope)]),
                Line(LineRole.Center, [new(0d, arch.Floor), new(0d, top + letter)]),
                .. marks.Filter(static mark => !mark.Minor).Bind(Guides),
                .. centers.Bind(static center => Sides(center.At)).Bind(at => Seq(
                    Line(LineRole.Dimension, [at - letter, at + letter]), Line(LineRole.Dimension, [at - letter * Complex.ImaginaryOne, at + letter * Complex.ImaginaryOne]))),
            ], centers.Map((center, index) => Sides(center.At).Map(at => new DrawingLabel(Numbered(index), Placed(at + new Complex(letter, turn * letter)), style.Height, LabelAnchor.Left))).Flatten())
            + strokes.Filter(static stroke => stroke.Enclosing || !stroke.FrontEnds.IsEmpty).Map(stroke => {
                Complex middle = stroke.Arc.At(0.5d);
                return style.Radius(Placed(stroke.CenterInReach ? stroke.Arc.Center : middle + 0.4d * (stroke.Arc.Center - middle) / stroke.Arc.Radius), Placed(middle), $"R {Said(stroke.Arc.Radius)}");
            }).Fold()
            + levels.Zip(levels.Tail).Filter(static pair => pair.Second - pair.First > ArchProfile.Tolerance)
                .Map(pair => style.Dimension(Placed(new(edge, pair.Second)), Placed(new(edge, pair.First)), first * turn, Said(pair.Second - pair.First))).Fold()
            + style.Dimension(Placed(new(-0.5d, arch.Floor)), Placed(new(0.5d, arch.Floor)), first * -turn, Said(1d))
            + Courses();
        return drawn.Bounds.Map(box => drawn + Described(box)).IfNone(drawn);

        string Said(double share) => units.Format(share * arch.Length);

        string Numbered(int index) => LocalText.Culture.Figure(index + 1);

        (UnitsNet.Length X, UnitsNet.Length Y) Placed(Complex at)
            => (UnitsNet.Length.FromMillimeters(size * at.Real), UnitsNet.Length.FromMillimeters(size * turn * (at.Imaginary - arch.Floor)));

        (StrokeStyle Style, Seq<(UnitsNet.Length X, UnitsNet.Length Y)> Points) Line(LineRole role, Seq<Complex> points) => (style.Lines.Stroke(role), points.Map(Placed).Strict());

        Seq<(StrokeStyle Style, Seq<(UnitsNet.Length X, UnitsNet.Length Y)> Points)> Guides(Mark mark)
            => mark is Mark.Trace { Through: var points } ? (mark.Whole ? Seq(1d) : Seq(1d, -1d)).Map(side => Line(mark.Line switch {
                MarkLine.Struck => LineRole.Dimension,
                MarkLine.Guide => LineRole.Hidden,
                MarkLine.Extension => LineRole.Phantom,
                MarkLine.Chain => LineRole.Excluded,
            }, points.Map(at => GuideDrawing.Reflect(at, side)))) : [];

        DrawingMarks Courses() {
            Seq<double> beds = toSeq((stones.Filter(static stone => stone.Unit.Address.Course < 0).Map(static stone => stone.Face.Map(static at => at.Imaginary).Max(double.NegativeInfinity))
                + arch.Section.Map(static section => section.Beds.Filter(along => section.Shape.Slope is not 0d || along <= 1d).Map(along => section.Inner(along).Imaginary)).IfNone([]))
                .Filter(at => at - arch.Floor > ArchProfile.Tolerance).Distinct().Order()).Strict();
            double rod = -edge - first.Millimeters.ToDouble() / size;
            return beds.Last.Map(last => new DrawingMarks(
                Line(LineRole.Dimension, [new(rod, arch.Floor), new(rod, last)]).Cons(arch.Floor.Cons(beds).Map(at => Line(LineRole.Dimension, [new(rod - letter, at), new(rod, at)]))),
                beds.Fold(Seq<double>(), (named, at) => named.Last.ForAll(before => at - before >= 1.4d * letter) ? named.Add(at) : named)
                    .Map(at => new DrawingLabel(Said(at - arch.Floor), Placed(new(rod - 1.5d * letter, at)), style.Height, LabelAnchor.Right))
                    .Add(new(LocalText.Of("Heights of the beds").Local, Placed(new(rod, last + 2d * letter)), style.Height, LabelAnchor.Right)))).IfNone(DrawingMarks.Empty);
        }

        DrawingMarks Described(SheetBounds box) {
            Seq<Seq<string>> rows = arch.Ring.Map(ring => Seq(LocalText.Of("{0} stones, {1} deep into the wall", LocalText.Culture.Figure(ring.Count), units.Format(ring.Depth)).Local)
                    + (ring.Joint > 0d ? Seq(LocalText.Of("Joints of {0}", units.Format(ring.Joint)).Local) : [])).IfNone([])
                .Add(LocalText.Of(count is 1 ? "One arch" : "{0} arches alike", LocalText.Culture.Figure(count)).Local).Map(static line => Seq(line))
                + (centers.IsEmpty ? [] : Seq("Center", "Radius", "From the middle", "Above the feet").Map(static heading => LocalText.Of(heading).Local)
                    .Cons(centers.Map((center, index) => Seq(Numbered(index), center.Named, Said(double.Abs(center.At.Real)), Said(center.At.Imaginary)))));
            UnitsNet.Length under = box.Bottom - 2 * style.TitleHeight;
            return new(Labels: new DrawingLabel(ArchState.Titled(arch.Shape), (box.Left, under), style.TitleHeight, LabelAnchor.Left).Cons(rows.Map((row, line) => row.Zip(Seq(0, 7, 16, 28))
                .Map(cell => new DrawingLabel(cell.First, (box.Left + cell.Second * style.Height, under - style.TitleHeight - (line + 1) * style.BaselineSpacing), style.Height, LabelAnchor.Left))).Flatten()));
        }
    }

    private static Seq<Complex> Sides(Complex at) => GuideDrawing.OnAxis(at) ? [at] : [at, GuideDrawing.Reflect(at, -1d)];
}
