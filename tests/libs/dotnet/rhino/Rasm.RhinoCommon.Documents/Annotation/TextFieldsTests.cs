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
public sealed class TextFieldsTests(Fixtures fixtures) {

    // --- [EVALUATION_ORDER]

    [Fact]
    public Task LiteralRunsKeepTheirPositionsAmongPresentAndMissingFields() {
        const string Revision = "rév \"A\"";
        const string Number = "sheet-Number";
        string literal = $"%<{nameof(TextFields.DocumentText)}(\"{Number}\")>%";
        (FieldRun Run, Option<string> Value)[] fields = [
            (literal, literal),
            (FieldFormulas.Field(nameof(TextFields.DocumentText), Revision), "Issued"),
            (" / ", " / "),
            (FieldFormulas.Field(nameof(TextFields.DocumentText), Number), "A2"),
            (FieldFormulas.Field(nameof(TextFields.DocumentText), "unassigned"), None),
        ];

        return Gen.Shuffle(fields).SampleAsync(async order => {
            Seq<Option<string>> values = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
                IO.lift(() => (doc.Strings.SetString(Revision, "Issued"), doc.Strings.SetString(Number, "A2")))
                    .Bind(_ => FieldFormulas.Parse(doc, toSeq(order).Map(static row => row.Run)))));

            Assert.Equal(toSeq(order).Map(static row => row.Value), values);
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

    [Fact]
    public async Task ABlockFieldReadsItsSavedInstanceOverrideAfterReopening() {
        FilePath path = FilePath.From(await fixtures.PathAsync("Door tag.3dm")).ThrowIfFail();
        const string Key = "Tag";
        const string Value = "D-27";
        const string Name = "Door tag";
        string formula = FieldFormulas.Text([FieldFormulas.Field(nameof(TextFields.BlockAttributeText), Key, Name, "Unset")]);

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
             from rendered in FieldFormulas.Format(doc, member.AnnotationGeometry.PlainTextWithFields, member, instance, instance)
             select rendered).OnMainThread));

        Assert.Equal(Value, formatted);
    }
}
