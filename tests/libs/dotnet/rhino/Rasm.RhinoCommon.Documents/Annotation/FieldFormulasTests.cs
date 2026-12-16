using Rasm.RhinoCommon.Documents.Annotation;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Host;
using Rhino.PlugIns;
using Rhino.Runtime;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Annotation;

[CollectionDefinition]
public sealed class FieldEvaluation : ICollectionFixture<FieldEvaluation>, IAsyncLifetime {
    private const string Engine = "RhinoDLR_Python.rhp";

    public async ValueTask InitializeAsync()
        => _ = await RhinoHost.RunAsync(when(OperatingSystem.IsMacOS(), Products.Accepted(static () => {
            _ = PlugIn.LoadPlugIn(Path.Combine(HostUtils.RhinoAssemblyDirectory, "ManagedPlugIns", Engine, Engine), out Guid id);
            return id != Guid.Empty;
        }).OnMainThread).As()).ConfigureAwait(false);

    public ValueTask DisposeAsync() => ValueTask.CompletedTask;
}

[Collection<FieldEvaluation>]
public sealed class FieldFormulasTests {
    [Fact]
    public async Task LiteralsNeverConsumeAnEvaluatorSlotEvenWhenTheyLookLikeFields() {
        const string revision = "rev \"A\"";
        const string number = "sheet-number";
        string literal = $"%<{nameof(TextFields.DocumentText)}(\"{number}\")>%";
        Seq<FieldRun> runs = [
            literal,
            FieldFormulas.Field(nameof(TextFields.DocumentText), revision),
            " / ",
            FieldFormulas.Field(nameof(TextFields.DocumentText), number),
        ];

        var values = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from stored in IO.lift(() => (doc.Strings.SetString(revision, "Issued"), doc.Strings.SetString(number, "A2")))
            from parsed in FieldFormulas.Parse(doc, runs)
            select parsed));

        Assert.Equal(Seq(Some(literal), Some("Issued"), Some(" / "), Some("A2")), values);
    }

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
