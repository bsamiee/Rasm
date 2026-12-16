using Arches.Masonry;
using Arches.Profiles;
using Arches.Widgets;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Modeling;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.UI.Editing;
using Rhino;
using Rhino.Collections;
using Rhino.FileIO;
using Xunit;

namespace Arches.Tests;

public sealed class DocumentTests(Fixtures fixtures) {
    [Fact]
    public async Task ThickeningAReopenedArcadeKeepsThePierAndScalesTheKeystonesOfBothBays() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        string path = Path.Combine(folder.FullName, "Arcade.3dm");
        Arch arch = new(ArchShape.First(ArchType.Semicircular), ArchSpan.Create(new Point3d(-5d, 0d, 0d), new Point3d(5d, 0d, 0d), Vector3d.ZAxis)) {
            Ring = Some(new ArchRing(1d, 2d) { Count = 5, Keystone = true, KeyWidth = 2d, Projection = 0.5 }),
            Row = new ArchRow(2) { Pier = Some(5d) },
        };
        Guid id = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from options in use(static () => new FileWriteOptions { SuppressDialogBoxes = true })
            from added in Arch.Definition.Add(doc, arch)
            from saved in Products.Accepted(() => doc.Write3dmFile(path, options))
            select added));

        using File3dm file = Assert.IsType<File3dm>(File3dm.Read(path));
        File3dmObject item = Assert.IsType<File3dmObject>(file.Objects.FindId(id));
        Brep original = Assert.IsType<Brep>(item.Geometry);
        Assert.Equal(6.5, original.GetBoundingBox(true).Max.Y, ModelGrid.Model.Absolute);
        Assert.True(original.AttachedDictionary.TryGetDictionary(nameof(Arch), out ArchivableDictionary stored));
        Arch opened = Assert.IsType<StoredRecord<Arch>.Decoded>(Arch.Definition.Codec.FromDictionary(stored).ThrowIfFail()).Value;
        ArchState changed = ArchParts.Ring.Written(new ArchState(opened, [], 1d), 2d).ThrowIfFail();
        using GeometryBase geometry = await RhinoHost.RunAsync(Arch.Definition.Build(ModelGrid.Model, changed.Arch));
        Brep thickened = Assert.IsType<Brep>(geometry);
        using Shapes<Brep> blocks = new(toSeq(thickened.GetConnectedComponents()));
        Assert.Collection(blocks.Values.Select(static stone => stone.GetBoundingBox(true))
            .Where(box => double.Abs(box.Max.Y - 8d) <= ModelGrid.Model.Absolute)
            .Select(static box => box.Center.X).Order(),
            x => Assert.Equal(0d, x, ModelGrid.Model.Absolute),
            x => Assert.Equal(15d, x, ModelGrid.Model.Absolute));
    }

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public async Task ASharedCrownStopsEachArchAtItsOwnLimitAndUndoesBothInOneStep() {
        RhinoDoc doc = await fixtures.TakeAsync(RhinoHost.Document);
        double equilateral = 2d * double.Sqrt(3d);
        await RhinoHost.RunAsync((
            from metre in IO.lift(() => LengthUnit.Scale(in LengthUnit.Meters, doc.ModelUnits))
            let gothic = new Arch(ArchShape.First(ArchType.Drop), ArchSpan.Create(Point3d.Origin, new Point3d(4d * metre, 0d, 0d), Vector3d.ZAxis))
            let circular = new Arch(ArchShape.First(ArchType.Segmental), ArchSpan.Create(new Point3d(6d * metre, 0d, 0d), new Point3d(11d * metre, 0d, 0d), Vector3d.ZAxis))
            from first in Arch.Definition.Add(doc, gothic)
            from second in Arch.Definition.Add(doc, circular)
            from picked in Products.Accepted(() => doc.Objects.Select(second) && doc.Objects.Select(first))
            let format = RhinoQuantities.Of(doc)
            from store in Products.Acquired(Store.Open(ArchState.Selected(doc, Some(first)), format))
            from opening in store.Now
            let crown = ArchParts.Rise.In(opening)
            from begun in crown.Write(EditPhase.Begin, equilateral)
            from dragged in crown.Write(EditPhase.Preview, equilateral)
            from preview in store.Now
            from cancelled in crown.Write(EditPhase.Cancel, equilateral)
            from cleared in store.Now
            from discarded in IO.lift(() => {
                Assert.Collection(preview.Targets,
                    state => Assert.Equal(equilateral * metre, state.Arch.Top.Y, doc.ModelAbsoluteTolerance),
                    state => Assert.Equal(2.5 * metre, state.Arch.Top.Y, doc.ModelAbsoluteTolerance));
                Assert.True(cleared.Held.IsNone);
                Assert.Equal(opening.Targets, cleared.Targets);
                Assert.Empty(doc.GetUndoRecords());
            })
            from draggedAgain in crown.Write(EditPhase.Begin, equilateral)
            from moved in crown.Write(EditPhase.Preview, 3d)
            from released in crown.Write(EditPhase.Commit, equilateral)
            from written in IO.lift(() => {
                Assert.Equal(equilateral * metre, doc.Objects.FindId(first).Geometry.GetBoundingBox(true).Max.Y, doc.ModelAbsoluteTolerance);
                Assert.Equal(2.5 * metre, doc.Objects.FindId(second).Geometry.GetBoundingBox(true).Max.Y, doc.ModelAbsoluteTolerance);
                string description = Assert.Single(doc.GetUndoRecords()).Description;
                Assert.Contains("Rise", description, StringComparison.OrdinalIgnoreCase);
                Assert.Contains(format.Write(new Rasm.UI.Editing.Quantities.Dimension.Spatial(), equilateral), description, StringComparison.Ordinal);
                Assert.Contains("equilateral", description, StringComparison.OrdinalIgnoreCase);
            })
            from undone in UndoRecords.Undo(doc)
            from restored in IO.lift(() => {
                Assert.Equal(4d * double.Sqrt(0.55) * metre, doc.Objects.FindId(first).Geometry.GetBoundingBox(true).Max.Y, doc.ModelAbsoluteTolerance);
                Assert.Equal(5d * double.Sqrt(3d) / 6d * metre, doc.Objects.FindId(second).Geometry.GetBoundingBox(true).Max.Y, doc.ModelAbsoluteTolerance);
            })
            select restored).Bracket().OnMainThread);
    }
}
