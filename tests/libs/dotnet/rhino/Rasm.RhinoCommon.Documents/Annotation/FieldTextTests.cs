using CsCheck;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents.Annotation;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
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
                    .Bind(_ => FieldText.Values(doc, text))));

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
    public void WhatRhinoCannotEvaluateIsRefusedWhereItIsWritten() {
        string[] names = [];

        Expect.FailedReason(FieldText.Of(static () => $"{TextFields.DocumentText("client").Trim()}"), RhinoReason.Unsupported);
        Expect.FailedReason(FieldText.Of(static () => $"{TextFields.PageName(),12}"), RhinoReason.Unsupported);
        Assert.True(FieldText.Of(() => $"{names[0]}").IsFail);
    }

    [Fact]
    public async Task APersianNoteReadsFromRightToLeftAroundANumberInTheFormatWritten() {
        FieldText number = FieldText.Of(static () => $"{TextFields.NumPages() + 1.5:0.00}").ThrowIfFail();
        string note = FieldText.Of(() => $"مقیاس {number}").ThrowIfFail();

        string shown = await RhinoHost.RunAsync(RhinoHost.Headless(doc => FieldText.Format(doc, note)));

        Assert.Equal("1.50 \uFEB1\uFE8E\uFBFF\uFED8\uFEE3", shown);
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task AFollowedNameStaysRightThroughARenameItsUndoAndItsRedo() {
        string[] shown = await RhinoHost.RunAsync(RhinoHost.Bound(RhinoHost.Headless(doc =>
            from wall in IO.lift(() => Assert.IsType<Layer>(doc.Layers.FindIndex(doc.Layers.Add("Brick", System.Drawing.Color.Black))).Id)
            from note in FieldText.Follow(doc, "wall-material", held => Optional(held.Layers.FindId(wall)).Map(static layer => layer.Name))
            let read = MainLoop.Turn >> FieldText.Format(doc, note)
            from first in read
            from renamed in Layers.Table.Put(doc, wall, [Step.Set<Layer, string>(static layer => layer.Name, static (layer, name) => layer.Name = name, "Stone")])
            from second in read
            from undone in IO.lift(() => Assert.True(doc.Undo()))
            from third in read
            from redone in IO.lift(() => Assert.True(doc.Redo()))
            from fourth in read
            select new[] { first, second, third, fourth })));

        Assert.Equal(["Brick", "Stone", "Brick", "Stone"], shown);
    }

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
