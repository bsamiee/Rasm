using CsCheck;
using Rasm.RhinoCommon.Documents.Annotation;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.PlugIns;
using Rhino.Runtime;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Annotation;

// --- [SERVICES] ------------------------------------------------------------------------

[CollectionDefinition]
public sealed class FieldEvaluation : ICollectionFixture<FieldEvaluation>, IAsyncLifetime {
    private const string Engine = "RhinoDLR_Python.rhp";

    public async ValueTask InitializeAsync()
        => _ = await RhinoHost.RunAsync(when(OperatingSystem.IsMacOS(), Calls.Accepted(static () => {
            _ = PlugIn.LoadPlugIn(Path.Combine(HostUtils.RhinoAssemblyDirectory, "ManagedPlugIns", Engine, Engine), out Guid id);
            return id != Guid.Empty;
        }).OnMainThread).As()).ConfigureAwait(false);

    public ValueTask DisposeAsync() => ValueTask.CompletedTask;
}

// --- [TESTS] ---------------------------------------------------------------------------

[Collection<FieldEvaluation>]
public sealed class TextFieldsTests {

    // --- [EVALUATION_ORDER]

    [Fact]
    public Task LiteralRunsKeepTheirPositionsAmongEvaluatedFields() {
        const string Revision = "rev \"A\"";
        const string Number = "sheet-number";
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
            IO.lift(() => doc.Strings.SetString("client", "Studio"))
                .Bind(_ => FieldFormulas.Format(doc, text))));

        Assert.Equal($"{expression} Studio", formatted);
    }
}
