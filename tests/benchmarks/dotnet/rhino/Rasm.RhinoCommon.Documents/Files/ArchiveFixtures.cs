using System.Drawing;
using System.Globalization;
using Rasm.Benchmarking;
using Rhino.DocObjects;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Documents.Benchmarks.Files;

// --- [MODELS] --------------------------------------------------------------------------

internal sealed record Building(File3dm Archive, Seq<int> Layers, Seq<int> Materials, Seq<int> Blocks, Seq<int> Groups) {
    internal Seq<Guid> Place(int count, int start)
        => toSeq(new DeterministicLcg(341u + (uint)start).Generate(count, (rng, offset) => {
            (Point3d point, DeterministicLcg next) = rng.NextTriple(-60d, 60d, static (x, y, z) => new Point3d(x, y, z));
            int index = start + offset;
            int layer = index % Layers.Count;
            using ObjectAttributes attributes = new() {
                LayerIndex = Layers[layer],
                MaterialSource = ObjectMaterialSource.MaterialFromObject,
                MaterialIndex = Materials[layer % Materials.Count],
            };
            attributes.AddToGroup(Groups[index % Groups.Count]);
            double height = layer / Materials.Count * 3.6d;
            Guid id = index % 4 is 0
                ? Archive.Objects.AddInstanceObject(Blocks[index % Blocks.Count], Transform.Translation(point.X, point.Y, height), attributes)
                : Archive.Objects.AddPoint(new Point3d(point.X, point.Y, height), attributes);
            DigestValidator.Require(nameof(Place), id != Guid.Empty);
            return (id, next);
        }).Items);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class ArchiveFixtures {
    internal static Building Populate(File3dm archive, int objects) {
        Seq<string> systems = ["Walls", "Slabs", "Doors", "Windows", "Furniture"];
        systems.Iter(system => {
            using Material material = new() { Name = system };
            archive.AllMaterials.Add(material);
        });
        Seq<int> materials = toSeq(archive.AllMaterials.Select(static material => material.Index)).Strict();
        toSeq(Range(0, 8)).Iter(storey => {
            int index = archive.AllLayers.AddLayer(string.Create(CultureInfo.InvariantCulture, $"Level {storey:D2}"), Color.SlateGray);
            Guid parent = DigestValidator.Required(archive.AllLayers.FindIndex(index)).Id;
            systems.AsIterable().Iter((system, at) => {
                using Layer layer = new() { Name = system, ParentLayerId = parent, RenderMaterialIndex = materials[at] };
                archive.AllLayers.Add(layer);
            });
        });
        Seq<int> layers = toSeq(archive.AllLayers.Where(static layer => layer.ParentLayerId != Guid.Empty).Select(static layer => layer.Index)).Strict();
        Seq<int> blocks = systems.Take(3).Map((system, index) => {
            using Brep part = Brep.CreateFromBox(new BoundingBox(Point3d.Origin, new Point3d(0.9d + index, 0.2d, 2.1d)));
            using ObjectAttributes attributes = new() { LayerIndex = layers[index] };
            return archive.AllInstanceDefinitions.Add(system, system, Point3d.Origin, part, attributes);
        }).Strict();
        Building building = new(archive, layers, materials, blocks, toSeq(Range(0, objects / 32)).Map(_ => archive.AllGroups.AddGroup()).Strict());
        _ = building.Place(objects, 0);
        return building;
    }
}
