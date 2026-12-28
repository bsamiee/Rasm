using CsCheck;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents.Annotation;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.DocObjects;
using Rhino.Runtime;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Annotation;

// --- [TESTS] ---------------------------------------------------------------------------

[Collection(typeof(PythonEngine))]
public sealed class FieldTextTests(Fixtures fixtures) {
    [Fact]
    public Task EachFieldAnswersInItsPlaceAmongLiteralTextAndMissingFields() {
        const string Revision = "rév \"A\" import";
        const string Number = "sheet-Number";
        string literal = $"100% %<{nameof(TextFields.DocumentText)}(\"{Number}\")>%";
        (string Key, Option<string> Value)[] fields = [(Revision, "Issued"), (Number, "A2"), ("unassigned", None)];

        return Gen.Shuffle(fields).SampleAsync(async order => {
            string text = FieldText.Of(() =>
                $"{literal}{TextFields.DocumentText(order[0].Key)} / {TextFields.DocumentText(order[1].Key)}{TextFields.DocumentText(order[2].Key)}{literal}").ThrowIfFail();
            Seq<Option<string>> values = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
                IO.lift(() => (doc.Strings.SetString(Revision, "Issued"), doc.Strings.SetString(Number, "A2")))
                    .Bind(_ => FieldText.Parse(doc, text))));

            Assert.Equal(toSeq(order).Map(static row => row.Value), values);
        });
    }

    [Fact]
    public async Task RenderingALiteralFieldExpressionNeverSubstitutesDocumentText() {
        string expression = $"%<{nameof(TextFields.DocumentText)}(\"client\")>%";
        string text = FieldText.Of(() => $"{expression} {TextFields.DocumentText("client")}").ThrowIfFail();

        string formatted = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            IO.lift(() => doc.Strings.SetString("client", "Studio")).Bind(_ => FieldText.Format(doc, text))));

        Assert.Equal($"{expression} Studio", formatted);
    }

    [Fact]
    public void AFieldInsideACallRhinoCannotEvaluateIsRefusedBeforeItReadsAnything()
        => Expect.FailedReason(FieldText.Of(static () => $"{TextFields.DocumentText("client").Trim()}"), RhinoReason.Unsupported);

    [Fact]
    public async Task ABlockFieldReadsItsSavedInstanceOverrideAfterReopening() {
        FilePath path = FilePath.From(await fixtures.PathAsync("Door tag.3dm")).ThrowIfFail();
        const string Key = "Tag";
        const string Value = "D-27";
        const string Name = "Door tag";
        string formula = FieldText.Of(static () => $"{TextFields.BlockAttributeText(Key, Name, "Unset")}").ThrowIfFail();

        (Guid id, Guid definition) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from style in use(() => doc.DimStyles.Current)
            from text in use(Calls.Of(() => TextEntity.Create(formula, Plane.WorldXY, style, wrapped: false, rectWidth: 0d, rotationRadians: 0d)))
            from block in IO.lift(() => doc.InstanceDefinitions[doc.InstanceDefinitions.Add(Name, "", Point3d.Origin, [text])])
            from placed in Instances.Place(doc, block.Id, [Transform.Translation(7d, 11d, 13d)], HashMap((Key, Value)))
            from saved in RhinoHost.Write(doc, path)
            select (Assert.Single(placed), block.Id)));

        string formatted = await RhinoHost.RunAsync(new DocumentSource.Read(path).Use(doc =>
            (from instance in IO.lift(() => Assert.IsType<InstanceObject>(doc.Objects.FindId(id)))
             from member in IO.lift(() => {
                 Assert.Equal(definition, instance.InstanceDefinition.Id);
                 Assert.Equal(Value, instance.Attributes.GetUserString(Key));
                 return Assert.IsType<TextObject>(Assert.Single(instance.InstanceDefinition.GetObjects()));
             })
             from rendered in FieldText.Format(doc, member.AnnotationGeometry.PlainTextWithFields, member, instance, instance)
             select rendered).OnMainThread));

        Assert.Equal(Value, formatted);
    }
}
