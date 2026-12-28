using Arches.Modeling;
using Arches.Placement;
using Arches.Viewport;
using Arches.Viewport.Controls;
using Arches.Walls;
using Rasm.Editing;
using Rasm.Editing.Quantities;
using Rasm.Geometry.Curves;
using Rasm.Masonry.Arches;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.Storage.Documents;
using Rhino;
using Rhino.Collections;
using Rhino.DocObjects;
using Rhino.FileIO;
using Xunit;

namespace Arches.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DocumentTests(Fixtures fixtures) {
    private static Point3d Extent(RhinoDoc doc, Guid id) => Assert.IsType<RhinoObject>(doc.Objects.FindId(id), exactMatch: false).Geometry.GetBoundingBox(accurate: true).Max;

    [Fact]
    public void AnExtrusionWithoutAProfileCannotSupplyAWallSolid() {
        using Extrusion empty = new();
        Expect.FailedReason(WallFit.Solid(empty), RhinoReason.Missing);
    }

    [Fact]
    public void ABoxExtrusionSuppliesFourPlanarSidesAndBothCapsForTheCut() {
        using Extrusion wall = Extrusion.CreateBoxExtrusion(new Box(new BoundingBox(-5d, 0d, -2d, 5d, 8d, 0d)), cap: true);
        Assert.NotNull(wall);
        using Brep solid = WallFit.Solid(wall).ThrowIfFail();
        Assert.True(solid.IsSolid);
        Assert.Equal(6, solid.Faces.Count);
        Assert.Equal(160d, solid.GetVolume(), ModelGrid.Model.Absolute);
    }

    [Fact]
    public async Task ThickeningAReopenedArcadeKeepsThePierAndScalesTheKeystonesOfBothBays() {
        string path = await fixtures.PathAsync("Arcade.3dm");
        using LineCurve guide = new(new Point3d(-5d, 0d, 0d), new Point3d(20d, 0d, 0d));
        Arcade row = new(2) { Piers = [5d], Rail = ArcadeRail.Of(guide).ThrowIfFail() };
        Arch arch = (Springings.Semicircle with {
            Ring = Some(new ArchRing(1d, 2d) { Count = 5, Keystone = true, KeyWidth = 2d, Projection = 0.5, Corner = ArcCorner.Round }),
        }).Rowed(row).ThrowIfFail();
        Assert.True(guide.Translate(Vector3d.YAxis));
        Guid id = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from added in ArchObjects.Definition.Add(doc, arch)
            from saved in RhinoHost.Write(doc, path)
            select added));

        using File3dm file = Assert.IsType<File3dm>(File3dm.Read(path));
        File3dmObject item = Assert.IsType<File3dmObject>(file.Objects.FindId(id));
        Brep original = Assert.IsType<Brep>(item.Geometry);
        Assert.Equal(6.5, original.GetBoundingBox(accurate: true).Max.Y, ModelGrid.Model.Absolute);
        Assert.True(original.AttachedDictionary.TryGetDictionary(ArchObjects.Definition.Codec.Name, out ArchivableDictionary stored));
        Arch opened = Assert.IsType<Envelope<Arch, ArchivableDictionary>.Decoded>(ArchObjects.Definition.Codec.FromDictionary(stored).ThrowIfFail()).Value;
        Assert.Equal(ArcCorner.Round, opened.Ring.ToFin().ThrowIfFail().Corner);
        Arch refitted = opened.Rowed(opened.Row with { Bays = 3 }).ThrowIfFail();
        RhinoHost.PointsClose(new(0d, 0d, 0d), refitted.Span.End, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new(20d, 0d, 0d), refitted.Stood[^1].Span.End, ModelGrid.Model.Absolute);
        ArchState changed = ArchParameters.Ring.Written(new ArchState(opened, [], 1d), 2d).ThrowIfFail();
        using GeometryBase geometry = await RhinoHost.RunAsync(ArchObjects.Definition.Build(ModelGrid.Model, changed.Arch));
        Brep thickened = Assert.IsType<Brep>(geometry);
        using Shapes<Brep> blocks = new(toSeq(thickened.GetConnectedComponents()));
        Assert.Equal(10, blocks.Values.Count);
        Assert.Equal(2d * (24d * double.Pi * 2d / 3d + 39d * double.Pi / 3d), thickened.GetVolume(), 150d * ModelGrid.Model.Absolute);
        Assert.Collection(blocks.Values.Select(static stone => stone.GetBoundingBox(accurate: true))
            .Where(box => double.Abs(box.Max.Y - 8d) <= ModelGrid.Model.Absolute)
            .Select(static box => box.Center.X).Order(),
            x => Assert.Equal(0d, x, ModelGrid.Model.Absolute),
            x => Assert.Equal(15d, x, ModelGrid.Model.Absolute));
    }

    [Fact]
    public async Task ALineArcadeKeepsItsOwnerAndEachRemainingBayWhenThePierChanges() {
        Arch row = Springings.Semicircle.Rowed(new Arcade(3) { Piers = [2d] }).ThrowIfFail();
        await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from id in ArchObjects.Definition.Add(doc, row)
            let owner = Assert.IsType<RhinoObject>(doc.Objects.FindId(id), exactMatch: false)
            let originals = ArchObjects.Definition.ObjectIds(owner).ToFrozenSet()
            from saved in IO.lift(ArchObjects.Definition.State(owner))
            from initial in IO.lift(() => {
                Assert.Equal(3, originals.Count);
                Assert.Equal(row, saved);
                Assert.All(originals, bay => Assert.IsType<Curve>(doc.Objects.FindId(bay)?.Geometry, exactMatch: false));
            })
            from edited in ArchObjects.Definition.Edit(doc, owner, state => state.Rowed(state.Row with { Piers = [4d] }))
            let current = Assert.IsType<RhinoObject>(doc.Objects.FindId(id), exactMatch: false)
            from changed in IO.lift(ArchObjects.Definition.State(current))
            from checkedRow in IO.lift(() => {
                Seq<Guid> bays = ArchObjects.Definition.ObjectIds(current);
                Assert.True(originals.SetEquals(bays));
                Assert.Equal(4d, changed.Pier);
                BoundingBox[] bounds = [.. bays.Select(bay => Assert.IsType<Curve>(doc.Objects.FindId(bay)?.Geometry, exactMatch: false)
                    .GetBoundingBox(accurate: true)).OrderBy(static box => box.Min.X)];
                Assert.Equal(4d, bounds[1].Min.X - bounds[0].Max.X, doc.ModelAbsoluteTolerance);
                Assert.Equal(4d, bounds[2].Min.X - bounds[1].Max.X, doc.ModelAbsoluteTolerance);
            })
            select checkedRow));
    }

    [Fact]
    public async Task ChangingOneArchOfSevenRewritesItsStonesAloneAndKeepsWhatEachWasGiven() {
        Arch row = (Springings.Semicircle with { Ring = Some(new ArchRing(1.5, 2d) { Count = 13, Joint = 0.01, Rings = 3, Rough = true }) })
            .Rowed(new Arcade(7) { Piers = [4d, 5d, 4d, 6d, 4d, 5d] }).ThrowIfFail();
        await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from id in ArchObjects.Definition.Add(doc, row)
            let parts = ArchObjects.Definition.ObjectIds(Assert.IsType<ArchBrepObject>(doc.Objects.FindId(id)))
            from painted in parts.IterM(part => (
                from attributes in Scopes.Acquired(Calls.Of(() => doc.Objects.FindId(part)?.Attributes.Duplicate()))
                from marked in Calls.Accepted(() => attributes.SetUserString("Paint", part.ToString()))
                from written in Calls.Accepted(() => doc.Objects.ModifyAttributes(part, attributes, quiet: true))
                select written).Bracket())
            let before = Stones(doc, id)
            from edited in ArchObjects.Definition.Edit(doc, Assert.IsType<ArchBrepObject>(doc.Objects.FindId(id)),
                static arch => arch.Varied(3, static bay => bay with { Shape = ArchShape.First(ArchType.Segmental) }))
            let after = Stones(doc, id)
            from kept in IO.lift(() => {
                Assert.Equal(before.Count, parts.Count);
                Assert.All(before.Filter(static stone => stone.Bay != 4 && !stone.Owns), stone => Assert.Contains(stone, after));
                Seq<(Guid Id, uint Serial, int Bay, bool Owns, string Paint)> altered = after.Filter(static stone => stone.Bay == 4).Strict();
                Assert.NotEmpty(altered);
                Assert.All(altered, stone => Assert.DoesNotContain(stone.Serial, before.Map(static prior => prior.Serial)));
                Assert.All(altered.Filter(stone => parts.Exists(stone.Id.Equals)), static stone => Assert.Equal(stone.Id.ToString(), stone.Paint));
                Assert.Equal(before.Filter(static stone => stone.Bay != 4).Map(static stone => stone.Id).Order(), after.Filter(static stone => stone.Bay != 4).Map(static stone => stone.Id).Order());
            })
            select kept));

        static Seq<(Guid Id, uint Serial, int Bay, bool Owns, string Paint)> Stones(RhinoDoc doc, Guid id)
            => ArchObjects.Definition.ObjectIds(Assert.IsType<ArchBrepObject>(doc.Objects.FindId(id))).Map(part => {
                RhinoObject stone = Assert.IsType<ArchBrepObject>(doc.Objects.FindId(part));
                Assert.True(stone.Attributes.UserDictionary.TryGetDictionary("Stone", out ArchivableDictionary data));
                return (part, stone.RuntimeSerialNumber, data.GetInteger("Bay", 0), part == id, stone.Attributes.GetUserString("Paint") ?? "");
            }).Strict();
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task PullingASpringingOfCoincidentCopiesMovesOnlyTheObjectTouched() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync((
            from metre in IO.lift(() => LengthUnit.Scale(in LengthUnit.Meters, doc.ModelUnits))
            from pairSpan in IO.lift(ArchSpan.Validated(Point3d.Origin, new Point3d(4d * metre, 0d, 0d), Vector3d.ZAxis))
            let pair = new Arch(ArchShape.First(ArchType.Semicircular), pairSpan)
            from original in ArchObjects.Definition.Add(doc, pair)
            from copy in ArchObjects.Definition.Add(doc, pair)
            from selected in Calls.Accepted(() => doc.Objects.Select(original) && doc.Objects.Select(copy))
            from store in Scopes.Acquired(Rasm.Editing.Store.Open(ArchState.Selected(doc, Some(copy)), RhinoQuantities.Of(doc)))
            from opening in store.Now
            let span = ArchParameters.Span.In(opening)
            from begun in span.Write(EditPhase.Begin, 4d)
            from committed in span.Write(EditPhase.Commit, 7d)
            from ends in IO.lift(() => {
                Assert.Equal(4d * metre, Extent(doc, original).X, doc.ModelAbsoluteTolerance);
                Assert.Equal(7d * metre, Extent(doc, copy).X, doc.ModelAbsoluteTolerance);
            })
            select ends).Bracket().OnMainThread);
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task CancellingAfterSeveralPreviewsLeavesBothTheDocumentAndUndoStackAlone() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        await RhinoHost.RunAsync((
            from metre in IO.lift(() => LengthUnit.Scale(in LengthUnit.Meters, doc.ModelUnits))
            from span in IO.lift(ArchSpan.Validated(Point3d.Origin, new Point3d(6d * metre, 0d, 0d), Vector3d.ZAxis))
            let arch = new Arch(ArchShape.First(ArchType.Semicircular), span)
            from id in ArchObjects.Definition.Add(doc, arch)
            from selected in Calls.Accepted(() => doc.Objects.Select(id))
            let prior = doc.GetUndoRecords().Select(static record => record.SerialNumber).ToArray()
            from store in Scopes.Acquired(Rasm.Editing.Store.Open(ArchState.Selected(doc, Some(id)), RhinoQuantities.Of(doc)))
            from opening in store.Now
            let crown = ArchParameters.Rise.In(opening)
            from begun in crown.Write(EditPhase.Begin, 3d)
            from down in crown.Write(EditPhase.Preview, 2d)
            from flipped in crown.Write(EditPhase.Preview, -1d)
            from preview in store.Now
            from cancelled in crown.Write(EditPhase.Cancel, -1d)
            from cleared in store.Now
            from discarded in IO.lift(() => {
                Assert.Equal(-metre, Assert.Single(preview.Targets).Arch.Top.Y, doc.ModelAbsoluteTolerance);
                Assert.True(cleared.Held.IsNone);
                Assert.Equal(opening.Targets, cleared.Targets);
                Curve original = Assert.IsType<Curve>(Assert.IsType<RhinoObject>(doc.Objects.FindId(id), exactMatch: false).Geometry, exactMatch: false);
                RhinoHost.PointsClose(new(3d * metre, 3d * metre, 0d), original.PointAtNormalizedLength(0.5), doc.ModelAbsoluteTolerance);
                Assert.Equal(prior, doc.GetUndoRecords().Select(static record => record.SerialNumber));
            })
            select discarded).Bracket().OnMainThread);
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task ASharedCrownStopsEachArchAtItsOwnLimitAndUndoesBothInOneStep() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        double equilateral = 2d * double.Sqrt(3d);
        await RhinoHost.RunAsync((
            from metre in IO.lift(() => LengthUnit.Scale(in LengthUnit.Meters, doc.ModelUnits))
            from gothicSpan in IO.lift(ArchSpan.Validated(Point3d.Origin, new Point3d(4d * metre, 0d, 0d), Vector3d.ZAxis))
            from circularSpan in IO.lift(ArchSpan.Validated(new Point3d(6d * metre, 0d, 0d), new Point3d(11d * metre, 0d, 0d), Vector3d.ZAxis))
            let gothic = new Arch(ArchShape.First(ArchType.Drop), gothicSpan)
            let circular = new Arch(ArchShape.First(ArchType.Segmental), circularSpan)
            from first in ArchObjects.Definition.Add(doc, gothic)
            from second in ArchObjects.Definition.Add(doc, circular)
            from picked in Calls.Accepted(() => doc.Objects.Select(second) && doc.Objects.Select(first))
            let prior = doc.GetUndoRecords().Select(static record => record.SerialNumber).ToArray()
            let format = RhinoQuantities.Of(doc)
            from store in Scopes.Acquired(Rasm.Editing.Store.Open(ArchState.Selected(doc, Some(first)), format))
            from opening in store.Now
            let crown = ArchParameters.Rise.In(opening)
            from begun in crown.Write(EditPhase.Begin, 2d)
            let history = RhinoApp.CommandHistoryWindowText.Length
            from moved in crown.Write(EditPhase.Preview, 3d)
            from preview in store.Now
            from released in crown.Write(EditPhase.Commit, equilateral)
            from written in IO.lift(() => {
                Assert.Collection(preview.Targets,
                    state => Assert.Equal(3d * metre, state.Arch.Top.Y, doc.ModelAbsoluteTolerance),
                    state => Assert.Equal(2.5 * metre, state.Arch.Top.Y, doc.ModelAbsoluteTolerance));
                Assert.Equal(equilateral * metre, Extent(doc, first).Y, doc.ModelAbsoluteTolerance);
                Assert.Equal(2.5 * metre, Extent(doc, second).Y, doc.ModelAbsoluteTolerance);
                UndoRecordEntry[] records = doc.GetUndoRecords();
                Assert.Equal(prior, records.Skip(1).Select(static record => record.SerialNumber));
                return (records[0].Description, History: RhinoApp.CommandHistoryWindowText[history..]);
            })
            from undone in UndoRecords.Move(doc, -1)
            from restored in IO.lift(() => {
                Assert.Equal(4d * double.Sqrt(0.55) * metre, Extent(doc, first).Y, doc.ModelAbsoluteTolerance);
                Assert.Equal(5d * double.Sqrt(3d) / 6d * metre, Extent(doc, second).Y, doc.ModelAbsoluteTolerance);
            })
            from redone in UndoRecords.Move(doc, 1)
            from restoredFirst in IO.lift(ArchObjects.Definition.State(Assert.IsType<RhinoObject>(doc.Objects.FindId(first), exactMatch: false)))
            from restoredSecond in IO.lift(ArchObjects.Definition.State(Assert.IsType<RhinoObject>(doc.Objects.FindId(second), exactMatch: false)))
            from replayed in IO.lift(() => {
                Assert.Equal(ArchType.Equilateral, restoredFirst.Shape.Type);
                Assert.Equal(ArchType.Semicircular, restoredSecond.Shape.Type);
                Assert.Contains(nameof(ArchState.Rise), written.Description, StringComparison.OrdinalIgnoreCase);
                Assert.Contains(format.Write(new Notation.Spatial(), equilateral), written.Description, StringComparison.Ordinal);
                Assert.Contains(nameof(ArchType.Equilateral), written.Description, StringComparison.OrdinalIgnoreCase);
                Assert.Contains(written.Description, written.History, StringComparison.Ordinal);
            })
            select replayed).Bracket().OnMainThread);
    }
}
