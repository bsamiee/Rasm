using LanguageExt.ClassInstances;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Objects;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class AttributesTests {

    // --- [EDITS]

    [Fact]
    public async Task SelectiveAttributeEditUpdatesAndRemovesKeysWithoutTouchingOtherObjects() {
        (Seq<Guid> placed, Seq<Guid> changed, Seq<(string?, string?, string?)> texts) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from attributes in use(static () => new ObjectAttributes())
            from placed in IO.lift(() => {
                Assert.True(attributes.SetUserString("name", "before") && attributes.SetUserString("retired", "obsolete") && attributes.SetUserString("kept", "other-key"));
                return Seq(doc.Objects.AddPoint(new Point3d(1, 2, 3), attributes), doc.Objects.AddPoint(new Point3d(5, 6, 7), attributes));
            })
            from changed in ObjectEdits.Attributes(doc, new ObjectTarget.Ids(placed), row => row.Id == placed[0]
                ? [AttributeSteps.Text(HashMap<EqStringOrdinalIgnoreCase, string, Option<string>>(("name", Some("after")), ("retired", Option<string>.None)))]
                : [])
            let texts = placed.Map(id => Assert.IsType<PointObject>(doc.Objects.FindId(id)).Attributes.GetUserStrings())
                .Map(static held => (held.Get("name"), held.Get("retired"), held.Get("kept"))).Strict()
            select (placed, changed, texts)));

        Assert.Equal(placed[0], Assert.Single(changed));
        Assert.Equal(Seq<(string?, string?, string?)>(("after", null, "other-key"), ("before", "obsolete", "other-key")), texts);
    }

    [Fact]
    public async Task ARefusedAttributeStepReportsTheUnfilteredTargetIndexWithoutPublishingEarlierSteps() {
        (Guid id, Fin<Seq<Guid>> refused, string kept) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from locked in use(static () => new ObjectAttributes { Mode = ObjectMode.Locked })
            from attributes in use(static () => new ObjectAttributes { Name = "original" })
            let skipped = doc.Objects.AddPoint(Point3d.Origin, locked)
            let id = doc.Objects.AddPoint(new Point3d(1, 2, 3), attributes)
            from result in ObjectEdits.Attributes(doc, new ObjectTarget.Ids([skipped, id]), static _ => [
                Step.Set(static (ObjectAttributes row) => row.Name, "changed"),
                Step.Of<ObjectAttributes>(static _ => false),
            ]).Try().Run().As()
            select (id, result, Assert.IsType<PointObject>(doc.Objects.FindId(id)).Attributes.Name)));

        Fault<RhinoReason> fault = refused.RequireFailure().Single<Fault<RhinoReason>>();
        Assert.Equal((Some(RhinoReason.Declined), Some(1), id), (fault.Reason, fault.Index, Assert.IsType<Guid>(fault.Subject)));
        Assert.Equal("original", kept);
    }

    [Fact]
    public async Task RemovingTheWiderDecalByCrcPreservesTheNarrowOneWithTheSameTexture() {
        (int Crc, Interval Horizontal, Interval Vertical) survivor = Assert.Single(await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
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
            from placed in Swept(doc, id)
            let removed = Assert.Single(placed, static decal => decal.Horizontal.Length > Math.PI / 2)
            from changed in ObjectEdits.Attributes(doc, new ObjectTarget.Ids([id]), _ => [AttributeSteps.Decals(new DecalEdit.Remove(removed.Crc))])
            from left in Swept(doc, id)
            select left)));

        Assert.Equal((new Interval(0, Math.PI / 4), new Interval(-0.5, 0.5)), (survivor.Horizontal, survivor.Vertical));

        static IO<Seq<(int Crc, Interval Horizontal, Interval Vertical)>> Swept(RhinoDoc doc, Guid id)
            => IO.lift(() => toSeq(Assert.IsType<PointObject>(doc.Objects.FindId(id)).Attributes.Decals).Map(static decal => {
                using Decal held = decal;
                held.HorzSweep(out double left, out double right);
                held.VertSweep(out double low, out double high);
                return (held.CRC, new Interval(left, right), new Interval(low, high));
            }).Strict());
    }

    // --- [VIEWPORT_OVERRIDES]

    [Fact]
    public async Task HiddenDetailOverridesReplaceJustTheOldSet() {
        (Guid retained, Guid added, Guid visible) = (Guid.NewGuid(), Guid.NewGuid(), Guid.NewGuid());
        (Seq<Guid> hidden, Guid mode) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from attributes in use(static () => new ObjectAttributes())
            from shaded in use(Calls.Of(static () => DisplayModeDescription.GetDisplayMode(DisplayModeDescription.ShadedId)))
            from id in IO.lift(() => {
                attributes.SetDisplayModeOverride(shaded, visible);
                attributes.AddHideInDetailOverride(Guid.Empty);
                attributes.AddHideInDetailOverride(Guid.NewGuid());
                attributes.AddHideInDetailOverride(retained);
                return doc.Objects.AddPoint(Point3d.Origin, attributes);
            })
            from modified in ObjectEdits.Attributes(doc, new ObjectTarget.Ids([id]), _ => [AttributeSteps.HiddenInDetails([retained, added, retained])])
            let updated = Assert.IsType<PointObject>(doc.Objects.FindId(id)).Attributes
            select (toSeq(updated.GetHideInDetailOverrides()).Strict(), updated.GetDisplayModeOverride(visible))));

        Assert.Equal<Guid>(Seq(retained, added).Order(), hidden.Order());
        Assert.Equal(DisplayModeDescription.ShadedId, mode);
    }

    [Fact]
    public async Task ViewportKeepsAModeItOnceInheritedAfterTheDefaultChanges() {
        Guid viewport = Guid.NewGuid();
        Step<ObjectAttributes> scoped = AttributeSteps.DisplayMode(Some(DisplayModeDescription.ShadedId), Some(viewport));
        Step<ObjectAttributes> clear = AttributeSteps.DisplayMode(None, Some(viewport));
        (bool inherited, bool held, Guid pinned, bool cleared, Guid fallback) = await RhinoHost.RunAsync(RhinoHost.Headless(doc => {
            IO<ObjectAttributes> Written(Guid id, Step<ObjectAttributes> step)
                => ObjectEdits.Attributes(doc, new ObjectTarget.Ids([id]), _ => [step]).Map(_ => Assert.IsType<PointObject>(doc.Objects.FindId(id)).Attributes);
            return from id in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
                   from shaded in Written(id, AttributeSteps.DisplayMode(Some(DisplayModeDescription.ShadedId)))
                   let inherited = EditStage.Held(shaded, [scoped])
                   from stated in Written(id, scoped)
                   let held = EditStage.Held(stated, [scoped])
                   from changed in Written(id, AttributeSteps.DisplayMode(Some(DisplayModeDescription.WireframeId)))
                   let pinned = changed.GetDisplayModeOverride(viewport)
                   from after in Written(id, clear)
                   select (inherited, held, pinned, EditStage.Held(after, [clear]), after.GetDisplayModeOverride(viewport));
        }));

        Assert.Equal((false, true, true), (inherited, held, cleared));
        Assert.Equal((DisplayModeDescription.ShadedId, DisplayModeDescription.WireframeId), (pinned, fallback));
    }
}
