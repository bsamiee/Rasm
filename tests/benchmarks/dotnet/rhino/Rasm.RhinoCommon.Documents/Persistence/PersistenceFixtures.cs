using System.Drawing;
using System.Globalization;
using Rasm.Benchmarking;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Files;
using Rhino.DocObjects;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Documents.Benchmarks.Persistence;

// --- [TYPES] ---------------------------------------------------------------------------

public enum ArchivesRegime {
    Resolved = 0,
    Dangling = 1,
}

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Building(File3dm Archive, Seq<int> Layers, Seq<int> Materials, Seq<int> Blocks, Seq<int> Groups);

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class PersistenceFixtures {
    private const int Storeys = 8;
    private static readonly Seq<string> s_systems = ["Walls", "Slabs", "Doors", "Windows", "Furniture"];

    internal static Building Built(int objects, uint seed) {
        File3dm archive = new();
        s_systems.Iter(system => {
            using Material material = new() { Name = system };
            archive.AllMaterials.Add(material);
        });
        Seq<int> materials = toSeq(archive.AllMaterials.Select(static material => material.Index)).Strict();
        toSeq(Range(0, Storeys)).Iter(storey => {
            Guid level = archive.AllLayers.FindIndex(archive.AllLayers.AddLayer(string.Create(CultureInfo.InvariantCulture, $"Level {storey:D2}"), Color.SlateGray)).Id;
            s_systems.AsIterable().Iter((system, index) => {
                using Layer layer = new() { Name = system, ParentLayerId = level, RenderMaterialIndex = materials[index] };
                archive.AllLayers.Add(layer);
            });
        });
        Seq<int> layers = toSeq(archive.AllLayers.Where(static layer => layer.ParentLayerId != Guid.Empty).Select(static layer => layer.Index)).Strict();
        Seq<int> blocks = s_systems.Take(3).Map((system, index) => {
            using Brep part = Brep.CreateFromBox(new BoundingBox(Point3d.Origin, new Point3d(0.9d + index, 0.2d, 2.1d)));
            using ObjectAttributes attributes = new() { LayerIndex = layers[index] };
            return archive.AllInstanceDefinitions.Add(system, "Benchmark type", Point3d.Origin, part, attributes);
        }).Strict();
        Building building = new(archive, layers, materials, blocks, toSeq(Range(0, int.Max(1, objects / 50))).Map(_ => archive.AllGroups.AddGroup()).Strict());
        _ = Placed(building, objects, start: 0, seed);
        return building;
    }

    internal static Seq<Guid> Placed(Building building, int objects, int start, uint seed)
        => toSeq(new DeterministicLcg(seed).Generate(objects, (rng, offset) => {
            (Point3d point, DeterministicLcg next) = rng.NextPoint(60d);
            int index = start + offset;
            using ObjectAttributes attributes = new() {
                LayerIndex = building.Layers[index % building.Layers.Count],
                MaterialSource = ObjectMaterialSource.MaterialFromObject,
                MaterialIndex = building.Materials[index % building.Materials.Count],
            };
            attributes.AddToGroup(building.Groups[index % building.Groups.Count]);
            Guid id = index % 4 is 0
                ? building.Archive.Objects.AddInstanceObject(building.Blocks[index % building.Blocks.Count], Transform.Translation(point.X, point.Y, index % Storeys * 3.6d), attributes)
                : building.Archive.Objects.AddPoint(point, attributes);
            return id != Guid.Empty ? (id, next) : throw new InvalidOperationException(string.Create(CultureInfo.InvariantCulture, $"Archive refused object {index}."));
        }).Items);

    internal static HashSet<Guid> Broken(Building building, ArchivesRegime regime) {
        Seq<File3dmObject> broken = regime switch {
            ArchivesRegime.Resolved => [],
            ArchivesRegime.Dangling => toSeq(building.Archive.Objects
                .Where(static held => held.Attributes.MaterialSource is ObjectMaterialSource.MaterialFromObject)
                .Where(static (_, index) => index % 8 is 0)).Strict(),
        };
        int missing = building.Archive.AllMaterials.Max(static material => material.Index) + 1;
        broken.Iter(held => held.Attributes.MaterialIndex = missing);
        return toHashSet(broken.Select(static held => held.Id));
    }

    internal static ulong Digest(ArchiveGraph graph)
        => DigestValidator.HashSpan([graph.Components.VertexCount, graph.Components.EdgeCount, graph.Dangling.Count, .. toSeq(RelationKind.Items).Map(kind => graph.Coverage.Find(kind).IfNone(0))]);
}
