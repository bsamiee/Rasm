using System.Globalization;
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

    public Seq<Guid> Rows(RhinoDoc doc) => Seq(doc.HatchPatterns[Hatch].Id, Assert.IsType<Linetype>(doc.Linetypes[Line]).Id, Assert.IsType<SectionStyle>(doc.SectionStyles[Section]).Id, doc.Layers[Layer].Id);

    public Seq<int> Blocks(RhinoDoc doc, int levels, int width)
        => toSeq(Enumerable.Range(0, levels * width)).Fold(Seq<int>(), (made, at) => {
            using Point point = new(new Point3d(at, 0, 0));
            using InstanceReferenceGeometry? nested = at < width ? null : new(doc.InstanceDefinitions[made[at - width]].Id, Transform.Translation(1, 0, 0));
            using ObjectAttributes onLayer = new() { LayerIndex = Layer };
            GeometryBase[] parts = nested is null ? [point] : [point, nested];
            return made.Add(doc.InstanceDefinitions.Add(string.Create(CultureInfo.InvariantCulture, $"Block {at}"), "", Point3d.Origin, parts, parts.Select(_ => onLayer)));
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
        (Seq<Guid> read, HashSet<Guid> gone, Seq<Guid> purged, int left, Seq<bool> kept, int blocks) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from wall in IO.lift(() => Wall.Of(doc))
            let made = wall.Blocks(doc, Levels, 2)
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
}
