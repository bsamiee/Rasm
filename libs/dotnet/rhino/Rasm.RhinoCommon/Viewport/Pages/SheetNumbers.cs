using System.Globalization;
using LanguageExt.ClassInstances;
using NodaTime.Text;
using Rasm.Drafting;
using Rasm.RhinoCommon.Documents.Annotation;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Viewport.Pages;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record SheetNumbers(NamingStandard Standard, HashMap<TitleField, TitleSource> Sources) {

    // --- [ORDER]

    public IO<Unit> Follow
        => ((HostEvent.Of<ViewEventArgs>(static handler => RhinoView.Create += handler, static handler => RhinoView.Create -= handler)
                    + HostEvent.Of<ViewEventArgs>(static handler => RhinoView.Destroy += handler, static handler => RhinoView.Destroy -= handler)
                    + HostEvent.Of<ViewEventArgs>(static handler => RhinoView.Rename += handler, static handler => RhinoView.Rename -= handler))
                .Choose(static args => Optional(args.View as RhinoPageView).Bind(static page => Conversions.Serial(page.Document)))
            + HostEvent.Of<PageViewPropertiesChangeEventArgs>(static handler => RhinoPageView.PageViewPropertiesChange += handler, static handler => RhinoPageView.PageViewPropertiesChange -= handler)
                .Choose(static args => Some(args.DocumentSerialNumber)))
            .PerTurn
            .Within(serials => Products.Each(toSeq(serials.Distinct()).Choose(static serial => Optional(RhinoDoc.FromRuntimeSerialNumber(serial))).Map(doc => Write(doc))).Map(static _ => unit));

    public IO<Seq<(RhinoPageView Page, StandardName Number)>> Read(RhinoDoc doc) => IO.lift(() => Numbered(Viewports.Pages(doc.Views.GetPageViews())));

    public IO<Unit> Write(RhinoDoc doc, Option<Seq<RhinoPageView>> order = default)
        => order.Traverse(ordered => Renumbered(doc, ordered)).As().Bind(_ => Counted(doc));

    private IO<Unit> Renumbered(RhinoDoc doc, Seq<RhinoPageView> ordered)
        => from numbered in IO.lift(() => ordered.Traverse(page => StandardName.From(Standard, page.PageName).Map(number => (Sheet: page, Number: number))).As())
           let moved = toHashSet(ordered.Map(static page => page.RuntimeSerialNumber))
           from others in Read(doc).Map(sheets => sheets.Filter(sheet => !moved.Contains(sheet.Page.RuntimeSerialNumber)).Map(static sheet => sheet.Number))
           from renumbered in IO.lift(StandardName.Renumber(numbered, others))
           from named in renumbered.MapM(static sheet => EditStage.InPlace<RhinoPageView>().Apply(sheet.Sheet, [
               Step.Set<RhinoPageView, string>(static view => view.PageName, static (view, name) => view.PageName = name, sheet.Number.Text)]))
           from arranged in Layouts.Arrange(renumbered.Map(static sheet => sheet.Sheet))
           select unit;

    private IO<Unit> Counted(RhinoDoc doc)
        => from pages in IO.lift(() => Viewports.Pages(doc.Views.GetPageViews()))
           let positions = toHashMap(StandardName.Positions(Numbered(pages)).Map(static sheet => (sheet.Sheet.RuntimeSerialNumber, (sheet.Ordinal, sheet.Count))))
           from written in pages.MapM(page => Placed(doc, page, positions.Find(page.RuntimeSerialNumber)))
           select unit;

    private IO<Unit> Placed(RhinoDoc doc, RhinoPageView page, Option<(int Ordinal, int Count)> position)
        => Seq(
                (Field: TitleField.Iso7200.SegmentNumber, Text: position.Map(static at => at.Ordinal.ToString(CultureInfo.InvariantCulture))),
                (Field: TitleField.Iso7200.SegmentCount, Text: position.Map(static at => at.Count.ToString(CultureInfo.InvariantCulture))))
            .MapM(entry => Sources.Find(entry.Field).Traverse(source => Stored(doc, page, source, entry.Text)).As())
            .Map(static _ => unit);

    private Seq<(RhinoPageView Page, StandardName Number)> Numbered(Seq<RhinoPageView> pages)
        => toSeq(pages.Choose(page => StandardName.From(Standard, page.PageName).ToOption().Map(number => (Page: page, Number: number))).OrderBy(static sheet => sheet.Number)).Strict();

    // --- [TITLES]

    public IO<Unit> Title(RhinoDoc doc, RhinoPageView page, DraftingConvention convention, HashMap<TitleField, string> entries)
        => from block in IO.lift(TitleBlock.Validated(toSeq(Sources.Filter(static source => source.Key.IsSome).Keys), convention.Revisions, entries))
           from written in toSeq(Sources.Filter((field, _) => entries.ContainsKey(field)).AsIterable()).MapM(entry =>
               Stored(doc, page, entry.Value, block.Values.Find(entry.Key).Map(static value => value.Switch(
                   text: static text => text.Value,
                   revision: static revision => revision.Index.ToString(),
                   date: static date => LocalDatePattern.Iso.Format(date.Day)))))
           select unit;

    public IO<Seq<(TextFields.InstanceAttributeField Attribute, Option<TitleField> Field)>> Fields(InstanceDefinition block)
        => from attributes in IO.lift(() => toSeq(TextFields.GetInstanceAttributeFields(block)))
           let keyed = toHashMap<EqStringOrdinalIgnoreCase, string, TitleField>(toSeq(Sources.AsIterable()).Choose(static entry => entry.Value.Key.Map(key => (key, entry.Key))))
           select attributes.Map(attribute => (Attribute: attribute, Field: keyed.Find(attribute.Key))).Strict();

    private static IO<Unit> Stored(RhinoDoc doc, RhinoPageView page, TitleSource source, Option<string> text)
        => source switch {
            TitleSource.DocumentText { Stored: var stored } => IO.lift(KeyName.Validated(stored))
                .Bind(name => UserText.Write(doc, toHashMap<EqStringOrdinalIgnoreCase, string, Option<string>>(Seq<(string, Option<string>)>((name, text))))),
            TitleSource.LayoutText { Stored: var stored } => UserText.Write(page.MainViewport, toHashMap<EqStringOrdinalIgnoreCase, string, Option<string>>(Seq((stored, text)))),
            TitleSource.PageName or TitleSource.SheetFact => IO.pure(unit),
        };
}
