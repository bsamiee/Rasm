using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using Grasshopper2.Bake;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Parameters.Special;
using LanguageExt.ClassInstances;
using Rasm.Grasshopper.Solutions;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Render.Materials;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.FileIO;
using Xunit;

namespace Rasm.Grasshopper.Tests.Solutions;

// --- [TESTS] ---------------------------------------------------------------------------

[Collection(typeof(Grasshopper2PlugIn))]
public sealed class BakeTests(Fixtures fixtures) {
    private static readonly ComponentIndex s_top = new(ComponentIndexType.BrepFace, 5);

    [Fact]
    public Task OneUndoRestoresReplacedAndPrunedSlotsWithoutTouchingASameNamedProcess()
        => RhinoHost.RunAsync(RhinoHost.Headless(static target =>
            from process in IO.lift(Guid.NewGuid)
            from first in new Bake("span", process, Points(3, 7)).Into(target)
            from unrelated in new Bake("span", Guid.NewGuid(), Points(29)).Into(target)
            from second in new Bake("span", process, Points(13)).Into(target)
            from replaced in IO.lift(() => {
                Assert.Equal(first.Objects[0], Assert.Single(second.Objects));
                Assert.Equal(13d, Assert.IsType<PointObject>(target.Objects.FindId(first.Objects[0])).PointGeometry.Location.X);
                Assert.Null(target.Objects.FindId(first.Objects[1]));
            })
            from undone in UndoRecords.Undo(target)
            from restored in IO.lift(() => Assert.Equal([3d, 7d], first.Objects.Map(id => Assert.IsType<PointObject>(target.Objects.FindId(id)).PointGeometry.Location.X)))
            from redone in UndoRecords.Redo(target)
            from observed in IO.lift(() => {
                Assert.Equal(13d, Assert.IsType<PointObject>(target.Objects.FindId(first.Objects[0])).PointGeometry.Location.X);
                Assert.Null(target.Objects.FindId(first.Objects[1]));
                Assert.Equal(29d, Assert.IsType<PointObject>(target.Objects.FindId(Assert.Single(unrelated.Objects))).PointGeometry.Location.X);
            })
            select unit));

    [Fact]
    public Task AFailureAtTheSecondFileReplacementLeavesTheWholePreviousBakeIntact()
        => RhinoHost.RunAsync((
            from target in use(static () => new File3dm())
            from refusal in use(static () => new ClippingPlaneSurface(Plane.WorldXY))
            let process = Guid.NewGuid()
            from originals in new Bake("span", process, Points(3, 7, 11)).Into(target)
            let replacement = new Bake("span", process, Points(13, 17)).Of<Point3d>((_, pear) => pear.Item.X > 13d
                ? [new ModelPart(refusal)] : [new ModelPart(new Point(pear.Item))])
            from refused in replacement.Into(target).Try().Run().As()
            from reopened in use(() => Assert.IsType<File3dm>(File3dm.FromByteArray(target.ToByteArray())))
            from observed in IO.lift(() => {
                Assert.True(refused.RequireFailure().HasException<NotSupportedException>());
                Assert.Equal(3, reopened.Objects.Count);
                Assert.Equal([3d, 7d, 11d], originals.Objects.Map(id => Assert.IsType<Point>(Assert.IsType<File3dmObject>(reopened.Objects.FindId(id)).Geometry).Location.X));
            })
            select unit).Bracket().OnMainThread);

    public static TheoryData<StashOverwriteMode, double[], BakeDataState[]> Reconciliation
        => new() {
            { StashOverwriteMode.Overwrite, [31], [BakeDataState.Valid] },
            { StashOverwriteMode.Skip, [13], [BakeDataState.Expired] },
            { StashOverwriteMode.Sever, [13, 31], [BakeDataState.None, BakeDataState.Valid] },
        };

    [Theory]
    [MemberData(nameof(Reconciliation))]
    public Task AManualMoveIsOverwrittenSkippedOrDetachedAccordingToTheUpdatePolicy(StashOverwriteMode mode, double[] positions, BakeDataState[] states)
        => RhinoHost.RunAsync(RhinoHost.Headless(target =>
            from process in IO.lift(Guid.NewGuid)
            from original in new Bake("span", process, Points(3)).Into(target)
            let id = Assert.Single(original.Objects)
            from moved in IO.lift(() => {
                Assert.True(target.Objects.Replace(id, new Point3d(13, 0, 0)));
                Assert.Equal(BakeDataState.Expired, State(target, Assert.IsType<PointObject>(target.Objects.FindId(id))));
            })
            from written in new Bake("span", process, Points(31)) { Edited = mode }.Into(target)
            from observed in IO.lift(() => {
                PointObject[] points = [.. target.Objects.GetObjectList(ObjectType.Point).OfType<PointObject>().OrderBy(static point => point.PointGeometry.Location.X)];
                Assert.Equal(positions, points.Select(static point => point.PointGeometry.Location.X));
                Assert.Equal(states, points.Select(point => State(target, point)));
                Assert.Equal(id, points[0].Id);
                Assert.Equal(mode is StashOverwriteMode.Skip ? [] : new[] { points[^1].Id }, written.Objects);
                Assert.Equal(mode is StashOverwriteMode.Skip ? new[] { id } : [], written.Edited);
            })
            select unit));

    [Fact]
    public async Task UpdatingAReopenedRaggedTreeReplacesMatchingSlotsAndPrunesOnlyThatProcess() {
        string path = await fixtures.PathAsync("parts.3dm");
        await RhinoHost.RunAsync((
            from file in use(static () => new File3dm())
            from fallback in use(static () => new ObjectAttributes { Name = "template" })
            let process = Guid.NewGuid()
            let front = new MetaData(("Piece", "front"))
            let back = new MetaData(("Piece", "back"))
            from loose in new Bake("span", None, Points(41)).Into(file)
            from first in new Bake("span", process, Garden.TreeFromArrays<Point3d>([[new(3, 0, 0)], [new(7, 0, 0), new(11, 0, 0)]],
                [[front], [back, front]])) { Pattern = new UserPattern { Name = "baked" }, Fallback = Some(fallback) }.Into(file)
            from saved in IO.lift(() => Assert.True(file.Write(path, 0)))
            from read in use(() => Assert.IsType<File3dm>(File3dm.Read(path)))
            from inspected in IO.lift(() => {
                Assert.Equal("template", fallback.Name);
                Assert.Equal([(0, 0, 0, 3d, "front"), (1, 0, 0, 7d, "back"), (1, 1, 0, 11d, "front")], first.Objects.Map(id => {
                    File3dmObject obj = Assert.IsType<File3dmObject>(read.Objects.FindId(id));
                    Assert.Equal(BakeDataState.Valid, BakeKey.HarvestFromObject(obj, out BakeKey key));
                    Assert.Equal(process, key.ProcessGuid);
                    Assert.Equal("baked", obj.Attributes.Name);
                    return (key.TwigIndex, key.ItemIndex, key.PartIndex, Assert.IsType<Point>(obj.Geometry).Location.X, obj.Attributes.GetUserString("Piece"));
                }));
            })
            from next in new Bake("span", process, Points(19)).Into(read)
            from updated in IO.lift(() => {
                Assert.Equal(2, read.Objects.Count);
                Assert.Equal(41d, Assert.IsType<Point>(Assert.IsType<File3dmObject>(read.Objects.FindId(Assert.Single(loose.Objects))).Geometry).Location.X);
                Assert.All(first.Objects, id => Assert.Null(read.Objects.FindId(id)));
                File3dmObject replacement = Assert.IsType<File3dmObject>(read.Objects.FindId(Assert.Single(next.Objects)));
                Assert.Equal(19d, Assert.IsType<Point>(replacement.Geometry).Location.X);
                Assert.Equal(BakeDataState.Valid, BakeKey.HarvestFromObject(replacement, out BakeKey key));
                Assert.Equal((process, 0, 0, 0), (key.ProcessGuid, key.TwigIndex, key.ItemIndex, key.PartIndex));
            })
            select unit).Bracket().OnMainThread);
    }

    [Fact]
    public Task FillingAHoleAfterAnEmptyBranchKeepsTheLaterItemsObjectIdentity()
        => RhinoHost.RunAsync(RhinoHost.Headless(static target =>
            from process in IO.lift(Guid.NewGuid)
            let sparse = Garden.TreeFromArrays([[], [Point3d.Origin, new(7, 0, 0)]], nulls: [[], [true, false]])
            from first in new Bake("stock", process, sparse).Into(target)
            let id = Assert.Single(first.Objects)
            let filled = Garden.TreeFromArrays<Point3d>([[], [new(5, 0, 0), new(13, 0, 0)]])
            from next in new Bake("stock", process, filled).Into(target)
            from observed in IO.lift(() => {
                Assert.NotEqual(id, next.Objects[0]);
                Assert.Equal(id, next.Objects[1]);
                PointObject retained = Assert.IsType<PointObject>(target.Objects.FindId(id));
                Assert.Equal(13d, retained.PointGeometry.Location.X);
                Assert.Equal(BakeDataState.Valid, BakeKey.HarvestFromObject(retained, out BakeKey key));
                Assert.Equal((1, 1, 0), (key.TwigIndex, key.ItemIndex, key.PartIndex));
            })
            select unit));

    [Fact]
    public Task AddingAnotherCopyLeavesTheOriginalAndUpdatingConsolidatesDuplicateSlots()
        => RhinoHost.RunAsync((
            from file in use(static () => new File3dm())
            let process = Guid.NewGuid()
            from first in new Bake("stock", process, Points(3, 5)).Into(file)
            from extra in new Bake("stock", process, Points(7)) { Mode = BakeUpdateMode.Add }.Into(file)
            from added in IO.lift(() => {
                Assert.DoesNotContain(Assert.Single(extra.Objects), first.Objects);
                Assert.Equal([3d, 5d, 7d], Conversions.Rows(file.Objects).Map(static row => Assert.IsType<Point>(row.Geometry).Location.X).Order());
            })
            from updated in new Bake("stock", process, Points(11)).Into(file)
            from reopened in use(() => Assert.IsType<File3dm>(File3dm.FromByteArray(file.ToByteArray())))
            from observed in IO.lift(() => {
                File3dmObject only = Assert.Single(reopened.Objects);
                Assert.Equal(Assert.Single(updated.Objects), only.Attributes.ObjectId);
                Assert.Equal(11d, Assert.IsType<Point>(only.Geometry).Location.X);
            })
            select unit).Bracket().OnMainThread);

    [Fact]
    public Task BakingAgainWritesTheOneBrickThatChangedAndLeavesAnEditedBrickAlone()
        => RhinoHost.RunAsync(RhinoHost.Headless(static target =>
            from process in IO.lift(Guid.NewGuid)
            from first in Wall(process, 0.4f, 0, 1, 2, 3).Into(target)
            from edited in IO.lift(() => {
                using ObjectAttributes attributes = Brick(target, first.Objects[3]).Attributes.Duplicate();
                Assert.True(attributes.SetUserString("Course", "reserved"));
                Assert.True(target.Objects.ModifyAttributes(first.Objects[3], attributes, quiet: true));
            })
            let clay = Brick(target, first.Objects[0]).RenderMaterial.Id
            from same in Wall(process, 0.4f, 0, 1, 2, 3).Into(target)
            from moved in Wall(process, 0.8f, 0, 1, 2.5, 3).Into(target)
            from shifted in Wall(process, 0.8f, 5, 0, 1, 2.5, 3).Into(target)
            from observed in IO.lift(() => {
                Assert.Equal((0, 0, 0), (same.Created.Count, same.Changed.Count, same.Removed.Count));
                Assert.Equal([first.Objects[2]], moved.Changed);
                Assert.Empty(moved.Created);
                Assert.Empty(shifted.Changed);
                Assert.Equal(Assert.Single(shifted.Created), shifted.Objects[0]);
                Assert.Equal(first.Objects.Take(3), shifted.Objects.Skip(1));
                Assert.All([same, moved, shifted], baked => Assert.Equal([first.Objects[3]], baked.Edited));
                Assert.Equal([5d, 0d, 1d, 2.5d], shifted.Objects.Map(id => Brick(target, id).InsertionPoint.X));
                Assert.Equal((3d, "reserved"), (Brick(target, first.Objects[3]).InsertionPoint.X, Brick(target, first.Objects[3]).Attributes.GetUserString("Course")));
                Assert.Equal(clay, Brick(target, shifted.Objects[0]).RenderMaterial.Id);
                Assert.True(Brick(target, shifted.Objects[0]).RenderMaterial.Fields.TryGetValue(Rhino.Render.ParameterNames.PhysicallyBased.Roughness, out double roughness));
                Assert.Equal(0.8d, roughness, tolerance: 1e-6);
                Assert.Single(target.InstanceDefinitions.GetList(ignoreDeleted: true));
            })
            select unit));

    [Fact]
    [Trait(nameof(UnsupportedOSPlatformAttribute), nameof(OSPlatform.Linux))]
    public Task OneUndoRemovesAWallWithItsBlockLayersMaterialsAndFaceOverride()
        => RhinoHost.RunAsync(RhinoHost.Headless(static target =>
            from process in IO.lift(Guid.NewGuid)
            from baked in Wall(process, 0.4f, 0, 1, 2).Into(target)
            from observed in IO.lift(() => {
                RhinoObject member = Assert.Single(Assert.Single(target.InstanceDefinitions.GetList(ignoreDeleted: true)).GetObjects());
                Assert.Equal("Sill", member.GetRenderMaterial(s_top)?.Name);
                Assert.Equal(["Clay", "Sill"], target.RenderMaterials.Select(static material => material.Name).Order());
                Assert.Equal(["Wall::Low", "Wall::Low", "Wall::High"], baked.Objects.Map(id => target.Layers[Brick(target, id).Attributes.LayerIndex].FullPath));
                Assert.All(baked.Objects, id => Assert.Equal(("Clay", "stretcher"),
                    (Brick(target, id).RenderMaterial.Name, Brick(target, id).Attributes.GetUserString("Course"))));
            })
            from undone in UndoRecords.Undo(target)
            from cleared in IO.lift(() => {
                Assert.All(baked.Objects, id => Assert.Null(target.Objects.FindId(id)));
                Assert.Empty(target.InstanceDefinitions.GetList(ignoreDeleted: true));
                Assert.Empty(target.RenderMaterials);
                Assert.True(target.Layers.FindByFullPath("Wall::Low", RhinoMath.UnsetIntIndex) < 0);
                Assert.Equal(0, target.Strings.Count);
            })
            select unit));

    private static Tree<Point3d> Points(params double[] xs) => Garden.TreeFromList(xs.Select(static x => new Point3d(x, 0, 0)));

    private static Bake Wall(Guid process, float roughness, params double[] xs) {
        PartBlock brick = new(new("Stretcher"), [new ModelPart(Brep.CreateFromBox(new BoundingBox(0, 0, 0, 0.215, 0.1025, 0.065))) {
            Faces = [(s_top, new PartMaterial("Sill", new PhysicalMaterial { BaseColor = new Color4f(0.6f, 0.6f, 0.55f, 1f) }))],
        }]);
        PartMaterial clay = new("Clay", new PhysicalMaterial { BaseColor = new Color4f(0.5f, 0.2f, 0.1f, 1f), Roughness = roughness });
        return new Bake("wall", process, Points(xs)).Of<Point3d>((_, pear) => [brick.At(Transform.Translation(new Vector3d(pear.Item))) with {
            Layer = Some(pear.Item.X < 2d ? "Wall::Low" : "Wall::High"),
            Material = Some(clay),
            Attributes = [AttributeSteps.Text(HashMap<EqStringOrdinalIgnoreCase, string, Option<string>>(("Course", Some("stretcher"))))],
        }]);
    }

    private static InstanceObject Brick(RhinoDoc document, Guid id) => Assert.IsType<InstanceObject>(document.Objects.FindId(id));

    private static BakeDataState State(RhinoDoc document, RhinoObject held) => ((BakeTarget)document).Harvest(held).Map(static row => row.State).IfNone(BakeDataState.None);
}
