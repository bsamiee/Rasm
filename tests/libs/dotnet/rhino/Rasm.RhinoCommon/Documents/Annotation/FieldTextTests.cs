using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Annotation;
using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Events;
using Rasm.Storage.Files;
using Rhino.DocObjects;
using Rhino.Runtime;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Documents.Annotation;

// --- [TESTS] ---------------------------------------------------------------------------

[Collection(typeof(PythonEngine))]
public sealed class FieldTextTests(Fixtures fixtures) {
    [Fact]
    public async Task EachFieldAnswersInItsPlaceAndTextWrittenLikeAFieldStaysText() {
        const string Revision = "rév \"A\" import";
        const string Number = "sheet-Number";
        string literal = $"100% %<{nameof(TextFields.DocumentText)}(\"{Number}\")>%";
        string fields = FieldText.Of(() =>
            $"{literal}{TextFields.DocumentText(Revision)} / {TextFields.DocumentText("unassigned")}{TextFields.DocumentText(Number)}{literal}").ThrowIfFail();
        string title = FieldText.Of(() => $"{literal} {TextFields.DocumentText(Revision)}").ThrowIfFail();

        (Seq<Option<string>> values, string shown) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from stored in IO.lift(() => (doc.Strings.SetString(Revision, "Issued"), doc.Strings.SetString(Number, "A2")))
            from values in FieldText.Values(doc, fields)
            from shown in FieldText.Format(doc, title)
            select (values, shown)));

        Assert.Equal([Some("Issued"), None, Some("A2")], values);
        Assert.Equal($"{literal} Issued", shown);
    }

    [Fact]
    public void WhatRhinoCannotEvaluateIsRefusedWhereItIsWritten() {
        string[] names = [];

        Expect.FailedReason(FieldText.Of(static () => $"{TextFields.DocumentText("client").Trim()}"), RhinoReason.Unsupported);
        Expect.FailedReason(FieldText.Of(static () => $"{TextFields.PageName(),12}"), RhinoReason.Unsupported);
        Assert.True(FieldText.Of(() => $"{names[0]}").RequireFailure().HasException<IndexOutOfRangeException>());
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
        (int back, int forward, string[] shown) = await RhinoHost.RunAsync(RhinoHost.Bound(RhinoHost.Headless(doc =>
            from wall in Layers.Table.Put(doc, "Brick", [])
            let id = wall.Id
            from note in FieldText.Follow(doc, "wall-material", held => Optional(held.Layers.FindId(id)).Map(static layer => layer.Name))
            let read = MainLoop.Turn >> FieldText.Format(doc, note)
            from first in read
            from renamed in Layers.Table.Put(doc, id, [Step.Set(static (Layer layer) => layer.Name, "Stone")])
            from second in read
            from undone in UndoRecords.Move(doc, -1)
            from third in read
            from redone in UndoRecords.Move(doc, 1)
            from fourth in read
            select (undone, redone, new[] { first, second, third, fourth }))));

        Assert.Equal((-1, 1), (back, forward));
        Assert.Equal(["Brick", "Stone", "Brick", "Stone"], shown);
    }

    [Fact]
    public async Task ABlockFieldReadsItsSavedInstanceOverrideAfterReopening() {
        FilePath path = await fixtures.FileAsync("Door tag.3dm");
        string formula = FieldText.Of(static () => $"{TextFields.BlockAttributeText("Tag", "Door tag", "Unset")}").ThrowIfFail();
        Guid id = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from text in use(() => TextEntity.Create(formula, Plane.WorldXY, doc.DimStyles.Current, wrapped: false, 0d, 0d))
            from block in Definitions.Add(doc, new DefinitionMetadata("Door"), Point3d.Origin, [new GeometryPair(text, None)])
            from placed in Instances.Place(doc, block, [Transform.Translation(7d, 11d, 13d)], HashMap(("Tag", "D-27")))
            from saved in RhinoHost.Write(doc, path)
            select Assert.Single(placed)));

        string shown = await RhinoHost.RunAsync(new DocumentSource.Read(path).Use(doc => (
            from instance in IO.lift(() => Assert.IsType<InstanceObject>(doc.Objects.FindId(id)))
            let member = Assert.IsType<TextObject>(Assert.Single(instance.InstanceDefinition.GetObjects()))
            from rendered in FieldText.Format(doc, member.AnnotationGeometry.PlainTextWithFields, member, instance, instance)
            select rendered).OnMainThread));

        Assert.Equal("D-27", shown);
    }
}
