using Arches.Placement;
using Arches.Viewport;
using Arches.Viewport.Controls;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.Geometry.Curves;
using Rasm.Masonry;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI.Styling;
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

    internal static IO<Unit> Pulled(RhinoDoc doc, Guid touched, Property<ArchState, double> size, double start, double end)
        => (from store in Scopes.Acquired(ArchState.Selected(doc, Some(touched)).Open(RhinoQuantities.Of(doc)))
            from opening in store.Now
            let held = size.In(opening)
            from begun in held.Write(EditPhase.Begin, start)
            from released in held.Write(EditPhase.Commit, end)
            select released).Bracket();
}

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DocumentTests(Fixtures fixtures) {
    private static Point3d Extent(RhinoDoc doc, Guid id) => ArchDocument.Live(doc, id).Geometry.GetBoundingBox(accurate: true).Max;

    // --- [FILES]

    [Fact]
    public async Task AnArcadeReopenedFromItsFileFitsMoreBaysOnItsRailAndThickensWithItsKeystones() {
        string path = await fixtures.PathAsync("Arcade.3dm");
        using LineCurve guide = new(new Point3d(-5d, 0d, 0d), new Point3d(20d, 0d, 0d));
        Arch arch = (Springings.Semicircle with {
            Ring = new ArchRing(1d, 2d) { Count = 5, Keystone = true, KeyWidth = 2d, Projection = 0.5, Corner = ArcCorner.Round },
        }).Rowed(new Arcade(2) { Piers = [5d], Rail = ArcadeRail.Of(guide).ThrowIfFail() }).ThrowIfFail();
        Guid id = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from added in ArchObjects.Definition.Add(doc, arch)
            from saved in RhinoHost.Write(doc, path)
            select added));

        using File3dm file = Assert.IsType<File3dm>(File3dm.Read(path));
        Assert.True(Assert.IsType<File3dmObject>(file.Objects.FindId(id)).Geometry.AttachedDictionary.TryGetDictionary(ArchObjects.Definition.Codec.Name, out ArchivableDictionary stored));
        Arch opened = Assert.IsType<Envelope<Arch, ArchivableDictionary>.Decoded>(ArchObjects.Definition.Codec.FromDictionary(stored).ThrowIfFail()).Value;
        Assert.Equal(arch, opened);
        Assert.Equal([0d, 10d, 20d], opened.Rowed(opened.Row with { Bays = 3 }).ThrowIfFail().Stood.Map(static bay => double.Round(bay.Span.End.X, 9)));

        ArchState changed = ArchParameters.Ring.Written(new ArchState(opened, [], 1d), 2d).ThrowIfFail();
        using GeometryBase thickened = await RhinoHost.RunAsync(ArchObjects.Definition.Build(ModelGrid.Model, changed.Arch));
        Assert.Equal(2d * (24d * double.Pi * 2d / 3d + 39d * double.Pi / 3d), Assert.IsType<Brep>(thickened).GetVolume(), 150d * ModelGrid.Model.Absolute);
    }

    // --- [EDITS]

    [Fact]
    public async Task ChangingOneArchOfSevenRewritesItsStonesAloneAndKeepsWhatEachWasGiven() {
        Arch row = (Springings.Semicircle with { Ring = new ArchRing(1.5, 2d) { Count = 13, Joint = 0.01, Rings = 3, Rough = true } })
            .Rowed(new Arcade(7) { Piers = [4d, 5d, 4d, 6d, 4d, 5d] }).ThrowIfFail();
        await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from id in ArchObjects.Definition.Add(doc, row)
            let parts = ArchObjects.Definition.ObjectIds(ArchDocument.Live(doc, id))
            from painted in parts.IterM(part => (
                from attributes in Scopes.Acquired(Calls.Of(() => doc.Objects.FindId(part)?.Attributes.Duplicate()))
                from marked in Calls.Accepted(() => attributes.SetUserString("Paint", part.ToString()))
                from written in Calls.Accepted(() => doc.Objects.ModifyAttributes(part, attributes, quiet: true))
                select written).Bracket())
            let before = Stones(doc, id)
            from edited in ArchObjects.Definition.Edit(doc, ArchDocument.Live(doc, id),
                static arch => arch.Varied(3, static bay => bay with { Shape = ArchShape.First(ArchType.Segmental) }))
            let after = Stones(doc, id)
            from kept in IO.lift(() => {
                Assert.All(before.Filter(static stone => stone.Bay != 4 && !stone.Owns), stone => Assert.Contains(stone, after));
                Assert.Equal(before.Filter(static stone => stone.Bay != 4).Map(static stone => stone.Id).Order(), after.Filter(static stone => stone.Bay != 4).Map(static stone => stone.Id).Order());
                Seq<(Guid Id, uint Serial, int Bay, bool Owns, string Paint)> altered = after.Filter(static stone => stone.Bay == 4).Strict();
                Assert.NotEmpty(altered);
                Assert.All(altered, stone => Assert.DoesNotContain(stone.Serial, before.Map(static prior => prior.Serial)));
                Assert.All(altered.Filter(stone => parts.Exists(stone.Id.Equals)), static stone => Assert.Equal(stone.Id.ToString(), stone.Paint));
            })
            select kept));

        static Seq<(Guid Id, uint Serial, int Bay, bool Owns, string Paint)> Stones(RhinoDoc doc, Guid id)
            => ArchObjects.Definition.ObjectIds(ArchDocument.Live(doc, id)).Map(part => {
                RhinoObject stone = ArchDocument.Live(doc, part);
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
            select ends).OnMainThread);
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task ASharedCrownStopsEachArchAtItsOwnLimitAndUndoesBothInOneStep() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        double equilateral = 2d * double.Sqrt(3d);
        await RhinoHost.RunAsync((
            from metre in IO.lift(() => LengthUnit.Scale(in LengthUnit.Meters, doc.ModelUnits))
            from gothic in IO.lift(ArchSpan.Validated(Point3d.Origin, new Point3d(4d * metre, 0d, 0d), Vector3d.ZAxis))
            from circular in IO.lift(ArchSpan.Validated(new Point3d(6d * metre, 0d, 0d), new Point3d(11d * metre, 0d, 0d), Vector3d.ZAxis))
            from first in ArchObjects.Definition.Add(doc, new Arch(ArchShape.First(ArchType.Drop), gothic))
            from second in ArchObjects.Definition.Add(doc, new Arch(ArchShape.First(ArchType.Segmental), circular))
            from picked in Calls.Accepted(() => doc.Objects.Select(second) && doc.Objects.Select(first))
            let records = doc.GetUndoRecords().Length
            from released in ArchDocument.Pulled(doc, first, ArchParameters.Rise, 2d, equilateral)
            from written in IO.lift(() => {
                Assert.Equal(equilateral * metre, Extent(doc, first).Y, doc.ModelAbsoluteTolerance);
                Assert.Equal(2.5 * metre, Extent(doc, second).Y, doc.ModelAbsoluteTolerance);
                Assert.Equal(records + 1, doc.GetUndoRecords().Length);
            })
            from undone in UndoRecords.Move(doc, -1)
            from restored in IO.lift(() => {
                Assert.Equal(4d * double.Sqrt(0.55) * metre, Extent(doc, first).Y, doc.ModelAbsoluteTolerance);
                Assert.Equal(5d * double.Sqrt(3d) / 6d * metre, Extent(doc, second).Y, doc.ModelAbsoluteTolerance);
            })
            select restored).OnMainThread);
    }
}
