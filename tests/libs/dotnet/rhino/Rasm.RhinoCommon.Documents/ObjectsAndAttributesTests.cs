using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Contents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Objects;
using Rhino.Collections;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class ObjectsAndAttributesTests {

    // --- [ATTRIBUTES]

    [Fact]
    public async Task SelectiveAttributeEditUpdatesAndRemovesKeysWithoutTouchingOtherObjects() {
        (Seq<Guid> changed, Guid target, string name, string? retired, string kept, string untouched, (bool Valid, string Log) audit) =
            await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
                from attributes in use(static () => new ObjectAttributes())
                from setup in IO.lift(() => {
                    Assert.True(attributes.SetUserString("name", "before"));
                    Assert.True(attributes.SetUserString("retired", "obsolete"));
                    Assert.True(attributes.SetUserString("kept", "other-key"));
                    return (Target: doc.Objects.AddPoint(new Point3d(1, 2, 3), attributes), Other: doc.Objects.AddPoint(new Point3d(5, 6, 7), attributes));
                })
                from modified in AttributeEdits.Modify(doc, [doc.Objects.FindId(setup.Target), doc.Objects.FindId(setup.Other)],
                    row => row.Id == setup.Target ? AttributeEdits.UserStrings(HashMap(("name", Some("after")), ("retired", Option<string>.None))) : [],
                    quiet: true)
                let updated = doc.Objects.FindId(setup.Target).Attributes
                select (modified, setup.Target, updated.GetUserString("name"), updated.GetUserString("retired"), updated.GetUserString("kept"),
                    doc.Objects.FindId(setup.Other).Attributes.GetUserString("name"), RhinoHost.Audit(doc))));

        Assert.Equal(target, Assert.Single(changed));
        Assert.Equal("after", name);
        Assert.Null(retired);
        Assert.Equal("other-key", kept);
        Assert.Equal("before", untouched);
        Assert.True(audit.Valid, audit.Log);
    }

    [Fact]
    public async Task RefusedAttributeStepNeverPublishesEarlierStagedChanges() {
        (Fin<Seq<Guid>> refused, string kept, (bool Valid, string Log) audit) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from attributes in use(static () => new ObjectAttributes())
            from id in IO.lift(() => {
                Assert.True(attributes.SetUserString("name", "original"));
                return doc.Objects.AddPoint(Point3d.Origin, attributes);
            })
            from result in IO.liftVAsync(environment => AttributeEdits.Modify(doc, [doc.Objects.FindId(id)], static _ => [
                    Step.Of<ObjectAttributes>(static staged => staged.SetUserString("name", "mutated")),
                    Step.Of<ObjectAttributes>(static _ => false),
                ], quiet: true).RunSafeAsync(environment))
            select (result, doc.Objects.FindId(id).Attributes.GetUserString("name"), RhinoHost.Audit(doc))));

        Expect.FailedReason(refused, RhinoReason.Declined);
        Assert.Equal("original", kept);
        Assert.True(audit.Valid, audit.Log);
    }

    [Fact]
    public async Task HiddenDetailOverridesReplaceJustTheOldSet() {
        Guid removed = Guid.NewGuid();
        Guid retained = Guid.NewGuid();
        Guid added = Guid.NewGuid();
        Seq<Guid> actual = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from attributes in use(static () => new ObjectAttributes())
            from setup in IO.lift(() => {
                attributes.AddHideInDetailOverride(removed);
                attributes.AddHideInDetailOverride(retained);
                Guid target = doc.Objects.AddPoint(Point3d.Origin, attributes);
                Assert.Equal(toHashSet(Seq(removed, retained)), toHashSet(doc.Objects.FindId(target).Attributes.GetHideInDetailOverrides()));
                return target;
            })
            from modified in AttributeEdits.Modify(doc, [doc.Objects.FindId(setup)], _ => [AttributeEdits.HiddenInDetails([retained, added, retained])], quiet: true)
            select toSeq(doc.Objects.FindId(setup).Attributes.GetHideInDetailOverrides()).Strict()));

        Assert.Equal(toHashSet(Seq(retained, added)), toHashSet(actual));
    }

    // --- [CUSTOM_STATE]

    [Fact]
    public async Task DefinitionReadsKnownRecordVersion()
        => Assert.Equal(79, (await DefinitionStateAsync(2)).ThrowIfFail());

    [Theory]
    [InlineData(1)]
    [InlineData(3)]
    public async Task DefinitionRefusesUnknownRecordVersions(int version)
        => Expect.FailedReason(await DefinitionStateAsync(version), RhinoReason.Unreadable);

    private static Task<Fin<int>> DefinitionStateAsync(int version) {
        DictionaryCodec<int> codec = new("ObjectState", 2, static _ => new ArchivableDictionary(), static stored => stored.Required<int>("state"));
        ObjectDefinition<int> definition = new(codec, static (_, _) => IO.fail<GeometryBase>(Error.New("not constructing")), static (value, _) => value) {
            Shell = static _ => Fault.Of(RhinoReason.Unsupported, "not constructing"),
        };
        return RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from point in use(static () => new Point(new Point3d(1, 2, 3)))
            from id in IO.lift(() => {
                ArchivableDictionary raw = new() { Version = version };
                Assert.True(raw.Set("state", 79));
                Assert.True(point.UserDictionary.Set(codec.Name, raw));
                return doc.Objects.Add(point);
            })
            select definition.State(doc.Objects.FindId(id))));
    }

    // --- [STATISTICS]

    [Fact]
    public async Task StatisticsCountHiddenAndLockedObjectsAndMeasureNestedLayerDepth() {
        (DocumentStatistics statistics, Guid root, Guid child, Guid leaf, (bool Valid, string Log) audit) =
            await RhinoHost.RunAsync(RhinoHost.Headless(static doc => IO.lift(() => {
                using Layer root = new() { Name = "Structure" };
                int rootIndex = doc.Layers.Add(root);
                using Layer child = new() { Name = "Frame", ParentLayerId = doc.Layers[rootIndex].Id };
                int childIndex = doc.Layers.Add(child);
                using Layer leaf = new() { Name = "Bracing", ParentLayerId = doc.Layers[childIndex].Id };
                int leafIndex = doc.Layers.Add(leaf);
                using ObjectAttributes rootAttributes = new() { LayerIndex = rootIndex };
                using ObjectAttributes leafAttributes = new() { LayerIndex = leafIndex };
                Guid visible = doc.Objects.AddPoint(new Point3d(1, 2, 3), rootAttributes);
                Guid hidden = doc.Objects.AddPoint(new Point3d(4, 5, 6), leafAttributes);
                Guid locked = doc.Objects.AddLine(Point3d.Origin, new Point3d(3, 4, 5), leafAttributes);
                Assert.DoesNotContain(Guid.Empty, new[] { visible, hidden, locked });
                Assert.True(doc.Objects.Hide(hidden, ignoreLayerMode: true));
                Assert.True(doc.Objects.Lock(locked, ignoreLayerMode: true));
                return (Root: doc.Layers[rootIndex].Id, Child: doc.Layers[childIndex].Id, Leaf: doc.Layers[leafIndex].Id);
            }).Bind(ids => DocumentStatistics.Read(doc).Map(statistics => (statistics, ids.Root, ids.Child, ids.Leaf, RhinoHost.Audit(doc))))));

        Assert.Equal(3, statistics.ObjectCount);
        Assert.Equal(2, statistics.Kinds[ObjectType.Point]);
        Assert.Equal(1, statistics.Kinds[ObjectType.Curve]);
        Assert.Equal(1, statistics.Modes[ObjectMode.Normal]);
        Assert.Equal(1, statistics.Modes[ObjectMode.Hidden]);
        Assert.Equal(1, statistics.Modes[ObjectMode.Locked]);
        Assert.Equal(1, statistics.LayerUsage[root]);
        Assert.Equal(2, statistics.LayerUsage[leaf]);
        Assert.False(statistics.LayerUsage.ContainsKey(child));
        Assert.Equal((0, 1, 2, 3), (statistics.LayerDepths[root], statistics.LayerDepths[child], statistics.LayerDepths[leaf], statistics.LayerLevelCount));
        Assert.Equal(3, statistics.Spaces[ActiveSpace.ModelSpace]);
        Assert.Equal(3, statistics.MaterialSources[ObjectMaterialSource.MaterialFromLayer]);
        Assert.True(audit.Valid, audit.Log);
    }
}
