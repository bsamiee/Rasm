using System.IO.Hashing;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;
using Rasm.Drafting.Sheets;
using Rasm.Drafting.Linework;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.States;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Viewport.Pages;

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

public sealed record FrameStyle(LineGroup Lines, ComponentRef<Layer> Layer, ComponentRef<DimensionStyle> Lettering) {
    public string Key { get; init; } = "sheet-frame";
}

public sealed record LayoutSheet(LayoutName Name, Sheet Sheet, Option<string> Description, Option<FrameStyle> Frame, Option<string> Printer);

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
                from held in SheetOf(doc, page, [sheet.Sheet.Size])
                from written in EditTransaction.Held(Kept(page), Written(page,
                    held.Exists(found => found.Orientation == sheet.Sheet.Orientation) ? None : Some(extent), sheet.Description, sheet.Printer))
                from framed in sheet.Frame.Traverse(style => Commits.Write(doc, Frame(doc, written, sheet.Sheet, style))).As()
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

    public static IO<Option<Sheet>> SheetOf(RhinoDoc doc, RhinoPageView page, Seq<SheetSize> sizes)
        => (from extent in Extent(page)
            from sheet in IO.lift(() => Sheet.Match(sizes, extent.Width, extent.Height, Quantities.From(doc.PageAbsoluteTolerance, doc.PageUnits)))
            select sheet).OnMainThread;

    public static IO<Option<string>> Zone(RhinoDoc doc, RhinoObject placed, Seq<SheetSize> sizes)
        => IO.lift(() => placed.Attributes.Space is ActiveSpace.PageSpace && doc.Views.Find(placed.Attributes.ViewportId) is RhinoPageView page ? Some(page) : None)
            .Bind(found => found.Traverse(page => SheetOf(doc, page, sizes)).As())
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
                Step.Set<RhinoPageView, double>(static view => view.PageWidth, static (view, width) => view.PageWidth = width, size.Width),
                Step.Set<RhinoPageView, double>(static view => view.PageHeight, static (view, height) => view.PageHeight = height, size.Height)))
            + description.Map(static text => Step.Set<RhinoPageView, string>(static view => view.Description, static (view, value) => view.Description = value, text)).ToSeq()
            + printer.Map(static name => Step.Set<RhinoPageView, string>(static view => view.PrinterName, static (view, value) => view.PrinterName = value, name)).ToSeq());

    // --- [GROUPS]

    public static IO<PageViewGroup> Ensure(RhinoDoc doc, LayoutGroup layout)
        => (from pages in IO.lift(() => Viewports.Pages(doc.Views.GetPageViews()).ToLookup(static page => page.PageName, StringComparer.OrdinalIgnoreCase))
            from members in IO.lift(() => (Conversions.Unique(layout.Members, identity),
                    layout.Members.Traverse(name => Optional(pages[name].FirstOrDefault()).ToFin(Fault.Of(RhinoReason.Missing, name))).As())
                .Apply(static (_, found) => found).As())
            from row in PageViewGroups.Table.Put(doc, layout.Name,
                layout.Description.Map(static text => Step.Set<PageViewGroup, string>(static held => held.Description,
                    static (held, value) => held.Description = value, text)).ToSeq())
            from assigned in PageViewGroups.Assign(doc, row.Id, members)
            select row).OnMainThread;

    // --- [FRAMES]

    private static IO<Unit> Frame(RhinoDoc doc, RhinoPageView page, Sheet sheet, FrameStyle style)
        => from layer in style.Layer.Find(doc.Layers)
           from lettering in style.Lettering.Find(doc.DimStyles)
           let units = doc.PageUnits
           let marks = sheet.Frame.Map(mark => mark switch {
               FrameMark.Stroke stroke => Stroked(PlotWeight.Of(style.Lines.Width(stroke.Weight)).ToHost(), stroke.Points.Map(point => Placed(units, point)).Strict()),
               FrameMark.Label label => Lettered(lettering, label.Text, Placed(units, label.Center), Quantities.As(label.Height, units)),
           }).Strict()
           let name = $"{style.Key} {ContentKeys.Of(style.Key, stream => marks.Fold(stream.Integer(layer.Index), static (held, mark) => mark.Fields(held))).Id:N}"
           from definition in Defined(doc, name, style.Key, layer.Index, marks.Map(static mark => mark.Shape))
           from present in new ObjectTarget.Lookup(objects => objects.FindByUserString(style.Key, "*", caseSensitive: true, searchGeometry: false, searchAttributes: true,
                   new ObjectEnumeratorSettings { SpaceFilter = ActiveSpace.PageSpace, ViewportFilter = page.MainViewport, HiddenObjects = true, LockedObjects = true }))
               .In(doc).Map(found => found.Map(mark => (Key: mark.Attributes.GetUserString(style.Key), mark.Id)).Strict())
           let retained = present.Find(mark => string.Equals(mark.Key, name, StringComparison.Ordinal))
           let stale = present.Filter(mark => !retained.Exists(keep => keep.Id == mark.Id)).Strict()
           from placed in unless(retained.IsSome,
               GeometryPair.WithAttributes(doc.CreateDefaultAttributes, None, attributes =>
                   EditStage.InPlace<ObjectAttributes>().Apply(attributes, [
                           Step.Set<ObjectAttributes, int>(static held => held.LayerIndex, static (held, index) => held.LayerIndex = index, layer.Index),
                           Step.Set<ObjectAttributes, ActiveSpace>(static held => held.Space, static (held, space) => held.Space = space, ActiveSpace.PageSpace),
                           Step.Set<ObjectAttributes, Guid>(static held => held.ViewportId, static (held, viewport) => held.ViewportId = viewport, page.MainViewport.Id)])
                       .Bind(staged => Instances.Place(doc, definition, [Transform.Identity], HashMap((style.Key, name)), Some(staged))))
                   .Map(static _ => unit)).As()
           from cleared in when(!stale.IsEmpty, ObjectEdits.Remove(doc, new ObjectTarget.Ids(stale.Map(static mark => mark.Id)),
               Prune.Delete, Some(ObjectModes.Ignored)).Map(unit)).As()
           from replaced in stale.Map(static mark => mark.Key).Distinct().Strict().MapM(key => Definitions.Find(doc, key)
               .Map(found => found.Filter(row => row.Id != definition && !row.IsReference).Map(static row => row.Id))).Bracket()
           let candidates = toHashSet(replaced.Somes())
           from purged in unless(candidates.IsEmpty, DefinitionGraph.Read(doc).Bind(graph =>
               graph.Removable(candidates, rewritten: []).IterM(id => Definitions.Remove(doc, id, Prune.Delete)))).As()
           select unit;

    private static IO<Guid> Defined(RhinoDoc doc, string name, string key, int layer, Seq<IO<(GeometryBase Geometry, Option<double> Weight)>> marks)
        => Definitions.Find(doc, name).Bind(found => found.Match(
            Some: static held => IO.pure(held.Id),
            None: () => marks.MapM(mark => from row in mark
                                           from attributes in Attributed(doc, layer, row.Weight)
                                           select new GeometryPair(row.Geometry, Some(attributes)))
                .Bind(members => Definitions.Add(doc, new DefinitionMetadata(name) { Description = key }, Point3d.Origin, members)))).Bracket();

    private static IO<ObjectAttributes> Attributed(RhinoDoc doc, int layer, Option<double> weight)
        => use(doc.CreateDefaultAttributes).Bind(held => EditStage.InPlace<ObjectAttributes>().Apply(held,
            Seq(Step.Set<ObjectAttributes, int>(static value => value.LayerIndex, static (value, index) => value.LayerIndex = index, layer))
            + weight.ToSeq().Bind(static stroke => Seq(
                Step.Set<ObjectAttributes, ObjectPlotWeightSource>(static value => value.PlotWeightSource,
                    static (value, source) => value.PlotWeightSource = source, ObjectPlotWeightSource.PlotWeightFromObject),
                Step.Set<ObjectAttributes, double>(static value => value.PlotWeight, static (value, plotted) => value.PlotWeight = plotted, stroke)))));

    private static (Func<XxHash128, XxHash128> Fields, IO<(GeometryBase Geometry, Option<double> Weight)> Shape) Stroked(double plotted, Seq<Point3d> points)
        => (stream => stream.Text(nameof(FrameMark.Stroke)).Number(plotted).Rows(points, static (held, point) => held.Number(point.X).Number(point.Y)),
            use(() => new PolylineCurve(points)).Map<(GeometryBase, Option<double>)>(curve => (curve, plotted)));

    private static (Func<XxHash128, XxHash128> Fields, IO<(GeometryBase Geometry, Option<double> Weight)> Shape) Lettered(
        DimensionStyle lettering, string text, Point3d center, double height)
        => (stream => stream.Text(nameof(FrameMark.Label)).Id(lettering.Id).Number(height).Text(text).Number(center.X).Number(center.Y),
            use(Calls.Of(() => TextEntity.Create(text, Plane.WorldXY with { Origin = center }, lettering, wrapped: false, rectWidth: 0, rotationRadians: 0)))
                .Bind(entity => EditStage.InPlace<TextEntity>().Apply(entity, [
                    Step.Set<TextEntity, TextJustification>(static held => held.Justification,
                        static (held, justified) => held.Justification = justified, TextJustification.MiddleCenter),
                    Step.Set<TextEntity, double>(static held => held.TextHeight, static (held, size) => held.TextHeight = size, height)]))
                .Map<(GeometryBase, Option<double>)>(static entity => (entity, None)));

    private static Point3d Placed(LengthUnit units, (UnitsNet.Length X, UnitsNet.Length Y) point) => new(Quantities.As(point.X, units), Quantities.As(point.Y, units), 0d);
}
