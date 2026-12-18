using Grasshopper2.Bake;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Parameters.Special;
using Rasm.Grasshopper.Data;
using Rasm.Grasshopper.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.DocObjects;
using Rhino.FileIO;
using Xunit;

namespace Rasm.Grasshopper.Tests.Documents;

[Collection(typeof(Grasshopper2PlugIn))]
public sealed class BakeTests(Fixtures fixtures) {
    [Fact]
    public Task OneUndoRestoresReplacedAndPrunedSlotsWithoutTouchingASameNamedProcess()
        => RhinoHost.RunAsync(RhinoHost.Headless(static target =>
            from process in IO.lift(Guid.NewGuid)
            from first in new Bake("span", process, Points(3, 7)).Into(target)
            from unrelated in new Bake("span", Guid.NewGuid(), Points(29)).Into(target)
            from second in new Bake("span", process, Points(13)).Into(target)
            from replaced in IO.lift(() => {
                Assert.Equal(first[0], Assert.Single(second));
                Assert.Equal(13d, Assert.IsType<PointObject>(target.Objects.FindId(first[0])).PointGeometry.Location.X);
                Assert.Null(target.Objects.FindId(first[1]));
            })
            from undone in UndoRecords.Undo(target)
            from restored in IO.lift(() => Assert.Equal([3d, 7d], first.Map(id => Assert.IsType<PointObject>(target.Objects.FindId(id)).PointGeometry.Location.X)))
            from redone in UndoRecords.Redo(target)
            from observed in IO.lift(() => {
                Assert.Equal(13d, Assert.IsType<PointObject>(target.Objects.FindId(first[0])).PointGeometry.Location.X);
                Assert.Null(target.Objects.FindId(first[1]));
                Assert.Equal(29d, Assert.IsType<PointObject>(target.Objects.FindId(Assert.Single(unrelated))).PointGeometry.Location.X);
            })
            select unit));

    [Fact]
    public Task AFailureAtTheSecondFileReplacementLeavesTheWholePreviousBakeIntact()
        => RhinoHost.RunAsync((
            from target in use(static () => new File3dm())
            let process = Guid.NewGuid()
            from originals in new Bake("span", process, Points(3, 7, 11)).Into(target)
            let replacement = new Bake("span", process, Points(13, 17)) {
                Styled = static (pear, attributes) => pear.Item is Point3d { X: 17 } ? throw new InvalidDataException(nameof(Point3d.X)) : attributes,
            }
            from refused in replacement.Into(target).Try().Run().As()
            from reopened in use(() => Assert.IsType<File3dm>(File3dm.FromByteArray(target.ToByteArray())))
            from observed in IO.lift(() => {
                Assert.True(refused.RequireFailure().HasException<InvalidDataException>());
                Assert.Equal(3, reopened.Objects.Count);
                Assert.Equal([3d, 7d, 11d], originals.Map(id => Assert.IsType<Point>(Assert.IsType<File3dmObject>(reopened.Objects.FindId(id)).Geometry).Location.X));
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
            let id = Assert.Single(original)
            from moved in IO.lift(() => {
                Assert.True(target.Objects.Replace(id, new Point3d(13, 0, 0)));
                Assert.Equal(BakeDataState.Expired, BakeTarget.Harvest(target.Objects.FindId(id)).State);
            })
            from written in new Bake("span", process, Points(31)) { Edited = mode }.Into(target)
            from observed in IO.lift(() => {
                PointObject[] points = [.. target.Objects.GetObjectList(ObjectType.Point).OfType<PointObject>().OrderBy(static point => point.PointGeometry.Location.X)];
                Assert.Equal(positions, points.Select(static point => point.PointGeometry.Location.X));
                Assert.Equal(states, points.Select(static point => BakeTarget.Harvest(point).State));
                Assert.Equal(id, points[0].Id);
                Assert.Equal(mode is StashOverwriteMode.Skip ? [] : new[] { points[^1].Id }, written);
                Assert.Equal(mode is StashOverwriteMode.Overwrite, written.Exists(row => row == id));
            })
            select unit));

    [Fact]
    public async Task UpdatingAReopenedRaggedTreeReplacesMatchingSlotsAndPrunesOnlyThatProcess() {
        string path = await fixtures.PathAsync("parts.3dm");
        await RhinoHost.RunAsync((
            from file in use(static () => new File3dm())
            from fallback in use(static () => new ObjectAttributes { Name = "template" })
            let process = Guid.NewGuid()
            let label = new MetaField<string>("Piece")
            from front in IO.lift(label.Write(MetaData.Empty, "front"))
            from back in IO.lift(label.Write(MetaData.Empty, "back"))
            from loose in new Bake("span", None, Points(41)).Into(file)
            from first in new Bake("span", process, Garden.TreeFromArrays<Point3d>([[new(3, 0, 0)], [new(7, 0, 0), new(11, 0, 0)]],
                [[front], [back, front]])) { Pattern = new UserPattern { Name = "baked" }, Fallback = Some(fallback) }.Into(file)
            from saved in IO.lift(() => Assert.True(file.Write(path, 0)))
            from read in use(() => Assert.IsType<File3dm>(File3dm.Read(path)))
            from inspected in IO.lift(() => {
                Assert.Equal("template", fallback.Name);
                Assert.Equal([(0, 0, 0, 3d, "front"), (1, 0, 0, 7d, "back"), (1, 1, 0, 11d, "front")], first.Map(id => {
                    File3dmObject obj = Assert.IsType<File3dmObject>(read.Objects.FindId(id));
                    Assert.Equal(BakeDataState.Valid, BakeKey.HarvestFromObject(obj, out BakeKey key));
                    Assert.Equal(process, key.ProcessGuid);
                    Assert.Equal("baked", obj.Attributes.Name);
                    return (key.TwigIndex, key.ItemIndex, key.PartIndex, Assert.IsType<Point>(obj.Geometry).Location.X, obj.Attributes.GetUserString(label.Name.ToString()));
                }));
            })
            from next in new Bake("span", process, Points(19)).Into(read)
            from updated in IO.lift(() => {
                Assert.Equal(2, read.Objects.Count);
                Assert.Equal(41d, Assert.IsType<Point>(Assert.IsType<File3dmObject>(read.Objects.FindId(Assert.Single(loose))).Geometry).Location.X);
                Assert.All(first, id => Assert.Null(read.Objects.FindId(id)));
                File3dmObject replacement = Assert.IsType<File3dmObject>(read.Objects.FindId(Assert.Single(next)));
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
            let id = Assert.Single(first)
            let filled = Garden.TreeFromArrays<Point3d>([[], [new(5, 0, 0), new(13, 0, 0)]])
            from next in new Bake("stock", process, filled).Into(target)
            from observed in IO.lift(() => {
                Assert.NotEqual(id, next[0]);
                Assert.Equal(id, next[1]);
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
                Assert.DoesNotContain(Assert.Single(extra), first);
                Assert.Equal([3d, 5d, 7d], Conversions.Rows(file.Objects).Map(static row => Assert.IsType<Point>(row.Geometry).Location.X).Order());
            })
            from updated in new Bake("stock", process, Points(11)).Into(file)
            from reopened in use(() => Assert.IsType<File3dm>(File3dm.FromByteArray(file.ToByteArray())))
            from observed in IO.lift(() => {
                File3dmObject only = Assert.Single(reopened.Objects);
                Assert.Equal(Assert.Single(updated), only.Attributes.ObjectId);
                Assert.Equal(11d, Assert.IsType<Point>(only.Geometry).Location.X);
            })
            select unit).Bracket().OnMainThread);

    private static Tree<Point3d> Points(params double[] xs) => Garden.TreeFromList(xs.Select(static x => new Point3d(x, 0, 0)));
}
