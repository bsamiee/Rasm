using System.Collections.Generic;
using System.Globalization;
using Grasshopper2.Bake;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Parameters.Special;
using Grasshopper2.Types.Assistant;
using Rasm.Grasshopper.Data;
using Rasm.Grasshopper.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;
using Xunit;

namespace Rasm.Grasshopper.Tests.Documents;

// --- [OPERATIONS] ----------------------------------------------------------------------

[Collection(typeof(Grasshopper2PlugIn))]
public sealed class BakeTests {

    // --- [LIVE_DOCUMENTS]

    [Fact]
    public async Task RhinoBakeReusesMatchingObjectIdsPrunesMissingSlotsAndDoesNotTouchAnotherProcess()
        => await RhinoHost.RunAsync(RhinoHost.Headless(static target =>
            from process in IO.lift(Guid.NewGuid)
            from other in IO.lift(Guid.NewGuid)
            from first in new Bake("span", process, Points(3, 7)).Into(target)
            from unrelated in new Bake("other", other, Points(29)).Into(target)
            from second in new Bake("span", process, Points(13)).Into(target)
            select AssertLive(target, first, second, unrelated)));

    [Fact]
    public async Task RhinoBakeRecordsOneUndoForAllOfItsObjects() {
        (Seq<string> descriptions, bool undone, int objects) = await RhinoHost.RunAsync(RhinoHost.Headless(static target =>
            from written in new Bake("span", Guid.NewGuid(), Points(3, 7, 11)).Into(target)
            let records = toSeq(target.GetUndoRecords()).Map(static record => record.Description).Strict()
            from reverted in IO.lift(target.Undo)
            select (records, reverted, target.Objects.ObjectCount(new ObjectEnumeratorSettings()))));
        Assert.Equal(Seq("Bake span"), descriptions);
        Assert.True(undone);
        Assert.Equal(0, objects);
    }

    // --- [FILE_DOCUMENTS]

    [Fact]
    public Task FileBakeKeepsOriginalSlotsWhenTheFileTableRefusesTheReplacement()
        => RhinoHost.RunAsync((
            from target in use(static () => new File3dm())
            from axis in use(static () => new Line(Point3d.Origin, new Point3d(1, 0, 0)).ToNurbsCurve())
            from morph in use(() => new MorphControl(axis, axis))
            from registered in IO.lift(static () => Assert.True(TypeAssistantServer.Register(new MorphAssistant())))
            let process = Guid.NewGuid()
            from originals in new Bake("span", process, Points(3, 7)).Into(target)
            from refused in IO.liftVAsync(environment => new Bake("span", process, Garden.TreeFromList([morph])).Into(target).RunSafeAsync(environment))
            from verified in IO.lift(() => {
                Assert.True(Assert.IsType<Fin<Seq<Guid>>.Fail>(refused).Error.HasException<NotSupportedException>());
                Assert.Equal(2, target.Objects.Count);
                Assert.Equal(Seq(3d, 7d), originals.Map(id => Assert.IsType<Point>(Assert.IsType<File3dmObject>(target.Objects.FindId(id)).Geometry).Location.X));
            })
            select unit).Bracket().OnMainThread);

    [Fact]
    public Task AnAddingBakeAddsObjectsAndLeavesTheCallerAttributesUntouched()
        => RhinoHost.RunAsync((
            from target in use(static () => new File3dm())
            from attributes in use(static () => new ObjectAttributes { Name = "source" })
            let process = Guid.NewGuid()
            let user = new UserPattern { Name = "baked" }
            from prior in new Bake("first", process, Points(3)) { Mode = BakeUpdateMode.Add, Pattern = user, Fallback = Some(attributes) }.Into(target)
            from added in new Bake("second", process, Points(7)) { Mode = BakeUpdateMode.Add, Pattern = user, Fallback = Some(attributes) }.Into(target)
            from verified in IO.lift(() => {
                File3dmObject first = Assert.IsType<File3dmObject>(target.Objects.FindId(Assert.Single(prior)));
                File3dmObject second = Assert.IsType<File3dmObject>(target.Objects.FindId(Assert.Single(added)));
                Assert.Equal("source", attributes.Name);
                Assert.Equal("baked", second.Attributes.Name);
                Assert.Equal(3d, Assert.IsType<Point>(first.Geometry).Location.X);
                Assert.Equal(7d, Assert.IsType<Point>(second.Geometry).Location.X);
            })
            select unit).Bracket().OnMainThread);

    [Theory]
    [InlineData(StashOverwriteMode.Overwrite, 1, new[] { 31d }, new[] { BakeDataState.Valid })]
    [InlineData(StashOverwriteMode.Skip, 0, new[] { 13d }, new[] { BakeDataState.Expired })]
    [InlineData(StashOverwriteMode.Sever, 1, new[] { 13d, 31d }, new[] { BakeDataState.None, BakeDataState.Valid })]
    public async Task FileBakeTreatsExpiredSlotsAccordingToOverwritePolicy(StashOverwriteMode mode, int writtenCount, double[] expectedPoints, BakeDataState[] expectedStates) {
        (BakeDataState changed, Seq<(double X, BakeDataState State)> held, int count) = await RhinoHost.RunAsync((
            from target in use(static () => new File3dm())
            let process = Guid.NewGuid()
            from baked in new Bake("span", process, Points(3)).Into(target)
            let original = Assert.Single(baked)
            from attributes in use(() => Assert.IsType<ObjectAttributes>(Assert.IsType<File3dmObject>(target.Objects.FindId(original)).Attributes.Duplicate()))
            from moved in use(static () => new Point(new Point3d(13, 0, 0)))
            from expired in IO.lift(() => {
                attributes.UserDictionary.Set(BakeKey.BakeObjectHash, (moved.DataCRC(0u) ^ 1u).ToString(CultureInfo.InvariantCulture));
                Assert.True(target.Objects.Delete(original));
                Guid edited = target.Objects.Add(moved, attributes);
                Assert.NotEqual(Guid.Empty, edited);
                File3dmObject editedObject = Assert.IsType<File3dmObject>(target.Objects.FindId(edited));
                editedObject.Attributes.UserDictionary.Set(BakeKey.BakeObjectGuid, edited);
                return BakeKey.HarvestFromObject(editedObject, out _);
            })
            from written in new Bake("span", process, Points(31)) { Edited = mode }.Into(target)
            select (expired, toSeq(Conversions.Rows(target.Objects).Map(static obj => (Assert.IsType<Point>(obj.Geometry).Location.X, BakeKey.HarvestFromObject(obj, out _))).OrderBy(static row => row.X)).Strict(), written.Count))
            .Bracket()
            .OnMainThread);
        Assert.Equal(BakeDataState.Expired, changed);
        Assert.Equal(writtenCount, count);
        Assert.Equal(toSeq(expectedPoints.Zip(expectedStates)), held);
    }

    [Fact]
    public async Task FileBakePreservesTheSlotCoordinatesAndCopiesOrdinaryMetadata() {
        (Seq<(int Twig, int Item, int Part, double X)> slots, string? labelled) = await RhinoHost.RunAsync((
            from target in use(static () => new File3dm())
            let process = Guid.NewGuid()
            let label = new MetaField<string>(MetaName.Create("Label"))
            from meta in IO.lift(() => label.Write(new MetaData(), "brace"))
            from ids in new Bake("span", process, Garden.TreeFromArrays([[new Point3d(3, 0, 0)], [new Point3d(7, 0, 0), new Point3d(11, 0, 0)]], [[meta], [meta, meta]])).Into(target)
            select (ids.Map(id => {
                File3dmObject obj = Assert.IsType<File3dmObject>(target.Objects.FindId(id));
                Assert.Equal(BakeDataState.Valid, BakeKey.HarvestFromObject(obj, out BakeKey key));
                Assert.Equal(process, key.ProcessGuid);
                return (key.TwigIndex, key.ItemIndex, key.PartIndex, Assert.IsType<Point>(obj.Geometry).Location.X);
            }).Strict(), Assert.IsType<File3dmObject>(target.Objects.FindId(ids[0])).Attributes.GetUserString(label.Name.ToString())))
            .Bracket()
            .OnMainThread);
        Assert.Equal(Seq((0, 0, 0, 3d), (1, 0, 0, 7d), (1, 1, 0, 11d)), slots);
        Assert.Equal("brace", labelled);
    }

    // --- [INPUTS]

    private sealed class MorphAssistant() : TypeAssistant<MorphControl>("morph") {
        public override MorphControl Copy(MorphControl instance) => Assert.IsType<MorphControl>(instance.Duplicate());

        public override string DescribePrimary(Pear<MorphControl> pear) => Name;

        public override IEnumerable<GeometryBase> ToGeometry(Pear<MorphControl> pear) => Optional(pear.Item).ToSeq();
    }

    private static Tree<Point3d> Points(params double[] xs) => Garden.TreeFromList(xs.Select(static x => new Point3d(x, 0, 0)));

    private static Unit AssertLive(RhinoDoc target, Seq<Guid> first, Seq<Guid> second, Seq<Guid> unrelated) {
        Assert.Equal(2, first.Count);
        Assert.Equal(Seq(first[0]), second);
        Assert.Equal(13d, Assert.IsType<PointObject>(target.Objects.FindId(first[0])).PointGeometry.Location.X);
        Assert.Null(target.Objects.FindId(first[1]));
        Assert.Equal(29d, Assert.IsType<PointObject>(target.Objects.FindId(Assert.Single(unrelated))).PointGeometry.Location.X);
        return unit;
    }
}
