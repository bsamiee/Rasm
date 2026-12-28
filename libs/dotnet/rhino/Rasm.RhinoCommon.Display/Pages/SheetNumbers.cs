using System.ComponentModel;
using System.Globalization;
using LanguageExt.ClassInstances;
using Rasm.Drafting;
using Rasm.Drafting.Naming;
using Rasm.Drafting.Sheets;
using Rasm.RhinoCommon.Documents.Annotation;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Views;
using Rasm.Traversals;
using Rasm.Unicode;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Display.Pages;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record TitleSource {
    public sealed record DocumentText(string Stored) : TitleSource;

    public sealed record LayoutText(string Stored) : TitleSource;

    public sealed record PageName : TitleSource;

    public sealed record SheetFact(Func<Sheet, string> Read) : TitleSource;

    public static HashMap<TitleField, TitleSource> Iso7200 { get; } = HashMap<TitleField, TitleSource>(
        (TitleField.LegalOwner, new DocumentText("legal-owner")),
        (TitleField.IdentificationNumber, new PageName()),
        (TitleField.RevisionIndex, new LayoutText("revision-index")),
        (TitleField.DateOfIssue, new LayoutText("date-of-issue")),
        (TitleField.SegmentNumber, new LayoutText("segment-number")),
        (TitleField.SegmentCount, new LayoutText("segment-count")),
        (TitleField.LanguageCode, new DocumentText("language-code")),
        (TitleField.Title, new LayoutText("title")),
        (TitleField.SupplementaryTitle, new LayoutText("supplementary-title")),
        (TitleField.ResponsibleDepartment, new DocumentText("responsible-department")),
        (TitleField.TechnicalReference, new DocumentText("technical-reference")),
        (TitleField.ApprovalPerson, new LayoutText("approval-person")),
        (TitleField.Creator, new LayoutText("creator")),
        (TitleField.DocumentType, new DocumentText("document-type")),
        (TitleField.Classification, new DocumentText("classification")),
        (TitleField.DocumentStatus, new DocumentText("document-status")),
        (TitleField.PageNumber, new LayoutText("page-number")),
        (TitleField.PageCount, new LayoutText("page-count")),
        (TitleField.PaperSize, new SheetFact(static sheet => sheet.Size.Name)),
        (TitleField.ProjectName, new DocumentText("project-name")),
        (TitleField.Client, new DocumentText("client")),
        (TitleField.Checker, new LayoutText("checker")));

    public Option<string> Key
        => this switch {
            DocumentText { Stored: var stored } => stored,
            LayoutText { Stored: var stored } => stored,
            PageName or SheetFact => None,
        };

    public Fin<Option<FieldText>> Text(Option<Sheet> sheet)
        => this switch {
            DocumentText { Stored: var stored } => FieldText.Of(() => $"{TextFields.DocumentText(stored)}", missing: "").Map(Some),
            LayoutText { Stored: var stored } => FieldText.Of(() => $"{TextFields.LayoutUserText(stored)}", missing: "").Map(Some),
            PageName => FieldText.Of(static () => $"{TextFields.PageName()}", missing: "").Map(Some),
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
        => (from fields in IO.lift(Calls.Each(Seq(TitleField.SegmentNumber, TitleField.SegmentCount),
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
                (Field: TitleField.SegmentNumber, Text: position.Map(static at => at.Ordinal.ToString(CultureInfo.InvariantCulture))),
                (Field: TitleField.SegmentCount, Text: position.Map(static at => at.Count.ToString(CultureInfo.InvariantCulture))))
            .Choose(entry => Sources.Find(entry.Field).Map(source => (source, entry.Text))));

    private Seq<(RhinoPageView Page, StandardName Number)> Numbered(Seq<RhinoPageView> pages)
        => pages.Choose(page => StandardName.From(Standard, page.PageName).ToOption().Map(number => (Page: page, Number: number))).Strict();

    // --- [TITLES]

    public IO<Unit> Title(RhinoDoc doc, RhinoPageView page, DraftingConvention convention, HashMap<TitleField, string> entries)
        => IO.lift(TitleBlock.Validated(toSeq(Sources.Filter(static source => source.Key.IsSome).Keys), convention.Revisions, entries))
            .Bind(block => Kept(doc, page, block, toSeq(entries.Keys))).OnMainThread;

    [Description("The title block of a sheet on its page, in text that follows the page: its values are written there, and what Title or Write changes later shows in it. A field of the block without a value shows what the page holds, and one without a source here keeps the text of the block")]
    public IO<Unit> Draw(RhinoDoc doc, RhinoPageView page, Sheet sheet, TitleBlock block, MarkStyle style, Option<TitleBlockForm> form = default)
        => (from written in Kept(doc, page, block, toSeq(block.Values.Keys))
            from fields in IO.lift(toSeq(Sources.AsIterable()).Traverse(entry => entry.Value.Text(Some(sheet)).Map(text => text.Map(held => (entry.Key, held)))).As())
            from drawn in Layouts.Draw(doc, sheet.TitleBlock(block, form, blanks: true),
                style with { Key = $"{style.Key} {nameof(TitleBlock)}", Fields = toHashMap(fields.Somes()) }, Some(page))
            select unit).OnMainThread;

    private IO<Unit> Kept(RhinoDoc doc, RhinoPageView page, TitleBlock block, Seq<TitleField> fields)
        => IO.lift(() => Fault.Unless(Conversions.Serial(page.Document) == Some(doc.RuntimeSerialNumber), RhinoReason.Mismatched, page.RuntimeSerialNumber))
            >> Stored(doc, page, fields.Choose(field =>
                Sources.Find(field).Map(source => (source, block.Text(field).Map(static value => VisualOrder.Of(value, CultureInfo.InvariantCulture))))));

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
