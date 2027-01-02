using Arches.Placement;
using Arches.Viewport;
using Arches.Viewport.Controls;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Editing.Quantities;
using Rasm.Geometry.Curves;
using Rasm.Masonry;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.RhinoCommon.Modeling;
using Rasm.RhinoCommon.Modeling.Intersections;
using Rasm.Storage.Documents;
using Rasm.Traversals;
using Rhino;
using Rhino.Collections;
using Rhino.DocObjects;
using Rhino.FileIO;
using Xunit;

namespace Arches.Tests;

// --- [FIXTURES] ------------------------------------------------------------------------

internal static class ArchDocument {
    internal static RhinoObject Live(RhinoDoc doc, Guid id) => Assert.IsType<RhinoObject>(doc.Objects.FindId(id), exactMatch: false);
    internal static uint[] Undone(RhinoDoc doc) => [.. doc.GetUndoRecords().Select(static record => record.SerialNumber)];

    internal static IO<Unit> Pulled(RhinoDoc doc, Guid touched, Property<ArchState, double> size, double start, double end)
        => ArchState.Selected(doc, Some(touched)).Open(RhinoQuantities.Of(doc)).Using(store =>
            from opening in store.Now
            let held = size.In(opening)
            from begun in held.Write(EditPhase.Begin, start)
            from released in held.Write(EditPhase.Commit, end)
            select released);
}

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DocumentTests(Fixtures fixtures) {
    private static Point3d Extent(RhinoDoc doc, Guid id) => ArchDocument.Live(doc, id).Geometry.GetBoundingBox(accurate: true).Max;

    // --- [WALLS]

    [Fact]
    public async Task AnExtrusionWithoutAProfileCannotSupplyAWallSolid() {
        using Extrusion empty = new();
        _ = await Expect.FailReasonAsync(Interior.Solid.Of(empty).Bracket(), RhinoReason.Unsupported);
    }

    [Fact]
    public async Task ABoxExtrusionSuppliesFourPlanarSidesAndBothCapsForTheCut() {
        using Extrusion wall = Extrusion.CreateBoxExtrusion(new Box(new BoundingBox(-5d, 0d, -2d, 5d, 8d, 0d)), cap: true);
        Assert.IsType<Extrusion>(wall);
        await RhinoHost.RunAsync(Interior.Solid.Of(wall).Map(static solid => {
            Assert.True(solid.Brep.IsSolid);
            Assert.Equal(6, solid.Brep.Faces.Count);
            Assert.Equal(160d, solid.Brep.GetVolume(), ModelGrid.Model.Absolute);
            return unit;
        }).Bracket());
    }

    // --- [ROWS]

    [Fact]
    public async Task ThickeningAReopenedArcadeKeepsThePierAndScalesTheKeystonesOfBothBays() {
        string path = await fixtures.PathAsync("Arcade.3dm");
        using LineCurve guide = new(new Point3d(-5d, 0d, 0d), new Point3d(20d, 0d, 0d));
        Arch arch = (Springings.Semicircle with {
            Ring = new ArchRing(1d, 2d) { Count = 5, Keystone = true, KeyWidth = 2d, Projection = 0.5, Corner = ArcCorner.Round },
        }).Rowed(new Arcade(2) { Piers = [5d], Rail = ArcadeRail.Of(guide).ThrowIfFail() }).ThrowIfFail();
        Assert.True(guide.Translate(Vector3d.YAxis));
        Guid id = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from added in ArchObjects.Definition.Add(doc, arch)
            from saved in RhinoHost.Write(doc, path)
            select added));

        using File3dm file = Assert.IsType<File3dm>(File3dm.Read(path));
        Brep original = Assert.IsType<Brep>(Assert.IsType<File3dmObject>(file.Objects.FindId(id)).Geometry);
        Assert.Equal(6.5, original.GetBoundingBox(accurate: true).Max.Y, ModelGrid.Model.Absolute);
        Assert.True(original.AttachedDictionary.TryGetDictionary(ArchObjects.Definition.Codec.Name, out ArchivableDictionary stored));
        Arch opened = Assert.IsType<Envelope<Arch, ArchivableDictionary>.Decoded>(ArchObjects.Definition.Codec.FromDictionary(stored).ThrowIfFail()).Value;
        Assert.Equal(ArcCorner.Round, opened.Ring.ToFin().ThrowIfFail().Corner);
        Arch refitted = opened.Rowed(opened.Row with { Bays = 3 }).ThrowIfFail();
        RhinoHost.PointsClose(new(0d, 0d, 0d), refitted.Span.End, ModelGrid.Model.Absolute);
        RhinoHost.PointsClose(new(20d, 0d, 0d), refitted.Stood[^1].Span.End, ModelGrid.Model.Absolute);

        ArchState changed = ArchParameters.Ring.Written(Springings.InMetres(opened), 2d).ThrowIfFail();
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
            let owner = ArchDocument.Live(doc, id)
            let originals = ArchObjects.Definition.ObjectIds(owner).ToFrozenSet()
            from saved in IO.lift(ArchObjects.Definition.State(owner))
            from initial in IO.lift(() => {
                Assert.Equal(3, originals.Count);
                Assert.Equal(row, saved);
                Assert.All(originals, bay => Assert.IsType<Curve>(ArchDocument.Live(doc, bay).Geometry, exactMatch: false));
            })
            from edited in ArchObjects.Definition.Edit(doc, owner, static state => state.Rowed(state.Row with { Piers = [4d] }))
            let current = ArchDocument.Live(doc, id)
            from changed in IO.lift(ArchObjects.Definition.State(current))
            from spaced in IO.lift(() => {
                Seq<Guid> bays = ArchObjects.Definition.ObjectIds(current);
                Assert.True(originals.SetEquals(bays));
                Assert.Equal(4d, changed.Pier);
                BoundingBox[] bounds = [.. bays.Select(bay => Assert.IsType<Curve>(ArchDocument.Live(doc, bay).Geometry, exactMatch: false)
                    .GetBoundingBox(accurate: true)).OrderBy(static box => box.Min.X)];
                Assert.Equal(4d, bounds[1].Min.X - bounds[0].Max.X, doc.ModelAbsoluteTolerance);
                Assert.Equal(4d, bounds[2].Min.X - bounds[1].Max.X, doc.ModelAbsoluteTolerance);
            })
            select spaced));
    }

    // --- [FILES]

    [Fact]
    public async Task AnArchMovedInRhinoWithoutArchesIsReadWhereItStandsNow() {
        Arch moved = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from id in ArchObjects.Definition.Add(doc, Springings.Semicircle)
            from away in use(() => ArchDocument.Live(doc, id).Geometry.Duplicate())
            from shifted in Calls.Accepted(() => away.Transform(Transform.Translation(3d, 0d, 0d)))
            from opened in IO.lift(ArchObjects.Definition.Shell(away))
            from state in IO.lift(ArchObjects.Definition.State(opened))
            select state));

        RhinoHost.PointsClose(new(-2d, 0d, 0d), moved.Span.Start, ModelGrid.Model.Absolute);
    }

    // --- [EDITS]

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public Task PullingASpringingOfCoincidentCopiesMovesOnlyTheObjectTouched()
        => RhinoHost.InDocumentAsync(fixtures, static doc =>
            from metre in IO.lift(() => LengthUnit.Scale(in LengthUnit.Meters, doc.ModelUnits))
            from span in IO.lift(ArchSpan.Validated(Point3d.Origin, new Point3d(4d * metre, 0d, 0d), Vector3d.ZAxis))
            let pair = new Arch(ArchShape.First(ArchType.Semicircular), span)
            from original in ArchObjects.Definition.Add(doc, pair)
            from copy in ArchObjects.Definition.Add(doc, pair)
            from selected in Calls.Accepted(() => doc.Objects.Select(original) && doc.Objects.Select(copy))
            from pulled in ArchDocument.Pulled(doc, copy, ArchParameters.Span, 4d, 7d)
            from ends in IO.lift(() => {
                Assert.Equal(4d * metre, Extent(doc, original).X, doc.ModelAbsoluteTolerance);
                Assert.Equal(7d * metre, Extent(doc, copy).X, doc.ModelAbsoluteTolerance);
            })
            select ends);

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public Task CancellingAfterSeveralPreviewsLeavesBothTheDocumentAndUndoStackAlone() {
        return RhinoHost.InDocumentAsync(fixtures, static doc =>
            from metre in IO.lift(() => LengthUnit.Scale(in LengthUnit.Meters, doc.ModelUnits))
            from span in IO.lift(ArchSpan.Validated(Point3d.Origin, new Point3d(6d * metre, 0d, 0d), Vector3d.ZAxis))
            from id in ArchObjects.Definition.Add(doc, new Arch(ArchShape.First(ArchType.Semicircular), span))
            from selected in Calls.Accepted(() => doc.Objects.Select(id))
            from cancelled in Cancel(doc, id, metre)
            select cancelled);

        static IO<Unit> Cancel(RhinoDoc doc, Guid id, double metre) {
            uint[] prior = ArchDocument.Undone(doc);
            return ArchState.Selected(doc, Some(id)).Open(RhinoQuantities.Of(doc)).Using<Unit>(store =>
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
                    Curve original = Assert.IsType<Curve>(ArchDocument.Live(doc, id).Geometry, exactMatch: false);
                    RhinoHost.PointsClose(new(3d * metre, 3d * metre, 0d), original.PointAtNormalizedLength(0.5), doc.ModelAbsoluteTolerance);
                    Assert.Equal(prior, ArchDocument.Undone(doc));
                })
                select discarded);
        }
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public Task ASharedCrownStopsEachArchAtItsOwnLimitAndUndoesBothInOneStep() {
        return RhinoHost.InDocumentAsync(fixtures, static doc =>
            from metre in IO.lift(() => LengthUnit.Scale(in LengthUnit.Meters, doc.ModelUnits))
            from gothic in IO.lift(ArchSpan.Validated(Point3d.Origin, new Point3d(4d * metre, 0d, 0d), Vector3d.ZAxis))
            from circular in IO.lift(ArchSpan.Validated(new Point3d(6d * metre, 0d, 0d), new Point3d(11d * metre, 0d, 0d), Vector3d.ZAxis))
            from first in ArchObjects.Definition.Add(doc, new Arch(ArchShape.First(ArchType.Drop), gothic))
            from second in ArchObjects.Definition.Add(doc, new Arch(ArchShape.First(ArchType.Segmental), circular))
            from picked in Calls.Accepted(() => doc.Objects.Select(second) && doc.Objects.Select(first))
            from edited in Replay(doc, first, second, metre)
            select edited);

        static IO<Unit> Replay(RhinoDoc doc, Guid first, Guid second, double metre) {
            uint[] prior = ArchDocument.Undone(doc);
            QuantityFormat format = RhinoQuantities.Of(doc);
            double equilateral = 2d * double.Sqrt(3d);
            return ArchState.Selected(doc, Some(first)).Open(format).Using<Unit>(store =>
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
                    Assert.Equal(prior, ArchDocument.Undone(doc).Skip(1));
                    return (doc.GetUndoRecords()[0].Description, History: RhinoApp.CommandHistoryWindowText[history..]);
                })
                from undone in UndoRecords.Move(doc, -1)
                from restored in IO.lift(() => {
                    Assert.Equal(4d * double.Sqrt(0.55) * metre, Extent(doc, first).Y, doc.ModelAbsoluteTolerance);
                    Assert.Equal(5d * double.Sqrt(3d) / 6d * metre, Extent(doc, second).Y, doc.ModelAbsoluteTolerance);
                })
                from redone in UndoRecords.Move(doc, 1)
                from pointed in IO.lift(ArchObjects.Definition.State(ArchDocument.Live(doc, first)))
                from round in IO.lift(ArchObjects.Definition.State(ArchDocument.Live(doc, second)))
                from replayed in IO.lift(() => {
                    Assert.Equal((ArchType.Equilateral, ArchType.Semicircular), (pointed.Shape.Type, round.Shape.Type));
                    Assert.Contains(nameof(ArchState.Rise), written.Description, StringComparison.OrdinalIgnoreCase);
                    Assert.Contains(format.Write(new Notation.Spatial(), equilateral), written.Description, StringComparison.Ordinal);
                    Assert.Contains(nameof(ArchType.Equilateral), written.Description, StringComparison.OrdinalIgnoreCase);
                    Assert.Contains(written.Description, written.History, StringComparison.Ordinal);
                })
                select replayed);
        }
    }
}
