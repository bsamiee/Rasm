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

    [Fact]
    public async Task ARefusedEditLeavesTheModelAsItWasAndOneUndoTakesARestoreBackWithTheSun() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        (Guid Id, int Layer, (double, bool, double) Before, Fin<Unit> Refused, (double, bool, double) Kept, (double, bool, double) Night) seen = await RhinoHost.RunAsync(RhinoHost.Native(
            from model in IO.lift(() => (Id: doc.Objects.AddPoint(new Point3d(5d, 0d, 0d)), Gone: doc.Objects.AddPoint(Point3d.Origin), Layer: doc.Layers.Add("Survey", Color.Red)))
            from settings in use(() => doc.RenderSettings)
            from sun in use(() => settings.Sun)
            from dressed in IO.lift(() => (sun.ManualControlOn, sun.Altitude, doc.Layers[model.Layer].IsVisible) = (true, 10d, false))
            from saved in s_night.Save(doc)
            from moved in Moved(doc, model.Id, -5d)
            from changed in IO.lift(() => {
                Assert.True(doc.Objects.Delete(model.Gone, quiet: true));
                (sun.Altitude, doc.Layers[model.Layer].IsVisible) = (60d, true);
            })
            from before in Look(doc, model.Id, model.Layer)
            from refused in Commits.Commit(doc, "Refused", s_night.Restore(doc) >> IO.fail<Unit>(Fault.Of(RhinoReason.Declined, model.Id))).Try().Run().As()
            from kept in Look(doc, model.Id, model.Layer)
            from restored in s_night.Restore(doc)
            from night in Look(doc, model.Id, model.Layer)
            from undone in UndoRecords.Move(doc, -1)
            select (model.Id, model.Layer, before, refused, kept, night)));
        (double, bool, double) after = await RhinoHost.RunOnMainThreadAsync(Look(doc, seen.Id, seen.Layer));

        Expect.FailedReason(seen.Refused, RhinoReason.Declined);
        Assert.Equal((0d, true, 60d), seen.Before);
        Assert.Equal((5d, false, 10d), seen.Night);
        Assert.Equal(seen.Before, seen.Kept);
        Assert.Equal(seen.Before, after);
    }

    private static IO<(double Place, bool Shown, double Altitude)> Look(RhinoDoc doc, Guid id, int layer)
        => (from settings in use(() => doc.RenderSettings)
            from sun in use(() => settings.Sun)
            select (Assert.IsType<PointObject>(doc.Objects.FindId(id)).PointGeometry.Location.X, doc.Layers[layer].IsVisible, sun.Altitude)).Bracket();

    [Fact]
    public Task ASelectiveRestoreRefusesADisabledClientAndUndoEnablesItAgain()
        => RhinoHost.InDocumentAsync(fixtures, static doc =>
            from clients in IO.lift(() => doc.Snapshots.RegisteredClients.Select(static client => client.Id).Take(2).ToArray())
            let one = s_night with { Clients = Some(Seq(clients[0])) }
            from saved in one.Save(doc)
            from read in one.ReadClients(doc)
            let client = Assert.Single(read)
            from only in IO.lift(() => {
                Assert.Equal((clients[0], true), (client.Id, client.Enabled));
                Assert.Equal(client.Id, Assert.Single(doc.Snapshots.GetClientIds(one.Name)));
            })
            from both in (s_night with { Clients = Some(toSeq(clients)) }).Save(doc)
            from disabled in one.WriteClients(doc, client with { Enabled = false })
            from refused in one.Restore(doc).Try().Run().As()
            from observed in IO.lift(() => {
                Expect.FailedReason(refused, RhinoReason.Declined);
                Assert.False(doc.Snapshots.IsClientEnabled(one.Name, client.Id));
                Assert.True(doc.Snapshots.IsClientEnabled(one.Name, clients[1]));
            })
            from undone in UndoRecords.Move(doc, -1)
            from enabled in IO.lift(() => Assert.All(clients, id => Assert.True(doc.Snapshots.IsClientEnabled(one.Name, id)))).OnMainThread
            from restored in one.Restore(doc)
            select unit, RhinoProcess.Native);

    [Fact]
    public async Task AnInnerEditRefusedAfterASaveOverASnapshotReturnsItsTextsAndThePlaceOfItsClippingPlane() {
        (Fin<Unit> refused, Option<string> author, double place) = await RhinoHost.InDocumentAsync(fixtures, static doc =>
            from id in IO.lift(() => doc.Objects.AddClippingPlane(new Plane(new Point3d(5d, 0d, 0d), Vector3d.ZAxis), 1d, 1d, Assert.IsType<Rhino.Display.RhinoView>(doc.Views.ActiveView, exactMatch: false).ActiveViewportID))
            from saved in s_night.Save(doc)
            let texts = (doc.Snapshots, s_night.Name)
            from written in UserText.Write(texts, HashMap<EqStringOrdinalIgnoreCase, string, Option<string>>(("author", Some("first"))))
            from moved in Moved(doc, id, -5d)
            from outcome in Commits.Commit(doc, "Finish", Commits.Commit(doc, "Refused",
                s_night.Restore(doc) >> Moved(doc, id, 3d) >> s_night.Save(doc) >> IO.fail<Unit>(Fault.Of(RhinoReason.Declined, id))).Try().Run().As())
            from held in UserText.Get(texts, "author")
            from restored in s_night.Restore(doc)
            from stands in IO.lift(() => Assert.IsType<ClippingPlaneObject>(doc.Objects.FindId(id)).ClippingPlaneGeometry.Plane.OriginX)
            select (outcome, held, stands), RhinoProcess.Native);

        Expect.FailedReason(refused, RhinoReason.Declined);
        Assert.Equal(Some("first"), author);
        Assert.Equal(5d, place, RhinoMath.SqrtEpsilon);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task OnlyAReplacementDropsOmittedKeysBesideAnExplicitDeletion(bool replaces) {
        HashMap<EqStringOrdinalIgnoreCase, string, string> read = await RhinoHost.InDocumentAsync(fixtures, doc =>
            from saved in s_night.Save(doc)
            let texts = (doc.Snapshots, s_night.Name)
            from seeded in UserText.Write(texts,
                HashMap<EqStringOrdinalIgnoreCase, string, Option<string>>(("A", Some("original")), ("B", Some("removed")), ("C", Some("omitted"))))
            from held in UserText.Read(texts)
            from written in UserText.Write(texts, replaces
                ? UserText.Replacing(held, HashMap<EqStringOrdinalIgnoreCase, string, string>(("A", "revised")))
                : HashMap<EqStringOrdinalIgnoreCase, string, Option<string>>(("A", Some("revised")), ("B", None)))
            from after in UserText.Read(texts)
            select after, RhinoProcess.Native);

        Assert.Equal((Some("revised"), Option<string>.None, replaces ? Option<string>.None : Some("omitted")), (read.Find("A"), read.Find("B"), read.Find("C")));
    }

    private static IO<Unit> Moved(RhinoDoc doc, Guid id, double distance)
        => IO.lift(() => Assert.Equal(id, doc.Objects.Transform(id, Transform.Translation(distance, 0d, 0d), deleteOriginal: true)));
}
#endif
