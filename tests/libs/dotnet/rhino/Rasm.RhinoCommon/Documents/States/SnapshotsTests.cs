#if !WINDOWS

using System.Drawing;
using System.Runtime.Versioning;
using LanguageExt.ClassInstances;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.States;
using Rhino;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Documents.States;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
[SupportedOSPlatform("macos")]
public sealed class SnapshotsTests(Fixtures fixtures) {
    private static readonly SnapshotState s_night = new("Night");

    private static IO<(double Place, bool Shown, double Altitude)> Look(RhinoDoc doc, Guid id, int layer)
        => IO.lift(() => (Assert.IsType<PointObject>(doc.Objects.FindId(id)).PointGeometry.Location.X, doc.Layers[layer].IsVisible, doc.RenderSettings.Sun.Altitude));

    private static IO<Unit> Moved(RhinoDoc doc, Guid id, double distance)
        => IO.lift(() => Assert.Equal(id, doc.Objects.Transform(id, Transform.Translation(distance, 0d, 0d), deleteOriginal: true)));

    [Fact]
    public async Task ARefusedEditLeavesTheModelAsItWasAndOneUndoTakesARestoreBackWithTheSun() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        (Guid Id, int Layer, (double, bool, double) Before, Fin<Unit> Refused, (double, bool, double) Kept, (double, bool, double) Night) seen = await RhinoHost.RunAsync(RhinoHost.Native(
            from model in IO.lift(() => (Id: doc.Objects.AddPoint(new Point3d(5d, 0d, 0d)), Gone: doc.Objects.AddPoint(Point3d.Origin), Layer: doc.Layers.Add("Survey", Color.Red)))
            from dressed in IO.lift(() => (doc.RenderSettings.Sun.Altitude, doc.Layers[model.Layer].IsVisible) = (10d, false))
            from saved in s_night.Save(doc)
            from moved in Moved(doc, model.Id, -5d)
            from changed in IO.lift(() => {
                Assert.True(doc.Objects.Delete(model.Gone, quiet: true));
                (doc.RenderSettings.Sun.Altitude, doc.Layers[model.Layer].IsVisible) = (60d, true);
            })
            from before in Look(doc, model.Id, model.Layer)
            from refused in Commits.Commit(doc, "Refused", s_night.Restore(doc) >> IO.fail<Unit>(Fault.Of(RhinoReason.Declined, model.Id))).Try().Run().As()
            from kept in Look(doc, model.Id, model.Layer)
            from restored in s_night.Restore(doc)
            from night in Look(doc, model.Id, model.Layer)
            from undone in UndoRecords.Move(doc, -1)
            select (model.Id, model.Layer, before, refused, kept, night)));
        (double, bool, double) after = await RhinoHost.RunAsync(Look(doc, seen.Id, seen.Layer));

        Expect.FailedReason(seen.Refused, RhinoReason.Declined);
        Assert.Equal((5d, false, 10d), seen.Night);
        Assert.Equal(seen.Before, seen.Kept);
        Assert.Equal(seen.Before, after);
    }

    [Fact]
    public async Task AnInnerEditRefusedAfterASaveOverASnapshotReturnsItsTextsAndThePlaceOfItsClippingPlane() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        TextOwner texts = (doc.Snapshots, s_night.Name);
        (Fin<Unit> refused, Option<string> author, double place) = await RhinoHost.RunAsync(RhinoHost.Native(
            from id in IO.lift(() => doc.Objects.AddClippingPlane(new Plane(new Point3d(5d, 0d, 0d), Vector3d.ZAxis), 1d, 1d, Assert.IsType<Rhino.Display.RhinoView>(doc.Views.ActiveView, exactMatch: false).ActiveViewportID))
            from saved in s_night.Save(doc)
            from written in UserText.Write(texts, HashMap<EqStringOrdinalIgnoreCase, string, Option<string>>(("author", Some("first"))))
            from moved in Moved(doc, id, -5d)
            from outcome in Commits.Commit(doc, "Finish", Commits.Commit(doc, "Refused",
                s_night.Restore(doc) >> Moved(doc, id, 3d) >> s_night.Save(doc) >> IO.fail<Unit>(Fault.Of(RhinoReason.Declined, id))).Try().Run().As())
            from held in UserText.Get(texts, "author")
            from restored in s_night.Restore(doc)
            from stands in IO.lift(() => Assert.IsType<ClippingPlaneObject>(doc.Objects.FindId(id)).ClippingPlaneGeometry.Plane.OriginX)
            select (outcome, held, stands)));

        Expect.FailedReason(refused, RhinoReason.Declined);
        Assert.Equal(Some("first"), author);
        Assert.Equal(5d, place, RhinoMath.SqrtEpsilon);
    }

    // --- [TEXTS]

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task OnlyAReplacementDropsOmittedKeysBesideAnExplicitDeletion(bool replaces) {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        TextOwner texts = (doc.Snapshots, s_night.Name);
        HashMap<EqStringOrdinalIgnoreCase, string, string> read = await RhinoHost.RunAsync(RhinoHost.Native(
            from saved in s_night.Save(doc)
            from seeded in UserText.Write(texts,
                HashMap<EqStringOrdinalIgnoreCase, string, Option<string>>(("A", Some("original")), ("B", Some("removed")), ("C", Some("omitted"))))
            from held in UserText.Read(texts)
            from written in UserText.Write(texts, replaces
                ? UserText.Replacing(held, HashMap<EqStringOrdinalIgnoreCase, string, string>(("A", "revised")))
                : HashMap<EqStringOrdinalIgnoreCase, string, Option<string>>(("A", Some("revised")), ("B", None)))
            from after in UserText.Read(texts)
            select after));

        Assert.Equal((Some("revised"), Option<string>.None, replaces ? Option<string>.None : Some("omitted")), (read.Find("A"), read.Find("B"), read.Find("C")));
    }
}
#endif
