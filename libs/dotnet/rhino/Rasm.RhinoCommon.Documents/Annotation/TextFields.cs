using System.Globalization;
using Rasm.Drafting.Issues;
using Rasm.Drafting.Sheets;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.DocObjects;
using Rhino.Runtime;
using SuperLinq;

namespace Rasm.RhinoCommon.Documents.Annotation;

// --- [MODELS] --------------------------------------------------------------------------

public closed record FieldRun {
    public sealed record Literal(string Text) : FieldRun;

    public sealed record Evaluator(string Function, Seq<Option<string>> Arguments) : FieldRun;

    public static implicit operator FieldRun(string text) => new Literal(text);
}

public closed record FieldExpression {
    public sealed record Date(Option<string> Format = default, Option<string> LanguageId = default) : FieldExpression;

    public sealed record DateModified(Option<string> Format = default, Option<string> LanguageId = default) : FieldExpression;

    public sealed record Notes : FieldExpression;

    public sealed record ModelUnits : FieldExpression;

    public sealed record FileName(Option<string> Options = default) : FieldExpression;

    public sealed record LayerName(Guid LayerId) : FieldExpression;

    public sealed record ObjectLayer(Guid ObjectId) : FieldExpression;

    public sealed record PaperName : FieldExpression;

    public sealed record PageNumber : FieldExpression;

    public sealed record PageName(Option<Guid> LayoutId = default) : FieldExpression;

    public sealed record PageWidth : FieldExpression;

    public sealed record PageHeight : FieldExpression;

    public sealed record NumPages : FieldExpression;

    public sealed record DetailScale(Guid DetailId, string ScaleFormat) : FieldExpression;

    public sealed record Area(Guid ObjectId, Option<UnitSystem> Units = default) : FieldExpression;

    public sealed record Volume(Guid ObjectId, Option<UnitSystem> Units = default, Option<bool> AllowOpenObjects = default) : FieldExpression;

    public sealed record CurveLength(Guid ObjectId, Option<UnitSystem> Units = default) : FieldExpression;

    public sealed record ObjectName(Option<Guid> ObjectId = default) : FieldExpression;

    public sealed record ObjectPageName(Guid ObjectId) : FieldExpression;

    public sealed record ObjectPageNumber(Guid ObjectId) : FieldExpression;

    public sealed record PointCoordinate(Guid PointId, Option<string> Axis = default) : FieldExpression;

    public sealed record DocumentText(string Key) : FieldExpression;

    public sealed record UserText(Guid ObjectId, string Key, Option<string> Prompt = default, Option<string> DefaultValue = default) : FieldExpression;

    public sealed record BlockAttributeText(string Key, Option<string> Prompt = default, Option<string> DefaultValue = default) : FieldExpression;

    public sealed record LayoutUserText(string Key, Option<Guid> LayoutId = default) : FieldExpression;

    public sealed record BlockInstanceName(Guid BlockId) : FieldExpression;

    public sealed record BlockName(Guid BlockId) : FieldExpression;

    public sealed record BlockInstanceCount(string DefinitionNameOrId) : FieldExpression;

    public sealed record BlockDescription(string DefinitionNameOrId) : FieldExpression;

    public sealed record BlockInsertionCoordinate(Guid BlockId, Option<string> Axis = default) : FieldExpression;

    public sealed record DimValue(Guid DimensionId, Option<string> StyleNameOrId = default) : FieldExpression;

    public FieldRun ToRun()
        => this switch {
            Date date => FieldFormulas.Field(nameof(TextFields.Date), Trimmed(date.Format, date.LanguageId)),
            DateModified modified => FieldFormulas.Field(nameof(TextFields.DateModified), Trimmed(modified.Format, modified.LanguageId)),
            Notes => FieldFormulas.Field(nameof(TextFields.Notes)),
            ModelUnits => FieldFormulas.Field(nameof(TextFields.ModelUnits)),
            FileName file => FieldFormulas.Field(nameof(TextFields.FileName), Trimmed(file.Options)),
            LayerName layer => FieldFormulas.Field(nameof(TextFields.LayerName), Id(layer.LayerId)),
            ObjectLayer layer => FieldFormulas.Field(nameof(TextFields.ObjectLayer), Id(layer.ObjectId)),
            PaperName => FieldFormulas.Field(nameof(TextFields.PaperName)),
            PageNumber => FieldFormulas.Field(nameof(TextFields.PageNumber)),
            PageName page => FieldFormulas.Field(nameof(TextFields.PageName), Trimmed(page.LayoutId.Map(Id))),
            PageWidth => FieldFormulas.Field(nameof(TextFields.PageWidth)),
            PageHeight => FieldFormulas.Field(nameof(TextFields.PageHeight)),
            NumPages => FieldFormulas.Field(nameof(TextFields.NumPages)),
            DetailScale detail => FieldFormulas.Field(nameof(TextFields.DetailScale), Id(detail.DetailId), detail.ScaleFormat),
            Area area => FieldFormulas.Field(nameof(TextFields.Area), Seq<Option<string>>(Id(area.ObjectId)) + Trimmed(area.Units.Map(UnitName))),
            Volume volume => FieldFormulas.Field(nameof(TextFields.Volume),
                Seq<Option<string>>(Id(volume.ObjectId)) + Trimmed(volume.Units.Map(UnitName), volume.AllowOpenObjects.Map(static open => open ? "true" : "false"))),
            CurveLength curve => FieldFormulas.Field(nameof(TextFields.CurveLength), Seq<Option<string>>(Id(curve.ObjectId)) + Trimmed(curve.Units.Map(UnitName))),
            ObjectName name => FieldFormulas.Field(nameof(TextFields.ObjectName), Trimmed(name.ObjectId.Map(Id))),
            ObjectPageName page => FieldFormulas.Field(nameof(TextFields.ObjectPageName), Id(page.ObjectId)),
            ObjectPageNumber page => FieldFormulas.Field(nameof(TextFields.ObjectPageNumber), Id(page.ObjectId)),
            PointCoordinate point => FieldFormulas.Field(nameof(TextFields.PointCoordinate), Id(point.PointId), Conversions.Unset(point.Axis)),
            DocumentText document => FieldFormulas.Field(nameof(TextFields.DocumentText), document.Key),
            UserText user => FieldFormulas.Field(nameof(TextFields.UserText), Seq<Option<string>>(Id(user.ObjectId), user.Key) + Trimmed(user.Prompt, user.DefaultValue)),
            BlockAttributeText block => FieldFormulas.Field(nameof(TextFields.BlockAttributeText), block.Key, block.Prompt, block.DefaultValue),
            LayoutUserText layout => layout.LayoutId.Match(
                Some: id => FieldFormulas.Field(nameof(TextFields.LayoutUserText), Id(id), layout.Key),
                None: () => FieldFormulas.Field(nameof(TextFields.LayoutUserText), layout.Key)),
            BlockInstanceName instance => FieldFormulas.Field(nameof(TextFields.BlockInstanceName), Id(instance.BlockId)),
            BlockName block => FieldFormulas.Field(nameof(TextFields.BlockName), Id(block.BlockId)),
            BlockInstanceCount count => FieldFormulas.Field(nameof(TextFields.BlockInstanceCount), count.DefinitionNameOrId),
            BlockDescription description => FieldFormulas.Field(nameof(TextFields.BlockDescription), description.DefinitionNameOrId),
            BlockInsertionCoordinate insertion => FieldFormulas.Field(nameof(TextFields.BlockInsertionCoordinate), Id(insertion.BlockId), Conversions.Unset(insertion.Axis)),
            DimValue dim => FieldFormulas.Field(nameof(TextFields.DimValue), Seq<Option<string>>(Id(dim.DimensionId)) + Trimmed(dim.StyleNameOrId)),
        };

    private static string Id(Guid id) => id.ToString("D", CultureInfo.InvariantCulture);

    private static string UnitName(UnitSystem units) => Enum.GetName(units) ?? units.ToString();

    private static Seq<Option<string>> Trimmed(params Seq<Option<string>> arguments)
        => toSeq(arguments.Rev().SkipWhile(static arg => arg.IsNone).Reverse()).Strict();
}

public closed record TitleSource {
    public Option<string> Key
        => this switch {
            DocumentText { Stored: var stored } => stored,
            LayoutText { Stored: var stored } => stored,
            PageName or SheetFact => None,
        };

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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class FieldFormulas {

    // --- [RUNS]

    public static FieldRun Field(string function, params Seq<Option<string>> arguments) => new FieldRun.Evaluator(function, arguments);

    public static FieldRun Field(FieldExpression expression) => expression.ToRun();

    public static Option<FieldRun> Title(TitleSource source, Option<Sheet> sheet)
        => source switch {
            TitleSource.DocumentText { Stored: var stored } => Some(new FieldExpression.DocumentText(stored).ToRun()),
            TitleSource.LayoutText { Stored: var stored } => Some(new FieldExpression.LayoutUserText(stored).ToRun()),
            TitleSource.PageName => Some(new FieldExpression.PageName().ToRun()),
            TitleSource.SheetFact { Read: var read } => sheet.Map<FieldRun>(page => read(page)),
        };

    // --- [RENDERING]

    private static readonly string s_percent = $"%<{Quoted("%")}>%";

    public static string Text(FieldExpression expression) => Text([expression.ToRun()]);

    public static string Text(Seq<FieldRun> runs)
        => string.Concat(runs.Map(static run => run switch {
            FieldRun.Literal { Text: var text } => text.Replace("%", s_percent, StringComparison.Ordinal),
            FieldRun.Evaluator { Function: var function, Arguments: var arguments } => $"%<{function}({string.Join(',', arguments.Map(static argument => argument.Match(Quoted, "None")))})>%",
        }));

    private static string Quoted(string text)
        => $"u\"{string.Concat(text.Select(static unit => unit switch {
            '\\' => @"\\",
            '"' => "\\\"",
            '%' => @"\x25",
            '\r' => @"\r",
            '\n' => @"\n",
            '\t' => @"\t",
            < ' ' => $"\\x{(int)unit:x2}",
            _ => unit.ToString(CultureInfo.InvariantCulture),
        }))}\"";

    // --- [EVALUATION]

    public static IO<string> Format(RhinoDoc doc, string text, Option<RhinoObject> obj = default, Option<RhinoObject> topParent = default, Option<InstanceObject> immediateParent = default)
        => Calls.Accepted(() => (TextFields.TryFormat(text, doc, obj.ValueUnsafe(), topParent.ValueUnsafe(), immediateParent.ValueUnsafe(), out string result), result)).OnMainThread;

    public static IO<Option<string>> Evaluate(
        RhinoDoc doc, string formula, Option<RhinoObject> obj = default, Option<RhinoObject> topParent = default, Option<InstanceObject> immediateParent = default)
        => IO.lift(() =>
            (obj.Traverse(item => Fault.Unless(item.Document?.RuntimeSerialNumber == doc.RuntimeSerialNumber, RhinoReason.Mismatched, item.Id)).As(),
             topParent.Traverse(item => Fault.Unless(item.Document?.RuntimeSerialNumber == doc.RuntimeSerialNumber, RhinoReason.Mismatched, item.Id)).As(),
             immediateParent.Traverse(item => Fault.Unless(item.Document?.RuntimeSerialNumber == doc.RuntimeSerialNumber, RhinoReason.Mismatched, item.Id)).As())
                .Apply((_, _, _) => Optional(RhinoApp.ParseTextField(formula, obj.ValueUnsafe(), topParent.ValueUnsafe(), immediateParent.ValueUnsafe()))
                    .Filter(static value => value is not ("####" or "#####")))
                .As()).OnMainThread;

    public static IO<Seq<Option<string>>> Parse(RhinoDoc doc, Seq<FieldRun> runs) {
        Seq<FieldRun> evaluators = runs.Filter(static run => run is FieldRun.Evaluator).Strict();
        return (from values in evaluators.IsEmpty
                    ? IO.pure(Seq<Option<string>>())
                    : Calls.Accepted(() => (TextFields.TryParse(Text(evaluators), doc, out System.Collections.Generic.List<string> parsed), parsed))
                        .Map(static parsed => toSeq(parsed).Map(static value => Optional(value).Filter(static text => text is not ("####" or "#####"))).Strict())
                from aligned in IO.lift(Fault.Unless(values.Count == evaluators.Count, RhinoReason.Mismatched, (Fields: evaluators.Count, Values: values.Count)))
                select toSeq(runs.IndexBy(static run => run is FieldRun.Evaluator)).Map(row => row.item switch {
                    FieldRun.Literal literal => Some(literal.Text),
                    FieldRun.Evaluator => values[row.index],
                }).Strict()).OnMainThread;
    }
}
