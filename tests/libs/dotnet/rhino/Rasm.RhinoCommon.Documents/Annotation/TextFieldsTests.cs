using CsCheck;
using Rasm.RhinoCommon.Documents.Annotation;
using Rhino.Runtime;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Annotation;

// --- [TESTS] ---------------------------------------------------------------------------

[Collection(typeof(PythonEngine))]
public sealed class TextFieldsTests {

    // --- [EVALUATION_ORDER]

    [Fact]
    public Task LiteralRunsKeepTheirPositionsAmongEvaluatedFields() {
        const string Revision = "rev \"A\"";
        const string Number = "sheet-Number";
        string literal = $"%<{nameof(TextFields.DocumentText)}(\"{Number}\")>%";
        (FieldRun Run, string Value)[] fields = [
            (literal, literal),
            (FieldFormulas.Field(nameof(TextFields.DocumentText), Revision), "Issued"),
            (" / ", " / "),
            (FieldFormulas.Field(nameof(TextFields.DocumentText), Number), "A2"),
        ];

        return Gen.Shuffle(fields).SampleAsync(async order => {
            Seq<Option<string>> values = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
                IO.lift(() => (doc.Strings.SetString(Revision, "Issued"), doc.Strings.SetString(Number, "A2")))
                    .Bind(_ => FieldFormulas.Parse(doc, toSeq(order).Map(static row => row.Run)))));

            Assert.Equal(toSeq(order).Map(static row => Some(row.Value)), values);
        });
    }

    // --- [ESCAPING]

    [Fact]
    public async Task RenderingALiteralFieldExpressionNeverSubstitutesDocumentText() {
        string expression = $"%<{nameof(TextFields.DocumentText)}(\"client\")>%";
        string text = FieldFormulas.Text([expression, " ", FieldFormulas.Field(nameof(TextFields.DocumentText), "client")]);

        string formatted = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            IO.lift(() => doc.Strings.SetString("client", "Studio")).Bind(_ => FieldFormulas.Format(doc, text))));

        Assert.Equal($"{expression} Studio", formatted);
    }
}
