using LanguageExt.ClassInstances;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rhino.Display;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Objects;

public sealed class AttributesTests {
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
    public async Task ARefusedAttributeStepReportsTheUnfilteredTargetIndexWithoutPublishingEarlierSteps() {
        (Guid id, Fin<Seq<Guid>> refused, string kept) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from locked in use(static () => new ObjectAttributes { Mode = ObjectMode.Locked })
            let skipped = doc.Objects.AddPoint(Point3d.Origin, locked)
            from attributes in use(static () => new ObjectAttributes { Name = "original" })
            let id = doc.Objects.AddPoint(new Point3d(1, 2, 3), attributes)
            from result in ObjectEdits.Attributes(doc, new ObjectTarget.Ids([skipped, id]), static _ => [
                Step.Set<ObjectAttributes, string>(static row => row.Name, static (row, name) => row.Name = name, "changed"),
                Step.Of<ObjectAttributes>(static _ => false),
            ]).Try().Run().As()
            select (id, result, doc.Objects.FindId(id).Attributes.Name)));

        Fault<RhinoReason> fault = refused.RequireFailure().Single<Fault<RhinoReason>>();
        Assert.Equal((Some(RhinoReason.Declined), Some(1)), (fault.Reason, fault.Index));
        Assert.Equal(id, Assert.IsType<Guid>(fault.Subject));
        Assert.Equal("original", kept);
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
                return target;
            })
            from modified in ObjectEdits.Attributes(doc, new ObjectTarget.Ids([setup]), _ => [AttributeSteps.HiddenInDetails([retained, added, retained])])
            select toSeq(Assert.IsType<PointObject>(doc.Objects.FindId(setup)).Attributes.GetHideInDetailOverrides()).Strict()));

        Assert.Distinct(actual);
        Assert.Equal(toHashSet(Seq(retained, added)), toHashSet(actual));
    }

    [Fact]
    public async Task ViewportKeepsAModeItOnceInheritedAfterTheDefaultChanges() {
        Guid viewport = Guid.NewGuid();
        (Guid scoped, Guid fallback) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from id in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            from inherited in ObjectEdits.Attributes(doc, new ObjectTarget.Ids([id]), static _ => [AttributeSteps.DisplayMode(Some(DisplayModeDescription.ShadedId))])
            from stated in ObjectEdits.Attributes(doc, new ObjectTarget.Ids([id]), _ => [AttributeSteps.DisplayMode(Some(DisplayModeDescription.ShadedId), Some(viewport))])
            from changed in ObjectEdits.Attributes(doc, new ObjectTarget.Ids([id]), static _ => [AttributeSteps.DisplayMode(Some(DisplayModeDescription.WireframeId))])
            let attributes = doc.Objects.FindId(id).Attributes
            select (attributes.GetDisplayModeOverride(viewport), attributes.GetDisplayModeOverride(Guid.Empty))));
        Assert.Equal((DisplayModeDescription.ShadedId, DisplayModeDescription.WireframeId), (scoped, fallback));
    }
}
