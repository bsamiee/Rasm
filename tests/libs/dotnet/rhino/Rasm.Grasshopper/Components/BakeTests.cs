using System.Collections.Generic;
using System.Globalization;
using Grasshopper2.Bake;
using Grasshopper2.Data;
using Grasshopper2.Data.Meta;
using Grasshopper2.Parameters.Special;
using Grasshopper2.Types.Assistant;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Data;
using Rasm.RhinoCommon;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;
using Xunit;

namespace Rasm.Grasshopper.Tests.Components;

// --- [OPERATIONS] ----------------------------------------------------------------------

[Collection(typeof(Grasshopper2PlugIn))]
public sealed class BakeTests {

    // --- [LIVE_DOCUMENTS]

    [Fact]
    public async Task RhinoBakeReusesMatchingObjectIdsPrunesMissingSlotsAndDoesNotTouchAnotherProcess()
        => await RhinoHost.RunAsync(RhinoHost.Headless(static target =>
            from process in IO.lift(Guid.NewGuid)
            from other in IO.lift(Guid.NewGuid)
            from first in Bakes.Reconcile(target, "span", process, Points(3, 7), StashOverwriteMode.Overwrite)
            from unrelated in Bakes.Reconcile(target, "other", other, Points(29), StashOverwriteMode.Overwrite)
            from second in Bakes.Reconcile(target, "span", process, Points(13), StashOverwriteMode.Overwrite)
            select AssertLive(target, first, second, unrelated)));

    [Fact]
    public async Task RhinoBakeRecordsOneUndoForAllOfItsObjects() {
        (Seq<string> descriptions, bool undone, int objects) = await RhinoHost.RunAsync(RhinoHost.Headless(static target =>
            from written in Bakes.Reconcile(target, "span", Guid.NewGuid(), Points(3, 7, 11), StashOverwriteMode.Overwrite)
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
        => RhinoHost.RunAsync(IO.lift(static () => {
            using File3dm target = new();
            using NurbsCurve axis = new Line(Point3d.Origin, new Point3d(1, 0, 0)).ToNurbsCurve();
            using MorphControl morph = new(axis, axis);
            Assert.True(TypeAssistantServer.Register(new MorphAssistant()));
            Guid process = Guid.NewGuid();
            Seq<Guid> originals = Bakes.Reconcile(target, "span", process, Points(3, 7), StashOverwriteMode.Overwrite).Run();
            Fin<Seq<Guid>> refused = Bakes.Reconcile(target, "span", process, Garden.TreeFromList([morph]), StashOverwriteMode.Overwrite).RunSafe();

            Assert.True(Assert.IsType<Fin<Seq<Guid>>.Fail>(refused).Error.HasException<NotSupportedException>());
            Assert.Equal(2, target.Objects.Count);
            Assert.Equal(Seq(3d, 7d), originals.Map(id => Assert.IsType<Point>(target.Objects.FindId(id).Geometry).Location.X));
        }).OnUiThread());

    [Fact]
    public Task AnUnkeyedBakeAddsObjectsAndLeavesTheCallerAttributesUntouched()
        => RhinoHost.RunAsync(IO.lift(static () => {
            using File3dm target = new();
            using ObjectAttributes attributes = new() { Name = "source" };
            UserPattern user = new() { Name = "baked" };
            Guid prior = Assert.Single(Bakes.Reconcile(target, "first", Guid.Empty, Points(3), StashOverwriteMode.Overwrite, user, attributes: Some(attributes)).Run());
            Guid added = Assert.Single(Bakes.Reconcile(target, "second", Guid.Empty, Points(7), StashOverwriteMode.Overwrite, user, attributes: Some(attributes)).Run());
            Assert.Equal("source", attributes.Name);
            Assert.Equal("baked", target.Objects.FindId(added).Attributes.Name);
            Assert.Equal(3d, Assert.IsType<Point>(target.Objects.FindId(prior).Geometry).Location.X);
            Assert.Equal(7d, Assert.IsType<Point>(target.Objects.FindId(added).Geometry).Location.X);
        }).OnUiThread());

    [Theory]
    [InlineData(StashOverwriteMode.Overwrite, 1, new[] { 31d }, new[] { BakeDataState.Valid })]
    [InlineData(StashOverwriteMode.Skip, 0, new[] { 13d }, new[] { BakeDataState.Expired })]
    [InlineData(StashOverwriteMode.Sever, 1, new[] { 13d, 31d }, new[] { BakeDataState.None, BakeDataState.Valid })]
    public async Task FileBakeTreatsExpiredSlotsAccordingToOverwritePolicy(StashOverwriteMode mode, int writtenCount, double[] expectedPoints, BakeDataState[] expectedStates) {
        (BakeDataState changed, Seq<(double X, BakeDataState State)> held, int count) = await RhinoHost.RunAsync(IO.lift(() => {
            using File3dm target = new();
            Guid process = Guid.NewGuid();
            Guid original = Assert.Single(Bakes.Reconcile(target, "span", process, Points(3), StashOverwriteMode.Overwrite).Run());
            using ObjectAttributes attributes = target.Objects.FindId(original).Attributes.Duplicate();
            using Point moved = new(new Point3d(13, 0, 0));
            attributes.UserDictionary.Set(BakeKey.BakeObjectHash, (moved.DataCRC(0u) ^ 1u).ToString(CultureInfo.InvariantCulture));
            Assert.True(target.Objects.Delete(original));
            Guid edited = target.Objects.Add(moved, attributes);
            Assert.NotEqual(Guid.Empty, edited);
            File3dmObject editedObject = target.Objects.FindId(edited);
            editedObject.Attributes.UserDictionary.Set(BakeKey.BakeObjectGuid, edited);
            BakeDataState expired = BakeKey.HarvestFromObject(editedObject, out _);
            Seq<Guid> written = Bakes.Reconcile(target, "span", process, Points(31), mode).Run();
            return (expired, toSeq(Conversions.Rows(target.Objects).Map(static obj => (Assert.IsType<Point>(obj.Geometry).Location.X, BakeKey.HarvestFromObject(obj, out _))).OrderBy(static row => row.X)).Strict(), written.Count);
        }).OnUiThread());
        Assert.Equal(BakeDataState.Expired, changed);
        Assert.Equal(writtenCount, count);
        Assert.Equal(toSeq(expectedPoints.Zip(expectedStates)), held);
    }

    [Fact]
    public async Task FileBakePreservesTheSlotCoordinatesAndCopiesOrdinaryMetadata() {
        (Seq<(int Twig, int Item, int Part, double X)> slots, string? label) = await RhinoHost.RunAsync(IO.lift(static () => {
            using File3dm target = new();
            Guid process = Guid.NewGuid();
            MetaName labelKey = MetaName.Create("Label");
            MetaData meta = labelKey.Write(new MetaData(), "brace").ThrowIfFail();
            ITree desired = Garden.TreeFromArrays([[new Point3d(3, 0, 0)], [new Point3d(7, 0, 0), new Point3d(11, 0, 0)]],
                [[meta], [meta, meta]]);
            Seq<Guid> ids = Bakes.Reconcile(target, "span", process, desired, StashOverwriteMode.Overwrite).Run();
            return (ids.Map(id => {
                File3dmObject obj = target.Objects.FindId(id);
                Assert.Equal(BakeDataState.Valid, BakeKey.HarvestFromObject(obj, out BakeKey key));
                Assert.Equal(process, key.ProcessGuid);
                return (key.TwigIndex, key.ItemIndex, key.PartIndex, Assert.IsType<Point>(obj.Geometry).Location.X);
            }).Strict(), target.Objects.FindId(ids[0]).Attributes.GetUserString(labelKey.ToString()));
        }).OnUiThread());
        Assert.Equal(Seq((0, 0, 0, 3d), (1, 0, 0, 7d), (1, 1, 0, 11d)), slots);
        Assert.Equal("brace", label);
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
        Assert.Equal(13d, Assert.IsType<Point>(target.Objects.FindId(first[0]).Geometry).Location.X);
        Assert.Null(target.Objects.FindId(first[1]));
        Assert.Equal(29d, Assert.IsType<Point>(target.Objects.FindId(Assert.Single(unrelated)).Geometry).Location.X);
        return unit;
    }
}
