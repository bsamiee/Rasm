using System.Collections.Generic;
using System.Globalization;
using System.IO.Hashing;
using LanguageExt.ClassInstances;
using Rasm.Drafting;
using Rasm.RhinoCommon.Document.Tables;
using Rasm.RhinoCommon.Document.Units;
using NodaTime.Text;
using Rasm.RhinoCommon.Persistence;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;
using SuperLinq;
using UnitsNet;

namespace Rasm.RhinoCommon.Viewport.Pages;

// --- [MODELS] --------------------------------------------------------------------------

[ValueObject<string>(SkipFactoryMethods = true, EqualityComparisonOperators = OperatorsGeneration.DefaultWithKeyTypeOverloads, ComparisonOperators = OperatorsGeneration.DefaultWithKeyTypeOverloads)]
[KeyMemberEqualityComparer<ComparerAccessors.StringOrdinalIgnoreCase, string>]
[KeyMemberComparer<ComparerAccessors.StringOrdinalIgnoreCase, string>]
public sealed partial class LayoutName {
    public static Fin<LayoutName> Validated(string value) => Fault.Unless(!string.IsNullOrWhiteSpace(value), RhinoReason.Invalid, value).Map(_ => new LayoutName(value));
}

public sealed record FrameStyle(LineGroup Lines, ComponentRef<Layer> Layer, ComponentRef<DimensionStyle> Lettering);

public sealed record LayoutSheet(LayoutName Name, Sheet Sheet, Option<string> Description, Option<FrameStyle> Frame, Option<string> Printer);

public sealed record LayoutGroup(LayoutName Name, Option<string> Description, Seq<LayoutName> Members);

internal sealed record DrawnMark(Func<XxHash128, XxHash128> Fields, Option<double> PlotWeight, Func<Fin<GeometryBase>> Shape);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Layouts {

    // --- [SHEETS]

    public static IO<RhinoPageView> Ensure(RhinoDoc doc, LayoutSheet sheet)
        => from extent in IO.lift(() => (Width: Quantities.As(sheet.Sheet.Extent.Width, doc.PageUnits), Height: Quantities.As(sheet.Sheet.Extent.Height, doc.PageUnits)))
           from page in Find(doc, sheet.Name).Match(Some: IO.pure, None: () => Products.Of(() => doc.Views.AddPageView(sheet.Name, extent.Width, extent.Height, setActive: false)))
           from held in SheetOf(doc, page, [sheet.Sheet.Size])
           from sized in unless(held.Exists(found => found.Orientation == sheet.Sheet.Orientation), IO.lift(() => { (page.PageWidth, page.PageHeight) = extent; })).As()
           from described in IO.lift(() => sheet.Description.Iter(text => Update(page.Description, text, value => page.Description = value)))
           from printed in IO.lift(() => sheet.Printer.Iter(name => Update(page.PrinterName, name, value => page.PrinterName = value)))
           from framed in sheet.Frame.Traverse(style => Frame(doc, page, sheet.Sheet, style)).As()
           select page;

    public static IO<Option<Sheet>> SheetOf(RhinoDoc doc, RhinoPageView page, Seq<SheetSize> sizes)
        => IO.lift(() => Sheet.Match(sizes, Quantities.From(page.PageWidth, doc.PageUnits), Quantities.From(page.PageHeight, doc.PageUnits), Quantities.From(doc.PageAbsoluteTolerance, doc.PageUnits)));

    public static IO<RhinoPageView> Duplicate(RhinoPageView page, LayoutName name, bool duplicatePageGeometry)
        => from copy in Products.Of(() => page.Duplicate(duplicatePageGeometry))
           from named in IO.lift(() => copy.PageName = name)
           select copy;

    private static Option<RhinoPageView> Find(RhinoDoc doc, LayoutName name)
        => Viewports.Pages(doc.Views.GetPageViews().Where(page => name == page.PageName)).Head;

    private static Unit Update<T>(T held, T wanted, Action<T> write)
        => EqualityComparer<T>.Default.Equals(held, wanted) ? unit : fun(write)(wanted);

    // --- [TITLES]

    public static IO<Unit> Title(RhinoDoc doc, RhinoPageView page, DraftingConvention convention, HashMap<TitleField, TitleSource> sources, HashMap<TitleField, string> entries)
        => from block in IO.lift(TitleBlock.Validated(toSeq(sources.Filter(static source => source.Key.IsSome).Keys), convention.Revisions, entries))
           from written in toSeq(sources.Filter((field, _) => entries.ContainsKey(field)).AsIterable()).MapM(entry =>
               Stored(doc, page, entry.Value, block.Values.Find(entry.Key).Map(static value => value.Switch(
                   text: static text => text.Value,
                   revision: static revision => revision.Index.ToString(),
                   date: static date => LocalDatePattern.Iso.Format(date.Day)))))
           select unit;

    private static IO<Unit> Stored(RhinoDoc doc, RhinoPageView page, TitleSource source, Option<string> text)
        => source.Switch(
            (Doc: doc, Page: page, Text: text),
            documentText: static (state, document) => IO.lift(() => KeyName.Validated(document.Stored)).Bind(name => UserStrings.Write(state.Doc, new DocumentKey(name), state.Text)).Map(unit),
            layoutText: static (state, layout) => UserStrings.Write(state.Page.MainViewport, toHashMap<EqStringOrdinalIgnoreCase, string, Option<string>>(Seq((layout.Stored, state.Text)))),
            pageName: static (_, _) => IO.pure(unit),
            sheetFact: static (_, _) => IO.pure(unit));

    public static IO<Seq<(TextFields.InstanceAttributeField Attribute, Option<TitleField> Field)>> TitleFields(InstanceDefinition block, HashMap<TitleField, TitleSource> sources)
        => IO.lift(() => {
            HashMap<EqStringOrdinalIgnoreCase, string, TitleField> fields = toHashMap<EqStringOrdinalIgnoreCase, string, TitleField>(toSeq(sources.AsIterable()).Choose(static entry => entry.Value.Key.Map(key => (key, entry.Key))));
            return toSeq(TextFields.GetInstanceAttributeFields(block)).Map(attribute => (Attribute: attribute, Field: fields.Find(attribute.Key))).Strict();
        });

    // --- [ZONES]

    public static IO<Option<string>> Zone(RhinoDoc doc, RhinoObject placed, Seq<SheetSize> sizes)
        => IO.lift(() => Optional(doc.Views.Find(placed.Attributes.ViewportId) as RhinoPageView).Filter(_ => placed.Attributes.Space is ActiveSpace.PageSpace))
            .Bind(found => found.Match(
                Some: page => SheetOf(doc, page, sizes).Map(sheet =>
                    from held in sheet
                    from center in Conversions.Present(placed.Geometry.GetBoundingBox(accurate: true)).Map(static box => box.Center)
                    from zone in held.Locate(Quantities.From(center.X, doc.PageUnits), Quantities.From(center.Y, doc.PageUnits))
                    select zone),
                None: static () => IO.pure(Option<string>.None)));

    // --- [GROUPS]

    public static IO<PageViewGroup> Ensure(RhinoDoc doc, LayoutGroup grouping)
        => from pages in IO.lift(() => Viewports.Pages(doc.Views.GetPageViews()).ToLookup(static page => page.PageName, StringComparer.OrdinalIgnoreCase))
           from members in IO.lift(() => (Conversions.Unique(grouping.Members, identity),
                grouping.Members.Traverse(name => Optional(pages[name].FirstOrDefault()).ToFin(Fault.Of(RhinoReason.Missing, name))).As())
            .Apply(static (_, pages) => pages).As())
           from found in IO.lift(() => Optional(doc.PageViewGroups.FindName(grouping.Name)).Filter(static row => !row.IsDeleted))
           from row in found.Match(Some: IO.pure, None: () => Add(doc, grouping.Name))
           from described in IO.lift(() => grouping.Description.Iter(text => Update(row.Description, text, value => row.Description = value)))
           from left in IO.lift(() => toSeq(row.GetMembers().Except(members)).Iter(member => member.RemoveFromPageViewGroup(row.Index)))
           from placed in IO.lift(() => members.ForEach((page, position) => Update(page.PageViewGroupSortIndex(row.Index), position, index => page.SetPageViewGroupSortIndex(row.Index, index))))
           select row;

    private static IO<PageViewGroup> Add(RhinoDoc doc, LayoutName name)
        => (from staged in use(() => new PageViewGroup { Name = name })
            from index in IO.lift(Conversions.Required(Conversions.Present(doc.PageViewGroups.Add(staged))))
            from row in Rows.Find(doc.PageViewGroups, new ComponentRef<PageViewGroup>.ByIndex(index))
            select row).Bracket();

    // --- [ORDER]

    public static IO<Seq<(RhinoPageView Page, StandardName Number)>> Sheets(RhinoDoc doc, NamingStandard grammar)
        => IO.lift(() => Numbered(Viewports.Pages(doc.Views.GetPageViews()), grammar));

    private static Seq<(RhinoPageView Page, StandardName Number)> Numbered(Seq<RhinoPageView> pages, NamingStandard grammar)
        => toSeq(pages.Choose(page => StandardName.From(grammar, page.PageName).ToOption().Map(number => (Page: page, Number: number))).OrderBy(static sheet => sheet.Number)).Strict();

    public static IO<Unit> Arrange(Seq<RhinoPageView> pages)
        => IO.lift(() => pages.Fold(int.MaxValue, static (least, page) => int.Min(least, page.PageNumber))).Bind(start => IO.lift(() => pages.ForEach((page, offset) => Update(page.PageNumber, start + offset, position => page.PageNumber = position))));

    public static IO<Unit> Renumber(RhinoDoc doc, NamingStandard grammar, HashMap<TitleField, TitleSource> sources, Seq<RhinoPageView> ordered)
        => from numbered in IO.lift(() => ordered.Traverse(page => StandardName.From(grammar, page.PageName).Map(number => (Sheet: page, Number: number))).As())
           let moved = toHashSet(ordered.Map(static page => page.RuntimeSerialNumber))
           from others in Sheets(doc, grammar).Map(sheets => sheets.Filter(sheet => !moved.Contains(sheet.Page.RuntimeSerialNumber)).Map(static sheet => sheet.Number))
           from renumbered in IO.lift(StandardName.Renumber(numbered, others))
           from named in IO.lift(() => renumbered.Iter(static sheet => Update(sheet.Sheet.PageName, sheet.Number.Text, name => sheet.Sheet.PageName = name)))
           from arranged in Arrange(renumbered.Map(static sheet => sheet.Sheet))
           from counted in Number(doc, grammar, sources)
           select counted;

    public static IO<Unit> Number(RhinoDoc doc, NamingStandard grammar, HashMap<TitleField, TitleSource> sources)
        => from pages in IO.lift(() => Viewports.Pages(doc.Views.GetPageViews()))
           let positions = toHashMap(StandardName.Positions(Numbered(pages, grammar)).Map(static sheet => (sheet.Sheet.RuntimeSerialNumber, (sheet.Ordinal, sheet.Count))))
           from written in pages.MapM(page => Placed(doc, page, positions.Find(page.RuntimeSerialNumber), sources))
           select unit;

    public static IO<Unit> NumberFollowsPages(NamingStandard grammar, HashMap<TitleField, TitleSource> sources)
        => from attached in Subscriptions.Merged(
                Subscriptions.Merged(
                        Subscriptions.On<ViewEventArgs>(static h => RhinoView.Create += h, static h => RhinoView.Create -= h),
                        Subscriptions.On<ViewEventArgs>(static h => RhinoView.Destroy += h, static h => RhinoView.Destroy -= h),
                        Subscriptions.On<ViewEventArgs>(static h => RhinoView.Rename += h, static h => RhinoView.Rename -= h))
                    .Choose(static args => Optional(args.View as RhinoPageView).Bind(static page => Conversions.Serial(page.Document))),
                Subscriptions.On<PageViewPropertiesChangeEventArgs>(static h => RhinoPageView.PageViewPropertiesChange += h, static h => RhinoPageView.PageViewPropertiesChange -= h)
                    .Choose(static args => Some(args.DocumentSerialNumber)))
            .Coalesced(static serial => serial, static _ => unit)
            .Attach(serials => Products.Each(toSeq(serials.Keys).Choose(static serial => Optional(RhinoDoc.FromRuntimeSerialNumber(serial))).Map(doc => Number(doc, grammar, sources))).Map(unit))
           select unit;

    private static IO<Unit> Placed(RhinoDoc doc, RhinoPageView page, Option<(int Ordinal, int Count)> position, HashMap<TitleField, TitleSource> sources)
        => Seq(
                (Field: TitleField.Iso7200.SegmentNumber, Text: position.Map(static at => at.Ordinal.ToString(CultureInfo.InvariantCulture))),
                (Field: TitleField.Iso7200.SegmentCount, Text: position.Map(static at => at.Count.ToString(CultureInfo.InvariantCulture))))
            .MapM(entry => sources.Find(entry.Field).Traverse(source => Stored(doc, page, source, entry.Text)).As())
            .Map(unit);

    // --- [FRAMES]

    private const string FrameKey = "sheet-frame";

    private static IO<Unit> Frame(RhinoDoc doc, RhinoPageView page, Sheet sheet, FrameStyle style)
        => from layer in Rows.Find(doc.Layers, style.Layer)
           from lettering in Rows.Find(doc.DimStyles, style.Lettering)
           let marks = Marks(doc, style, lettering, sheet)
           let name = $"{FrameKey} {ContentKeys.Of(FrameKey, stream => marks.Fold(stream.Integer(layer.Index), static (held, mark) => mark.Fields(held))).Id:N}"
           from definition in Defined(doc, name, layer.Index, marks)
           from present in new ObjectTarget.Lookup(objects => objects.FindByUserString(FrameKey, "*", caseSensitive: true, searchGeometry: false, searchAttributes: true,
                   new ObjectEnumeratorSettings { SpaceFilter = ActiveSpace.PageSpace, ViewportFilter = page.MainViewport, HiddenObjects = true, LockedObjects = true }))
               .Objects(doc).Map(static found => found.Map(static mark => (Key: mark.Attributes.GetUserString(FrameKey), mark.Id)).Strict())
           let stale = present.Filter(mark => !string.Equals(mark.Key, name, StringComparison.Ordinal))
           from cleared in when(!stale.IsEmpty, new ObjectTarget.Ids(stale.Map(static mark => mark.Id)).Each(doc, found => doc.Objects.Delete(found, quiet: true, ignoreModes: true)).Map(unit)).As()
           from placed in unless(present.Exists(mark => string.Equals(mark.Key, name, StringComparison.Ordinal)),
               GeometryPair.WithAttributes(doc.CreateDefaultAttributes, None, attributes => IO.lift(() => {
                   (attributes.LayerIndex, attributes.Space, attributes.ViewportId) = (layer.Index, ActiveSpace.PageSpace, page.MainViewport.Id);
                   return Fault.Unless(attributes.SetUserString(FrameKey, name), RhinoReason.Declined, name)
                       .Bind(Fin<Guid> (_) => Conversions.Required(Conversions.Present(doc.Objects.AddInstanceObject(definition, Transform.Identity, attributes))));
               })).Map(unit)).As()
           from purged in Products.Each(stale.Map(static mark => mark.Key).Distinct().Map(key => IO.lift(() => Optional(doc.InstanceDefinitions.Find(key))
               .Filter(static unused => !unused.InUse(0))
               .Iter(unused => doc.InstanceDefinitions.Delete(unused.Index, deleteReferences: false, quiet: true)))))
           select unit;

    private static IO<int> Defined(RhinoDoc doc, string name, int layer, Seq<DrawnMark> marks)
        => Optional(doc.InstanceDefinitions.Find(name)).Match(
            Some: static held => IO.pure(held.Index),
            None: marks.MapM(static mark => IO.lift(mark.Shape).Bind(static made => use(() => made))).Bind(shapes => GeometryPair.WithAttributes(doc.CreateDefaultAttributes, shapes.Map(static shape => new GeometryPair(shape, None)), (geometry, attributes) => IO.lift(() => {
                attributes.Zip(marks).Iter(row => {
                    row.First.LayerIndex = layer;
                    row.Second.PlotWeight.Iter(stroke => (row.First.PlotWeightSource, row.First.PlotWeight) = (ObjectPlotWeightSource.PlotWeightFromObject, stroke));
                });
                return Conversions.Required(Conversions.Present(doc.InstanceDefinitions.Add(name, FrameKey, Point3d.Origin, geometry, attributes)));
            }))).Bracket());

    private static Seq<DrawnMark> Marks(RhinoDoc doc, FrameStyle style, DimensionStyle lettering, Sheet sheet)
        => sheet.Frame.Map(mark => mark.Switch(
            (Doc: doc, Style: style, Lettering: lettering),
            stroke: static (state, stroke) => {
                (double plotted, Seq<Point3d> points) = (PlotWeight.Of(state.Style.Lines.Width(stroke.Weight)).ToHost(), stroke.Points.Map(point => Placed(state.Doc, point)).Strict());
                return new DrawnMark(
                    stream => stream.Text(nameof(FrameMark.Stroke)).Number(plotted).Rows(points, static (held, point) => held.Number(point.X).Number(point.Y)), plotted, () => new PolylineCurve(points));
            },
            label: static (state, label) => {
                Point3d center = Placed(state.Doc, label.Center);
                double height = Quantities.As(label.Height, state.Doc.PageUnits);
                return new DrawnMark(
                    stream => stream.Text(nameof(FrameMark.Label)).Id(state.Lettering.Id).Number(height).Text(label.Text).Number(center.X).Number(center.Y),
                    None,
                    () => Conversions.Required(TextEntity.Create(label.Text, Plane.WorldXY with { Origin = center }, state.Lettering, wrapped: false, rectWidth: 0, rotationRadians: 0))
                        .Map(entity => {
                            (entity.Justification, entity.TextHeight) = (TextJustification.MiddleCenter, height);
                            return (GeometryBase)entity;
                        }));
            }));

    private static Point3d Placed(RhinoDoc doc, (UnitsNet.Length X, UnitsNet.Length Y) point) => new(Quantities.As(point.X, doc.PageUnits), Quantities.As(point.Y, doc.PageUnits), 0);
}
