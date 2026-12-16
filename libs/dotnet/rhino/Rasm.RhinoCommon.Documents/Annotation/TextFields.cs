using System.Collections.Generic;
using Rasm.Drafting;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.DocObjects;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Documents.Annotation;

// --- [MODELS] --------------------------------------------------------------------------

[TypeShape(InferClosedTypePolymorphism = true)]
public closed record FieldRun {
    public sealed record Literal(string Text) : FieldRun;

    public sealed record Evaluator(string Function, Seq<Option<string>> Arguments) : FieldRun;

    public static implicit operator FieldRun(string text) => new Literal(text);
}

[TypeShape(InferClosedTypePolymorphism = true)]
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
        (TitleField.Iso7200.DocumentStatus, new LayoutText("document-status")),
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

    public static Option<FieldRun> Title(TitleSource source, Option<Sheet> sheet)
        => source switch {
            TitleSource.DocumentText { Stored: var stored } => Some(Field(nameof(TextFields.DocumentText), stored)),
            TitleSource.LayoutText { Stored: var stored } => Some(Field(nameof(TextFields.LayoutUserText), stored)),
            TitleSource.PageName => Some(Field(nameof(TextFields.PageName))),
            TitleSource.SheetFact { Read: var read } => sheet.Map<FieldRun>(page => read(page)),
        };

    // --- [RENDERING]

    public static string Text(Seq<FieldRun> runs)
        => string.Concat(runs.Map(static run => run switch {
            FieldRun.Literal { Text: var text } => text.Replace("%", $"%<{Quoted("%")}>%", StringComparison.Ordinal),
            FieldRun.Evaluator { Function: var function, Arguments: var arguments } => $"%<{function}({string.Join(',', arguments.Map(static argument => argument.Match(Quoted, "None")))})>%",
        }));

    private static string Quoted(string text)
        => $"""
        u"{(Enum.TryParse(text, ignoreCase: true, out UnitSystem system) && string.Equals(Enum.GetName(system), text, StringComparison.OrdinalIgnoreCase) ? text : string.Concat(text.Select(static codeUnit => char.IsAsciiHexDigit(codeUnit) || codeUnit is '-' ? codeUnit.ToString() : $"\\u{(int)codeUnit:x4}")))}"
        """;

    // --- [EVALUATION]

    public static IO<string> Format(RhinoDoc doc, string text, Option<RhinoObject> obj = default, Option<RhinoObject> topParent = default, Option<InstanceObject> immediateParent = default)
        => Products.Accepted(() => (TextFields.TryFormat(text, doc, obj.ValueUnsafe(), topParent.ValueUnsafe(), immediateParent.ValueUnsafe(), out string result), result));

    public static IO<Seq<Option<string>>> Parse(RhinoDoc doc, Seq<FieldRun> runs) {
        Seq<FieldRun> evaluators = runs.Choose(static run => run switch {
            FieldRun.Evaluator => Some(run),
            FieldRun.Literal => Option<FieldRun>.None,
        }).Strict();
        return from values in evaluators.IsEmpty
                   ? IO.pure(Seq<Option<string>>())
                   : Products.Accepted(() => (TextFields.TryParse(Text(evaluators), doc, out List<string> parsed), parsed))
                       .Map(static parsed => toSeq(parsed).Map(static value => Optional(value).Filter(static text => text is not "####")).Strict())
               from aligned in IO.lift(Fault.Unless(values.Count == evaluators.Count, RhinoReason.Mismatched, (Fields: evaluators.Count, Values: values.Count)))
               select runs.Zip(runs.Scan(0, static (total, run) => run switch {
                   FieldRun.Evaluator => total + 1,
                   FieldRun.Literal => total,
               }), (run, at) => run switch {
                   FieldRun.Literal { Text: var text } => Some(text),
                   FieldRun.Evaluator => values[at],
               }).Strict();
    }
}
