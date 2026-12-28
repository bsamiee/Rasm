using System.Globalization;
using LanguageExt.ClassInstances;
using Rasm.Drafting.Designations;
using Rasm.Drafting.Issues;
using Rasm.Drafting.Sheets;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Annotation;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rasm.Typography;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Viewport.Pages;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record TitleSource {
    public sealed record DocumentText(string Stored) : TitleSource;

    public sealed record LayoutText(string Stored) : TitleSource;

    public sealed record PageName : TitleSource;

    public sealed record SheetFact(Func<Sheet, string> Read) : TitleSource;

    public static HashMap<TitleField, TitleSource> Iso7200 { get; } = HashMap<TitleField, TitleSource>(
        (TitleField.Iso7200.LegalOwner, new DocumentText("legal-owner")),
        (TitleField.Iso7200.IdentificationNumber, new PageName()),
        (TitleField.Iso7200.RevisionIndex, new LayoutText("revision-index")),
        (TitleField.Iso7200.DateOfIssue, new LayoutText("date-of-issue")),
        (TitleField.Iso7200.SegmentNumber, new LayoutText("segment-number")),
        (TitleField.Iso7200.SegmentCount, new LayoutText("segment-count")),
        (TitleField.Iso7200.LanguageCode, new DocumentText("language-code")),
        (TitleField.Iso7200.Title, new LayoutText("title")),
        (TitleField.Iso7200.SupplementaryTitle, new LayoutText("supplementary-title")),
        (TitleField.Iso7200.ResponsibleDepartment, new DocumentText("responsible-department")),
        (TitleField.Iso7200.TechnicalReference, new DocumentText("technical-reference")),
        (TitleField.Iso7200.ApprovalPerson, new LayoutText("approval-person")),
        (TitleField.Iso7200.Creator, new LayoutText("creator")),
        (TitleField.Iso7200.DocumentType, new DocumentText("document-type")),
        (TitleField.Iso7200.Classification, new DocumentText("classification")),
        (TitleField.Iso7200.DocumentStatus, new DocumentText("document-status")),
        (TitleField.Iso7200.PageNumber, new LayoutText("page-number")),
        (TitleField.Iso7200.PageCount, new LayoutText("page-count")),
        (TitleField.Iso7200.PaperSize, new SheetFact(static sheet => sheet.Size.Name)),
        (TitleField.Custom.ProjectName, new DocumentText("project-name")),
        (TitleField.Custom.Client, new DocumentText("client")),
        (TitleField.Custom.Checker, new LayoutText("checker")));

    public Option<string> Key
        => this switch {
            DocumentText { Stored: var stored } => stored,
            LayoutText { Stored: var stored } => stored,
            PageName or SheetFact => None,
        };

    public Fin<Option<FieldText>> Text(Option<Sheet> sheet)
        => this switch {
            DocumentText { Stored: var stored } => FieldText.Of(() => $"{TextFields.DocumentText(stored)}").Map(Some),
            LayoutText { Stored: var stored } => FieldText.Of(() => $"{TextFields.LayoutUserText(stored)}").Map(Some),
            PageName => FieldText.Of(static () => $"{TextFields.PageName()}").Map(Some),
            SheetFact { Read: var read } => sheet.Traverse(page => FieldText.Of(() => $"{read(page)}")).As(),
        };
}

public sealed record SheetNumbers(NamingStandard Standard, HashMap<TitleField, TitleSource> Sources) {

    // --- [ORDER]

    public IO<Unit> Follow
        => (Viewports.Topology.Choose(static args => args.View is RhinoPageView page ? Conversions.Serial(page.Document) : None)
            + Viewports.PageChanged.Marks()).PerTurn().Within(serials =>
                Calls.Each(serials.Distinct().Choose(static serial => Optional(RhinoDoc.FromRuntimeSerialNumber(serial))).Map(doc => Write(doc))).Map(unit));

    public IO<Seq<(RhinoPageView Page, StandardName Number)>> Read(RhinoDoc doc)
        => IO.lift(() => toSeq(Numbered(Viewports.Pages(doc.Views.GetPageViews())).OrderBy(static sheet => sheet.Number)).Strict()).OnMainThread;

    public IO<Unit> Write(RhinoDoc doc, Option<Seq<RhinoPageView>> order = default)
        => (from fields in IO.lift(Calls.Each(Seq(TitleField.Iso7200.SegmentNumber, TitleField.Iso7200.SegmentCount),
                (field, index) => Fault.Unless(Sources.Find(field).ForAll(static source => source is not TitleSource.DocumentText),
                    RhinoReason.Mismatched, field, index)))
            from pages in IO.lift(() => Viewports.Pages(doc.Views.GetPageViews()))
            from sheets in order.Match(Some: ordered => Renumbered(pages, ordered), None: () => IO.pure(Numbered(pages)))
            let positions = toHashMap(StandardName.Positions(sheets).Map(static sheet => (sheet.Sheet.RuntimeSerialNumber, (sheet.Ordinal, sheet.Count))))
            from written in pages.IterM(page => Placed(doc, page, positions.Find(page.RuntimeSerialNumber)))
            select unit).OnMainThread;

    private IO<Seq<(RhinoPageView Page, StandardName Number)>> Renumbered(Seq<RhinoPageView> pages, Seq<RhinoPageView> ordered)
        => from distinct in IO.lift(Conversions.Unique(ordered, static page => page.RuntimeSerialNumber))
           let moved = toHashSet(distinct.Map(static page => page.RuntimeSerialNumber))
           let remaining = pages.Filter(page => !moved.Contains(page.RuntimeSerialNumber)).Strict()
           from present in IO.lift(Fault.Unless(pages.Count - remaining.Count == moved.Count, RhinoReason.Missing, moved))
           let others = Numbered(remaining)
           from numbered in IO.lift(distinct.Traverse(page => StandardName.From(Standard, page.PageName).Map(number => (Sheet: page, Number: number))).As())
           from renumbered in IO.lift(StandardName.Renumber(numbered, others.Map(static sheet => sheet.Number)))
           from arranged in renumbered.MapM(static sheet => EditStage.InPlace<RhinoPageView>().Apply(sheet.Sheet, [
               Step.Set(static (RhinoPageView view) => view.PageName, sheet.Number.Text)]))
               .Bind(Layouts.Arrange)
           select others + renumbered.Map(static sheet => (Page: sheet.Sheet, sheet.Number));

    private IO<Unit> Placed(RhinoDoc doc, RhinoPageView page, Option<(int Ordinal, int Count)> position)
        => Stored(doc, page, Seq(
                (Field: TitleField.Iso7200.SegmentNumber, Text: position.Map(static at => at.Ordinal.ToString(CultureInfo.InvariantCulture))),
                (Field: TitleField.Iso7200.SegmentCount, Text: position.Map(static at => at.Count.ToString(CultureInfo.InvariantCulture))))
            .Choose(entry => Sources.Find(entry.Field).Map(source => (source, entry.Text))));

    private Seq<(RhinoPageView Page, StandardName Number)> Numbered(Seq<RhinoPageView> pages)
        => pages.Choose(page => StandardName.From(Standard, page.PageName).ToOption().Map(number => (Page: page, Number: number))).Strict();

    // --- [TITLES]

    public IO<Unit> Title(RhinoDoc doc, RhinoPageView page, DraftingConvention convention, HashMap<TitleField, string> entries)
        => (from local in IO.lift(() => Fault.Unless(Conversions.Serial(page.Document) == Some(doc.RuntimeSerialNumber), RhinoReason.Mismatched, page.RuntimeSerialNumber))
            from block in IO.lift(TitleBlock.Validated(toSeq(Sources.Filter(static source => source.Key.IsSome).Keys), convention.Revisions, entries))
            from written in Stored(doc, page, toSeq(entries.Keys).Choose(field =>
                Sources.Find(field).Map(source => (source, block.Values.Find(field).Map(static value => VisualOrder.Of(value.Text, CultureInfo.InvariantCulture))))))
            select unit).OnMainThread;

    public IO<Seq<(TextFields.InstanceAttributeField Attribute, Option<TitleField> Field)>> Fields(InstanceDefinition block)
        => from attributes in block.AttributeFields
           let keyed = toHashMap<EqStringOrdinalIgnoreCase, string, TitleField>(toSeq(Sources.AsIterable()).Choose(static entry => entry.Value.Key.Map(key => (key, entry.Key))))
           select attributes.Map(attribute => (Attribute: attribute, Field: keyed.Find(attribute.Key))).Strict();

    private static IO<Unit> Stored(RhinoDoc doc, RhinoPageView page, Seq<(TitleSource Source, Option<string> Text)> entries)
        => from keys in IO.lift(entries.Choose(static entry => entry.Source is TitleSource.DocumentText text
                   ? Some((text.Stored, entry.Text)) : None)
               .Traverse(static row => KeyName.Validated(row.Stored).Map(name => (Key: (string)name, row.Text))).As())
           let document = toHashMap<EqStringOrdinalIgnoreCase, string, Option<string>>(keys)
           let layout = toHashMap<EqStringOrdinalIgnoreCase, string, Option<string>>(entries.Choose(static entry =>
               entry.Source is TitleSource.LayoutText text ? Some((text.Stored, entry.Text)) : None))
           from written in unless(document.IsEmpty, UserText.Write(doc, document)).As()
           from placed in unless(layout.IsEmpty, UserText.Write(page.MainViewport, layout)).As()
           select unit;
}
