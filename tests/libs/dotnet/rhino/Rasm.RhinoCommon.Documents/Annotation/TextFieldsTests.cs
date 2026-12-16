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
        const string revision = "rev \"A\"";
        const string number = "sheet-number";
        string literal = $"%<{nameof(TextFields.DocumentText)}(\"{number}\")>%";
        (FieldRun Run, string Value)[] fields = [
            (literal, literal),
            (FieldFormulas.Field(nameof(TextFields.DocumentText), revision), "Issued"),
            (" / ", " / "),
            (FieldFormulas.Field(nameof(TextFields.DocumentText), number), "A2"),
        ];

        return Gen.Shuffle(fields).SampleAsync(async order => {
            Seq<Option<string>> values = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
                from stored in IO.lift(() => (doc.Strings.SetString(revision, "Issued"), doc.Strings.SetString(number, "A2")))
                from parsed in FieldFormulas.Parse(doc, toSeq(order).Map(static row => row.Run))
                select parsed));

            Assert.Equal(toSeq(order).Map(static row => Some(row.Value)), values);
        });
    }

    [Fact]
    public async Task DocumentTextOfFourHashesIsStillPresent() {
        const string key = "Revision";
        const string value = "####";
        Seq<Option<string>> parsed = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from stored in IO.lift(() => doc.Strings.SetString(key, value))
            from values in FieldFormulas.Parse(doc, [FieldFormulas.Field(nameof(TextFields.DocumentText), key)])
            select values));

        Assert.Equal(Some(value), Assert.Single(parsed));
    }

    // --- [ESCAPING]

    [Fact]
    public async Task RenderingALiteralFieldExpressionNeverSubstitutesDocumentText() {
        string expression = $"%<{nameof(TextFields.DocumentText)}(\"client\")>%";
        string text = FieldFormulas.Text([expression, " ", FieldFormulas.Field(nameof(TextFields.DocumentText), "client")]);

        string formatted = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from stored in IO.lift(() => doc.Strings.SetString("client", "Studio"))
            from result in FieldFormulas.Format(doc, text)
            select result));

        Assert.Equal($"{expression} Studio", formatted);
    }
}
