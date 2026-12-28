using System.ComponentModel;
using System.Globalization;
using System.IO.Hashing;
using Rasm.Drafting;
using Rasm.Drafting.Linework;
using Rasm.Drafting.Materials;
using Rasm.Drafting.Sheets;
using Rasm.RhinoCommon.Documents.Annotation;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.RhinoCommon.Units;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rasm.Unicode;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Display.Pages;

// --- [TYPES] ---------------------------------------------------------------------------

[ValidationError<Fault<RhinoReason>>]
[ValueObject<string>(EqualityComparisonOperators = OperatorsGeneration.DefaultWithKeyTypeOverloads, ComparisonOperators = OperatorsGeneration.DefaultWithKeyTypeOverloads)]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinalIgnoreCase, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinalIgnoreCase, string>]
public sealed partial class LayoutName {
    [MethodShape]
    public static Fin<LayoutName> Validated(string value) => TryCreate(value, out LayoutName? name, out Fault<RhinoReason>? fault) ? name : fault;

    static partial void ValidateFactoryArguments(ref Fault<RhinoReason>? validationError, ref string value)
        => validationError = string.IsNullOrWhiteSpace(value) ? Fault.Of(RhinoReason.Invalid, value) : null;
}

public sealed record MarkStyle(ComponentRef<Layer> Layer, ComponentRef<DimensionStyle> Lettering) {
    [Description("Marks drawn again under a key take the place of those drawn under it before")]
    public string Key { get; init; } = "sheet-frame";

    [Description("Fields of the page that stand for those of a title block, in place of the text its marks carry. SheetNumbers.Draw fills them in")]
    public HashMap<TitleField, FieldText> Fields { get; init; }
}

public sealed record LayoutSheet(LayoutName Name, Sheet Sheet, Option<string> Description, Option<MarkStyle> Frame, Option<string> Printer);

public sealed record LayoutGroup(LayoutName Name, Option<string> Description, Seq<LayoutName> Members);

public closed record LayoutSource {
    public sealed record Created(LayoutSheet Sheet) : LayoutSource;

    public sealed record Copy(RhinoPageView Page, LayoutName Name, bool Geometry = true) : LayoutSource;

    public sealed record Imported(FilePath File, Guid Page, LayoutName Name) : LayoutSource;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Layouts {

    // --- [PAGES]

    public static IO<RhinoPageView> Ensure(RhinoDoc doc, LayoutSource source)
        => EditTransaction.Run(edit => source switch {
            LayoutSource.Created { Sheet: var sheet } =>
                from units in IO.lift(() => doc.PageUnits)
                let size = sheet.Sheet.Extent
                let extent = (Width: Quantities.As(size.Width, units), Height: Quantities.As(size.Height, units))
                from valid in IO.lift(Fault.Unless(extent is { Width: > 0d and < double.PositiveInfinity, Height: > 0d and < double.PositiveInfinity },
                    RhinoReason.OutOfRange, extent))
                from page in Found(doc, sheet.Name, edit, Calls.Of(() => doc.Views.AddPageView(sheet.Name, extent.Width, extent.Height, setActive: false)))
                from held in SheetOf(doc, page, sheet.Sheet.Convention with { Sizes = [sheet.Sheet.Size] })
                from written in EditTransaction.Held(Kept(page), Written(page,
                    held.Exists(found => found.Orientation == sheet.Sheet.Orientation) ? None : Some(extent), sheet.Description, sheet.Printer))
                from framed in sheet.Frame.Traverse(style => Draw(doc, sheet.Sheet.Frame, style, Some(written))).As()
                select written,
            LayoutSource.Copy { Page: var page, Name: var name, Geometry: var geometry } => Found(doc, name, edit,
                IO.lift(() => Fault.Unless(Conversions.Serial(page.Document) == Some(doc.RuntimeSerialNumber), RhinoReason.Unsupported, page.RuntimeSerialNumber))
                >> Calls.Of(() => page.Duplicate(geometry)).Transferring(copy => IO.lift(() => {
                    copy.PageName = name;
                    return Fault.Unless(name == copy.PageName, RhinoReason.Declined, name).Map(_ => copy);
                }), Closed)),
            LayoutSource.Imported { File: var file, Page: var page, Name: var name } => Found(doc, name, edit,
                IO.lift(() => toHashSet(doc.Views.GetPageViews().Select(static held => held.RuntimeSerialNumber))).Transferring(
                    _ => Calls.Accepted(() => doc.Views.ImportPageView(file.To(), page, name))
                        >> IO.lift(() => Conversions.Required(Find(doc, name), subject: name)),
                    before => IO.lift(() => toSeq(doc.Views.GetPageViews()).Filter(held => !before.Contains(held.RuntimeSerialNumber)).Strict())
                        .Bind(static strays => Calls.Each(strays.Map(Closed)).Map(unit)))),
        });

    public static IO<(UnitsNet.Length Width, UnitsNet.Length Height)> Extent(RhinoPageView page)
        => IO.lift(() => {
            LengthUnit units = page.Document.PageUnits;
            return (Width: Quantities.From(page.PageWidth, units), Height: Quantities.From(page.PageHeight, units));
        }).OnMainThread;

    public static IO<Option<Sheet>> SheetOf(RhinoDoc doc, RhinoPageView page, DraftingConvention convention)
        => Extent(page).Bind(extent => IO.lift(() => convention.Match(extent.Width, extent.Height, Quantities.From(doc.PageAbsoluteTolerance, doc.PageUnits)))).OnMainThread;

    public static IO<Option<string>> Zone(RhinoDoc doc, RhinoObject placed, DraftingConvention convention)
        => IO.lift(() => placed.Attributes.Space is ActiveSpace.PageSpace && doc.Views.Find(placed.Attributes.ViewportId) is RhinoPageView page ? Some(page) : None)
            .Bind(found => found.Traverse(page => SheetOf(doc, page, convention)).As())
            .Bind(found => IO.lift(() =>
                from sheet in found.Bind(static held => held)
                from center in Conversions.Present(placed.Geometry.GetBoundingBox(accurate: true)).Map(static box => box.Center)
                from zone in sheet.Locate(Quantities.From(center.X, doc.PageUnits), Quantities.From(center.Y, doc.PageUnits))
                select zone)).OnMainThread;

    public static IO<Unit> Arrange(Seq<RhinoPageView> pages)
        => pages.Head.Match(Some: first => (from doc in Calls.Of(() => first.Document)
                                            from ordered in IO.lift(() => Conversions.Unique(pages, static page => page.RuntimeSerialNumber))
                                            from local in IO.lift(Fault.Unless(ordered.ForAll(page => Conversions.Serial(page.Document) == Some(doc.RuntimeSerialNumber)),
                                                RhinoReason.Mismatched, ordered.Map(static page => page.RuntimeSerialNumber)))
                                            from moved in Reorder(doc, ordered.Map(static page => page.MainViewport.Id),
                                                ordered.Min(static page => page.PageNumber))
                                            select moved).OnMainThread,
            None: static () => unitIO);

    public static IO<Unit> Reorder(RhinoDoc doc, Seq<Guid> layouts, int index)
        => (from current in IO.lift(() => Order(doc))
            from ids in IO.lift(Conversions.Unique(layouts, identity))
            let chosen = toHashSet(ids)
            let remaining = current.Filter(id => !chosen.Contains(id)).Strict()
            from local in IO.lift(Fault.Unless(current.Count - remaining.Count == ids.Count, RhinoReason.Missing, ids))
            from position in IO.lift(Fault.Unless(index >= 0 && index <= remaining.Count, RhinoReason.OutOfRange, index))
            let order = remaining.Take(index) + ids + remaining.Skip(index)
            from written in unless(order == current, UndoRecords.Write(doc, nameof(Reorder), IO.pure(current),
                wanted => IO.lift(() => Order(doc)).Bind(before => new DocumentHold(Positioned(doc, before)).OrRevert(Positioned(doc, wanted))), order)).As()
            select written).OnMainThread;

    private static Seq<Guid> Order(RhinoDoc doc) => Viewports.Pages(doc.Views.GetPageViews()).Map(static page => page.MainViewport.Id).Strict();

    private static IO<Unit> Positioned(RhinoDoc doc, Seq<Guid> layouts)
        => from pages in IO.lift(() => layouts.Traverse(id => Optional(doc.Views.Find(id) as RhinoPageView).ToFin(Fault.Of(RhinoReason.Missing, id))).As())
           from moved in pages.Map((page, index) => (Page: page, Index: index)).IterM(row =>
               unless(row.Page.PageNumber == row.Index, IO.lift(() => { row.Page.PageNumber = row.Index; })).As())
           from ordered in IO.lift(() => Fault.Unless(Order(doc).Take(layouts.Count) == layouts, RhinoReason.Declined, layouts))
           select ordered;

    private static IO<RhinoPageView> Found(RhinoDoc doc, LayoutName name, EditTransaction edit, IO<RhinoPageView> made)
        => IO.lift(() => Find(doc, name)).Bind(found => found.Match(Some: IO.pure, None: () => edit.Apply(made, Closed)));

    private static Option<RhinoPageView> Find(RhinoDoc doc, LayoutName name) => Optional(doc.Views.GetPageViews().Where(page => name == page.PageName).MinBy(static page => page.PageNumber));

    private static IO<Unit> Closed(RhinoPageView page) => Calls.Accepted(page.Close);

    private static IO<DocumentHold> Kept(RhinoPageView page)
        => IO.lift(() => new DocumentHold(Written(page, Some((page.PageWidth, page.PageHeight)),
            Some(Conversions.Unset(Optional(page.Description))), Some(Conversions.Unset(Optional(page.PrinterName)))).Map(static _ => unit)));

    private static IO<RhinoPageView> Written(RhinoPageView page, Option<(double Width, double Height)> extent, Option<string> description, Option<string> printer)
        => EditStage.InPlace<RhinoPageView>().Apply(page,
            extent.ToSeq().Bind(static size => Seq(
                Step.Set(static (RhinoPageView view) => view.PageWidth, size.Width),
                Step.Set(static (RhinoPageView view) => view.PageHeight, size.Height)))
            + description.Map(static text => Step.Set(static (RhinoPageView view) => view.Description, text)).ToSeq()
            + printer.Map(static name => Step.Set(static (RhinoPageView view) => view.PrinterName, name)).ToSeq());

    // --- [GROUPS]

    public static IO<PageViewGroup> Ensure(RhinoDoc doc, LayoutGroup layout)
        => (from pages in IO.lift(() => Viewports.Pages(doc.Views.GetPageViews()).ToLookup(static page => page.PageName, StringComparer.OrdinalIgnoreCase))
            from members in IO.lift(() => (Conversions.Unique(layout.Members, identity),
                    layout.Members.Traverse(name => Optional(pages[name].FirstOrDefault()).ToFin(Fault.Of(RhinoReason.Missing, name))).As())
                .Apply(static (_, found) => found).As())
            from row in PageViewGroups.Table.Put(doc, new ComponentRef<PageViewGroup>(layout.Name),
                layout.Description.Map(static text => Step.Set(static (PageViewGroup held) => held.Description, text)).ToSeq())
            from assigned in PageViewGroups.Assign(doc, row.Id, members)
            select row).OnMainThread;

    // --- [MARKS]

    [Description("What the details of a page show of the materials of the practice, with samples at their scales, for a legend. A cut counts by its section style, hatched or not")]
    public static IO<Seq<(string Name, DrawingMarks Sample)>> Key(RhinoDoc doc, RhinoPageView page, Sheet sheet)
        => (from details in Details.Read(new DetailSource.Page(page))
            let scales = details.Choose(static detail => detail.State.Scale).Strict()
            from shown in details.MapM(detail => Details.Seen(doc, detail.Id).Map(seen => detail.State.Scale.ToSeq().Bind(scale => sheet.Convention.Materials
                .Filter(material => seen.SectionStyles.Exists(name => SectionStyles.Table.Names.Equals(name, material.Name))
                    || seen.Hatches.Exists(hatch => scales.Exists(at => HatchPatterns.Table.Names.Equals(hatch.Pattern.Name, HatchPatterns.Name(material, at)))))
                .Map(material => material.Key(sheet.At(scale)))).Strict()))
            select shown.Flatten()).Bracket().OnMainThread;

    [Description("Marks as objects of Rhino in one block, on a page or, without one, in the model at the size you state them. Pens and hatches keep their size on paper in both")]
    public static IO<Unit> Draw(RhinoDoc doc, DrawingMarks marks, MarkStyle style, Option<RhinoPageView> page = default)
        => Commits.Write(doc,
            from layer in style.Layer.Find(doc.Layers)
            from lettering in style.Lettering.Find(doc.DimStyles)
            let space = page.IsSome ? ActiveSpace.PageSpace : ActiveSpace.ModelSpace
            let shown = Worded(marks, page.IsSome ? style.Fields : [])
            let name = $"{style.Key} {ContentKeys.Of(style.Key, stream => Hashed(stream.Integer(layer.Index).Id(lettering.Id), shown)).Id:N}"
            from definition in Definition(doc, new DefinitionMetadata(name) { Description = style.Key }, shown, page.IsSome, layer, lettering)
            from present in new ObjectTarget.Lookup(objects => {
                ObjectEnumeratorSettings settings = new() { SpaceFilter = space, HiddenObjects = true, LockedObjects = true };
                _ = page.Iter(held => settings.ViewportFilter = held.MainViewport);
                return objects.FindByUserString(style.Key, "*", caseSensitive: true, searchGeometry: false, searchAttributes: true, settings);
            }).In(doc).Map(found => found.Map(mark => (Key: mark.Attributes.GetUserString(style.Key), mark.Id)).Strict())
            let retained = present.Find(mark => string.Equals(mark.Key, name, StringComparison.Ordinal))
            let stale = present.Filter(mark => !retained.Exists(keep => keep.Id == mark.Id)).Strict()
            from placed in unless(retained.IsSome,
                GeometryPair.WithAttributes(doc.CreateDefaultAttributes, None, attributes =>
                    EditStage.InPlace<ObjectAttributes>().Apply(attributes, Seq(
                            Step.Set(static (ObjectAttributes held) => held.LayerIndex, layer.Index),
                            Step.Set(static (ObjectAttributes held) => held.Space, space))
                            + page.Map(static held => Step.Set(static (ObjectAttributes worn) => worn.ViewportId, held.MainViewport.Id)).ToSeq())
                        .Bind(staged => Instances.Place(doc, definition, [Transform.Identity], HashMap((style.Key, name)), Some(staged))))
                    .Map(static _ => unit)).As()
            from cleared in when(!stale.IsEmpty, ObjectEdits.Remove(doc, new ObjectTarget.Ids(stale.Map(static mark => mark.Id)),
                Prune.Delete, Some(ObjectModes.Ignored)).Map(unit)).As()
            from replaced in stale.Map(static mark => mark.Key).Distinct().Strict().MapM(key => Definitions.Find(doc, key)
                .Map(found => found.Filter(row => row.Id != definition && !row.IsReference).Map(static row => row.Id))).Bracket()
            let candidates = toHashSet(replaced.Somes())
            from purged in unless(candidates.IsEmpty, DefinitionGraph.Read(doc).Bind(graph =>
                graph.Removable(candidates, rewritten: []).IterM(id => Definitions.Remove(doc, id, Prune.Delete)))).As()
            select unit);

    private static DrawingMarks Worded(DrawingMarks marks, HashMap<TitleField, FieldText> fields)
        => marks with {
            Labels = marks.Labels.Choose(label => (label.Field.Bind(fields.Find).Map(static field => field.Formula)
                || Conversions.Present(label.Text).Map(static text => VisualOrder.Of(text, CultureInfo.InvariantCulture))).Map(text => label with { Text = text })).Strict(),
        };

    private static XxHash128 Hashed(XxHash128 stream, DrawingMarks marks)
        => stream.Rows(marks.Strokes, static (held, stroke) => Outlined(
                held.Text(stroke.Style.Type.Key).Integer(stroke.Style.Rounded ? 1 : 0).Number(Millimeters(stroke.Style.Width.Width)).Number(Ink(stroke.Style)), stroke.Points))
            .Rows(marks.Labels, static (held, label) => Outlined(held.Text(label.Text).Number(Millimeters(label.Height)).Integer((int)label.Anchor), [label.At]))
            .Rows(marks.Fills, static (held, area) => Hashed(held, area.Fill).Rows(area.Outlines, Outlined));

    private static XxHash128 Hashed(XxHash128 stream, HatchFill fill)
        => fill switch {
            HatchFill.Tinted tint => stream.Text(nameof(HatchFill.Tinted)).Number(tint.Screening.DecimalFractions.ToDouble()),
            HatchFill.Lined lined => stream.Text(nameof(HatchFill.Lined)).Integer(lined.TrueSize ? 1 : 0).Number(lined.Pen.Map(static pen => Millimeters(pen.Width)).IfNone(0d))
                .Rows(lined.Families, static (held, family) => Outlined(held.Number(family.Angle.Radians.ToDouble()), [family.Origin, family.Step])
                    .Rows(family.Dashes, static (row, dash) => row.Number(Millimeters(dash)))),
            HatchFill.Spanning => stream.Text(nameof(HatchFill.Spanning)),
        };

    private static XxHash128 Outlined(XxHash128 stream, Seq<(UnitsNet.Length X, UnitsNet.Length Y)> points)
        => stream.Rows(points, static (held, point) => held.Number(Millimeters(point.X)).Number(Millimeters(point.Y)));

    private static double Millimeters(UnitsNet.Length length) => length.Millimeters.ToDouble();

    private static double Ink(StrokeStyle style) => (style.Screening.DecimalFractions * (1 - style.Transparency.DecimalFractions)).ToDouble();

    private static IO<Guid> Definition(RhinoDoc doc, DefinitionMetadata metadata, DrawingMarks marks, bool onPage, Layer layer, DimensionStyle lettering) {
        (LengthUnit units, double tolerance) = onPage ? (doc.PageUnits, doc.PageAbsoluteTolerance) : (doc.ModelUnits, doc.ModelAbsoluteTolerance);
        return Definitions.Find(doc, metadata.Name).Bind(found => found.Match(Some: static row => IO.pure(row.Id), None: Added)).Bracket();

        IO<Guid> Added()
            => from fills in marks.Fills.MapM(area => Filled(area.Fill, area.Outlines))
               from strokes in marks.Strokes.MapM(stroke => Stroked(stroke.Style, stroke.Points))
               from labels in marks.Labels.MapM(Lettered)
               from id in Definitions.Add(doc, metadata, Point3d.Origin, fills.Flatten() + strokes + labels)
               select id;

        IO<GeometryPair> Stroked(StrokeStyle style, Seq<(UnitsNet.Length X, UnitsNet.Length Y)> points)
            => from curve in Drawn(points)
               from stroked in Linetypes.Worn(doc, style)
               let fitted = onPage ? style.FitScale(Quantities.From(curve.GetLength(), units), closed: curve.IsClosed).Map(static factor => factor.ToDouble()) : None
               from worn in Dressed(Ink(style), stroked.Add(Step.Set(static (ObjectAttributes held) => held.LinetypePatternScale, fitted.IfNone(1d))))
               select new GeometryPair(curve, Some(worn));

        IO<Seq<GeometryPair>> Filled(HatchFill fill, Seq<Seq<(UnitsNet.Length X, UnitsNet.Length Y)>> outlines)
            => from boundaries in outlines.MapM(Drawn)
               from pattern in fill is HatchFill.Tinted
                   ? use(static () => HatchPattern.Defaults.Solid).Bind(solid => HatchPatterns.FromDefaults(doc, solid.Name)).Bracket()
                   : IO.lift(HatchPatterns.Standard($"{nameof(Hatch)} {ContentKeys.Of(nameof(Hatch), stream => Hashed(stream, fill)).Id:N}", fill).ToFin(Fault.Of(RhinoReason.Unsupported, fill)))
                       .Bind(row => HatchPatterns.Table.Put(doc, row.Key, row.Edits)).Map(static row => row.Index)
               from hatches in Scopes.Acquired(Calls.Many(() => Hatch.Create(boundaries, pattern, 0d, 1d, tolerance)))
               from worn in fill switch {
                   HatchFill.Lined { Pen: var pen } => pen.Traverse(width => Linetypes.Worn(doc, width)).As().Bind(held => Dressed(1d, held.IfNone([]))),
                   HatchFill.Tinted { Screening: var screening } => Dressed(screening.DecimalFractions.ToDouble(), []),
                   HatchFill.Spanning => Dressed(1d, []),
               }
               select hatches.Map(hatch => new GeometryPair(hatch, Some(worn)));

        IO<GeometryPair> Lettered(DrawingLabel label)
            => from entity in use(Calls.Of(() => TextEntity.Create(label.Text, Plane.WorldXY with { Origin = Placed(label.At) }, lettering,
                   wrapped: false, rectWidth: 0, rotationRadians: 0)))
               from written in EditStage.InPlace<TextEntity>().Apply(entity, [
                   Step.Set(static (TextEntity held) => held.Justification, label.Anchor switch {
                       LabelAnchor.Center => TextJustification.MiddleCenter,
                       LabelAnchor.Left => TextJustification.MiddleLeft,
                       LabelAnchor.Right => TextJustification.MiddleRight,
                   }),
                   Step.Set(static (TextEntity held) => held.TextHeight, Quantities.As(label.Height, units)),
                   Step.Set(static (TextEntity held) => held.DimensionScale, 1d)])
               from worn in Dressed(1d, [])
               select new GeometryPair(entity, Some(worn));

        IO<PolylineCurve> Drawn(Seq<(UnitsNet.Length X, UnitsNet.Length Y)> points) => use(() => new PolylineCurve(points.Map(Placed)));

        Point3d Placed((UnitsNet.Length X, UnitsNet.Length Y) at) => new(Quantities.As(at.X, units), Quantities.As(at.Y, units), 0d);

        IO<ObjectAttributes> Dressed(double ink, Seq<Step<ObjectAttributes>> further)
            => use(doc.CreateDefaultAttributes).Bind(held => EditStage.InPlace<ObjectAttributes>().Apply(held,
                Step.Set(static (ObjectAttributes worn) => worn.LayerIndex, layer.Index).Cons(further)
                + (ink < 1d
                    ? Seq(
                        Step.Set(static (ObjectAttributes worn) => worn.ColorSource, ObjectColorSource.ColorFromObject),
                        Step.Set(static (ObjectAttributes worn) => worn.ObjectColor, Screened(layer.Color, ink)),
                        Step.Set(static (ObjectAttributes worn) => worn.PlotColorSource, ObjectPlotColorSource.PlotColorFromObject),
                        Step.Set(static (ObjectAttributes worn) => worn.PlotColor, Screened(Conversions.Present(layer.PlotColor).IfNone(layer.Color), ink)))
                    : [])));

        static System.Drawing.Color Screened(System.Drawing.Color color, double ink) {
            return System.Drawing.Color.FromArgb(Toned(color.R), Toned(color.G), Toned(color.B));

            int Toned(byte part) => byte.MaxValue - (int)double.Round((byte.MaxValue - part) * ink, MidpointRounding.ToEven);
        }
    }
}
