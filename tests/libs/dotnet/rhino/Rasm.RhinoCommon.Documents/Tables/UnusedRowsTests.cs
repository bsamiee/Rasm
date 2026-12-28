using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rhino;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Tables;

// --- [FIXTURES] ------------------------------------------------------------------------

file sealed record Wall(int Hatch, int Line, int Section, int Layer) {
    public static Wall Of(RhinoDoc doc) {
        using HatchPattern hatched = HatchPattern.Defaults.Hatch1;
        (int hatch, int line) = (doc.HatchPatterns.Add(hatched), doc.Linetypes.Add("Cut", [1d, -1d]));
        using SectionStyle cut = new() { Name = "Section", HatchIndex = hatch, BoundaryLinetypeIndex = line };
        int section = doc.SectionStyles.Add(cut);
        using Layer drawn = new() { Name = "Wall", SectionStyleIndex = section };
        drawn.SetPerViewportColor(Guid.NewGuid(), System.Drawing.Color.Red);
        return new(hatch, line, section, doc.Layers.Add(drawn));
    }

    public Seq<Guid> Rows(RhinoDoc doc) => Seq(doc.HatchPatterns[Hatch].Id, doc.Linetypes[Line].Id, doc.SectionStyles[Section].Id, doc.Layers[Layer].Id);

    public Seq<int> Blocks(RhinoDoc doc, int levels, int width)
        => toSeq(Enumerable.Range(0, levels * width)).Fold(Seq<int>(), (made, at) => {
            using Point point = new(new Point3d(at, 0, 0));
            using InstanceReferenceGeometry? nested = at < width ? null : new(doc.InstanceDefinitions[made[at - width]].Id, Transform.Translation(1, 0, 0));
            using ObjectAttributes onLayer = new() { LayerIndex = Layer };
            GeometryBase[] parts = nested is null ? [point] : [point, nested];
            return made.Add(doc.InstanceDefinitions.Add($"Block {at}", "", Point3d.Origin, parts, parts.Select(_ => onLayer)));
        });

    public static HashSet<Guid> Alive(RhinoDoc doc)
        => toHashSet((Conversions.Rows<ModelComponent>(doc.HatchPatterns) + Conversions.Rows<ModelComponent>(doc.Linetypes) + Conversions.Rows<ModelComponent>(doc.SectionStyles)
                + Conversions.Rows<ModelComponent>(doc.DimStyles) + Conversions.Rows<ModelComponent>(doc.Layers) + Conversions.Rows<ModelComponent>(doc.Groups)
                + Conversions.Rows<ModelComponent>(doc.InstanceDefinitions))
            .Filter(static row => !row.IsDeleted).Map(static row => row.Id));
}

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class UnusedRowsTests {
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ThePurgeRemovesExactlyTheRowsOfItsReadingThroughSixLevelsOfBlocks(bool placed) {
        const int Levels = 6;
        const int Width = 67;
        (Seq<Guid> read, HashSet<Guid> gone, Seq<Guid> purged, int left, Seq<bool> kept, int blocks) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from wall in IO.lift(() => Wall.Of(doc))
            let made = wall.Blocks(doc, Levels, Width)
            let instances = placed ? Seq(doc.Objects.AddInstanceObject(made[^1], Transform.Identity)) : []
            let empty = doc.Groups.Add("Empty")
            let before = Wall.Alive(doc)
            from unused in UnusedRows.Read(doc)
            from purged in unused.Purge(doc)
            let after = Wall.Alive(doc)
            from rest in UnusedRows.Read(doc)
            select (unused.Rows.Map(static row => row.Identity.Id).Strict(), before - after, purged.Map(static row => row.Id).Strict(), rest.Rows.Count,
                wall.Rows(doc).Map(after.Contains).Strict(), made.Count(index => !doc.InstanceDefinitions[index].IsDeleted))));

        Assert.Equal(toHashSet(read), gone);
        Assert.Equal(read, purged);
        Assert.Equal(0, left);
        Assert.All(kept, held => Assert.Equal(placed, held));
        Assert.Equal(placed ? Levels : 0, blocks);
    }

    [Fact]
    public async Task ARowACallerKeepsHoldsWhatItUses() {
        (Seq<Guid> chosen, Seq<Guid> rows) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from wall in IO.lift(() => Wall.Of(doc))
            from unused in UnusedRows.Read(doc)
            select (unused.Keeping(static row => row.Type is ModelComponentType.SectionStyle).Rows.Map(static row => row.Identity.Id).Strict(), wall.Rows(doc))));

        Assert.Equal(rows[^1], Assert.Single(chosen));
    }

    [Fact]
    public async Task RowsPlacedSinceTheReadingStayAndRowsAddedSinceAreLeftAlone() {
        (Seq<bool> kept, bool late) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from wall in IO.lift(() => Wall.Of(doc))
            let blocks = wall.Blocks(doc, 2, 1)
            from unused in UnusedRows.Read(doc)
            let instance = doc.Objects.AddInstanceObject(blocks[^1], Transform.Identity)
            from added in use(static () => new Layer { Name = "Late" })
            let layer = doc.Layers.Add(added)
            from purged in unused.Purge(doc)
            let after = Wall.Alive(doc)
            select ((wall.Rows(doc) + blocks.Map(index => doc.InstanceDefinitions[index].Id)).Map(after.Contains).Strict(), after.Contains(doc.Layers[layer].Id))));

        Assert.All(kept, Assert.True);
        Assert.True(late);
    }

    [Fact]
    public async Task ARefusedEditAroundAPurgePutsEveryRowBack() {
        (HashSet<Guid> before, HashSet<Guid> after) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from wall in IO.lift(() => Wall.Of(doc))
            let blocks = wall.Blocks(doc, 3, 2)
            let held = Wall.Alive(doc)
            from unused in UnusedRows.Read(doc)
            from refused in Commits.Commit(doc, "Outer", unused.Purge(doc).Bind(static _ => IO.fail<Unit>(Errors.Closed))).Try().Run().As()
            select (held, Wall.Alive(doc))));

        Assert.Equal(before, after);
    }

    // --- [HATCHES]

    [Fact]
    public async Task AHatchADeletedSectionStyleStillNamesIsTakenAndOneInADeletedBlockIsFree() {
        (Seq<Guid> unused, Guid named, Guid free, Fin<ComponentIdentity> refused, Fin<ComponentIdentity> removed) = await RhinoHost.RunAsync(RhinoHost.Headless(static doc =>
            from wall in IO.lift(() => Wall.Of(doc))
            from inner in use(static () => HatchPattern.Defaults.Hatch2)
            let pattern = doc.HatchPatterns.Add(inner)
            from outline in use(static () => new Rectangle3d(Plane.WorldXY, 10d, 10d).ToNurbsCurve())
            from hatch in use(() => Assert.Single(Hatch.Create(outline, pattern, rotationRadians: 0d, scale: 1d, tolerance: 0.01d)))
            let block = doc.InstanceDefinitions.Add("Filled", "", Point3d.Origin, [hatch])
            let deleted = doc.InstanceDefinitions.Delete(block, deleteReferences: false, quiet: true)
                && doc.Layers.Delete(wall.Layer, quiet: true) && doc.SectionStyles.Delete(wall.Section, quiet: true)
            let named = doc.HatchPatterns[wall.Hatch].Id
            let free = doc.HatchPatterns[pattern].Id
            from read in UnusedRows.Read(doc)
            from refused in HatchPatterns.Table.Remove(doc, named, Prune.Delete).Try().Run().As()
            from removed in HatchPatterns.Table.Remove(doc, free, Prune.Delete).Try().Run().As()
            select (read.Rows.Map(static row => row.Identity.Id).Strict(), named, free, refused, removed)));

        Assert.DoesNotContain(named, unused);
        Assert.Contains(free, unused);
        Expect.FailedReason(refused, RhinoReason.Taken);
        Assert.Equal(free, removed.ThrowIfFail().Id);
    }
}
