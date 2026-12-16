using LanguageExt.ClassInstances;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rhino.Collections;
using Rhino.Display;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Objects;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class AttributesTests {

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
                from modified in ObjectEdits.Attributes(doc, new ObjectTarget.Ids([setup.Target, setup.Other]), row => row.Id == setup.Target
                    ? [AttributeSteps.Text(HashMap<EqStringOrdinalIgnoreCase, string, Option<string>>(("name", Some("after")), ("retired", Option<string>.None)))]
                    : [])
                let updated = Assert.IsType<PointObject>(doc.Objects.FindId(setup.Target)).Attributes
                select (modified, setup.Target, updated.GetUserString("name"), updated.GetUserString("retired"), updated.GetUserString("kept"),
                    Assert.IsType<PointObject>(doc.Objects.FindId(setup.Other)).Attributes.GetUserString("name"), RhinoHost.Audit(doc))));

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
            from result in IO.liftAsync(environment => Session.StartAsync(ObjectEdits.Attributes(doc, new ObjectTarget.Ids([id]), static _ => [
                    Step.Of<ObjectAttributes>(static staged => staged.SetUserString("name", "mutated")),
                    Step.Of<ObjectAttributes>(static _ => false),
                ]).Scoped(Some(environment))))
            select (result, Assert.IsType<PointObject>(doc.Objects.FindId(id)).Attributes.GetUserString("name"), RhinoHost.Audit(doc))));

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
                Assert.Equal(toHashSet(Seq(removed, retained)), toHashSet(Assert.IsType<PointObject>(doc.Objects.FindId(target)).Attributes.GetHideInDetailOverrides()));
                return target;
            })
            from modified in ObjectEdits.Attributes(doc, new ObjectTarget.Ids([setup]), _ => [AttributeSteps.HiddenInDetails([retained, added, retained])])
            select toSeq(Assert.IsType<PointObject>(doc.Objects.FindId(setup)).Attributes.GetHideInDetailOverrides()).Strict()));

        Assert.Equal(toHashSet(Seq(retained, added)), toHashSet(actual));
    }

    [Fact]
    public async Task ViewportKeepsAModeItOnceInheritedAfterTheDefaultChanges() {
        Guid viewport = Guid.NewGuid();
        Assert.Equal(DisplayModeDescription.ShadedId, await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from id in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            from inherited in ObjectEdits.Attributes(doc, new ObjectTarget.Ids([id]), static _ => [AttributeSteps.DisplayMode(Some(DisplayModeDescription.ShadedId))])
            from stated in ObjectEdits.Attributes(doc, new ObjectTarget.Ids([id]), _ => [AttributeSteps.DisplayMode(Some(DisplayModeDescription.ShadedId), Some(viewport))])
            from changed in ObjectEdits.Attributes(doc, new ObjectTarget.Ids([id]), static _ => [AttributeSteps.DisplayMode(Some(DisplayModeDescription.WireframeId))])
            select Assert.IsType<PointObject>(doc.Objects.FindId(id)).Attributes.GetDisplayModeOverride(viewport))));
    }

    // --- [CUSTOM_STATE]

    [Fact]
    public async Task DefinitionReadsKnownRecordVersion() => Assert.Equal(79, (await DefinitionStateAsync(2)).ThrowIfFail());

    [Theory]
    [InlineData(1)]
    [InlineData(3)]
    public async Task DefinitionRefusesUnknownRecordVersions(int version) => Expect.FailedReason(await DefinitionStateAsync(version), RhinoReason.Unreadable);

    private static Task<Fin<int>> DefinitionStateAsync(int version) {
        DictionaryCodec<int> codec = new("ObjectState", 2, static _ => new ArchivableDictionary(), static stored => stored.Required<int>("state"));
        CustomObjectDefinition<int> definition = new(codec, static (_, _) => IO.fail<GeometryBase>(Error.New("not constructing")), static (value, _) => value) {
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
}
