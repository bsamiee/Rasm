using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using LanguageExt.ClassInstances;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Objects;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class AttributesTests {

    // --- [EDITS]

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public async Task SelectiveAttributeEditUpdatesAndRemovesKeysWithoutTouchingOtherObjects() {
        (Seq<Guid> changed, Guid target, string name, string? retired, string kept, string untouched) =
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
                    Assert.IsType<PointObject>(doc.Objects.FindId(setup.Other)).Attributes.GetUserString("name"))));

        Assert.Equal(target, Assert.Single(changed));
        Assert.Equal("after", name);
        Assert.Null(retired);
        Assert.Equal("other-key", kept);
        Assert.Equal("before", untouched);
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
            select (id, result, Assert.IsType<PointObject>(doc.Objects.FindId(id)).Attributes.Name)));

        Fault<RhinoReason> fault = refused.RequireFailure().Single<Fault<RhinoReason>>();
        Assert.Equal((Some(RhinoReason.Declined), Some(1)), (fault.Reason, fault.Index));
        Assert.Equal(id, Assert.IsType<Guid>(fault.Subject));
        Assert.Equal("original", kept);
    }

    [Fact]
    public async Task RemovingTheWiderDecalByCrcPreservesTheNarrowOneWithTheSameTexture() {
        (Interval horizontal, Interval vertical) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from attributes in use(doc.CreateDefaultAttributes)
            let settings = new DecalCreateParams {
                TextureInstanceId = Guid.NewGuid(),
                DecalMapping = DecalMapping.Spherical,
                Radius = 1,
                VectorUp = Vector3d.ZAxis,
                VectorAcross = Vector3d.XAxis,
            }
            from narrow in use(() => Decal.Create(settings))
            from wide in use(() => Decal.Create(settings))
            from id in IO.lift(() => {
                narrow.SetHorzSweep(0, Math.PI / 4);
                narrow.SetVertSweep(-0.5, 0.5);
                wide.SetHorzSweep(0, Math.PI);
                wide.SetVertSweep(-0.25, 0.25);
                attributes.Decals.Add(narrow);
                attributes.Decals.Add(wide);
                return doc.Objects.AddPoint(Point3d.Origin, attributes);
            })
            from decals in Scopes.Acquired(IO.lift(() => toSeq(Assert.IsType<PointObject>(doc.Objects.FindId(id)).Attributes.Decals).Strict()))
            let removed = Assert.Single(decals, static decal => {
                decal.HorzSweep(out double left, out double right);
                return right - left > Math.PI / 2;
            })
            from changed in ObjectEdits.Attributes(doc, new ObjectTarget.Ids([id]), _ => [AttributeSteps.Decals(new DecalEdit.Remove(unchecked((uint)removed.CRC)))])
            from survivor in use(() => Assert.Single(Assert.IsType<PointObject>(doc.Objects.FindId(id)).Attributes.Decals))
            from angles in IO.lift(() => {
                survivor.HorzSweep(out double left, out double right);
                survivor.VertSweep(out double bottom, out double top);
                return (new Interval(left, right), new Interval(bottom, top));
            })
            select angles));

        Assert.Equal(new Interval(0, Math.PI / 4), horizontal);
        Assert.Equal(new Interval(-0.5, 0.5), vertical);
    }

    // --- [VIEWPORT_OVERRIDES]

    [Fact]
    public async Task HiddenDetailOverridesReplaceJustTheOldSet() {
        Guid retained = Guid.NewGuid();
        Guid added = Guid.NewGuid();
        Guid visible = Guid.NewGuid();
        (Seq<Guid> actual, Guid mode) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from attributes in use(static () => new ObjectAttributes())
            from shaded in use(Calls.Of(() => DisplayModeDescription.GetDisplayMode(DisplayModeDescription.ShadedId)))
            from setup in IO.lift(() => {
                attributes.SetDisplayModeOverride(shaded, visible);
                attributes.AddHideInDetailOverride(Guid.Empty);
                attributes.AddHideInDetailOverride(Guid.NewGuid());
                attributes.AddHideInDetailOverride(retained);
                return doc.Objects.AddPoint(Point3d.Origin, attributes);
            })
            from modified in ObjectEdits.Attributes(doc, new ObjectTarget.Ids([setup]), _ => [AttributeSteps.HiddenInDetails([retained, added, retained])])
            let updated = Assert.IsType<PointObject>(doc.Objects.FindId(setup)).Attributes
            select (toSeq(updated.GetHideInDetailOverrides()).Strict(), updated.GetDisplayModeOverride(visible))));

        Assert.Equal(DisplayModeDescription.ShadedId, mode);
        Assert.Distinct(actual);
        Assert.Equal(toHashSet(Seq(retained, added)), toHashSet(actual));
    }

    [Fact]
    public async Task ViewportKeepsAModeItOnceInheritedAfterTheDefaultChanges() {
        Guid viewport = Guid.NewGuid();
        Step<ObjectAttributes> scoped = AttributeSteps.DisplayMode(Some(DisplayModeDescription.ShadedId), Some(viewport));
        Step<ObjectAttributes> clear = AttributeSteps.DisplayMode(None, Some(viewport));
        (bool inherited, bool held, Guid pinned, bool cleared, Guid fallback) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from id in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            let target = new ObjectTarget.Ids([id])
            let read = IO.lift(() => Assert.IsType<PointObject>(doc.Objects.FindId(id)).Attributes)
            let pinnedMode = read.Map(row => EditStage.Held(row, [scoped]))
            from initial in ObjectEdits.Attributes(doc, target, static _ => [AttributeSteps.DisplayMode(Some(DisplayModeDescription.ShadedId))])
            from inherited in pinnedMode
            from stated in ObjectEdits.Attributes(doc, target, _ => [scoped])
            from held in pinnedMode
            from changed in ObjectEdits.Attributes(doc, target, static _ => [AttributeSteps.DisplayMode(Some(DisplayModeDescription.WireframeId))])
            from pinned in read.Map(row => row.GetDisplayModeOverride(viewport))
            from removed in ObjectEdits.Attributes(doc, target, _ => [clear])
            from after in read
            select (inherited, held, pinned, EditStage.Held(after, [clear]), after.GetDisplayModeOverride(viewport))));

        Assert.False(inherited);
        Assert.True(held);
        Assert.Equal(DisplayModeDescription.ShadedId, pinned);
        Assert.True(cleared);
        Assert.Equal(DisplayModeDescription.WireframeId, fallback);
    }
}
