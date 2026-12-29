using System.Drawing;
using System.Globalization;
using Rasm.Benchmarking;
using Rhino.DocObjects;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Benchmarks.Documents.Files;

// --- [FIXTURES] ------------------------------------------------------------------------

internal sealed class Building(File3dm archive, Seq<int> layers, Seq<int> materials, Seq<int> blocks, Seq<int> groups) {
    internal Seq<Guid> Place(int count, int start) {
        Random random = new(start);
        return toSeq(Enumerable.Range(start, count)).Map(index => {
            int layer = index % layers.Count;
            using ObjectAttributes attributes = new() {
                LayerIndex = layers[layer],
                MaterialSource = ObjectMaterialSource.MaterialFromObject,
                MaterialIndex = materials[layer % materials.Count],
            };
            attributes.AddToGroup(groups[index % groups.Count]);
            Point3d at = new(Drawn(), Drawn(), layer / materials.Count * 3.6d);
            Guid id = index % 4 is 0
                ? archive.Objects.AddInstanceObject(blocks[index % blocks.Count], Transform.Translation(at.X, at.Y, at.Z), attributes)
                : archive.Objects.AddPoint(at, attributes);
            DigestValidator.Require(nameof(Place), id != Guid.Empty);
            return id;
        }).Strict();

        double Drawn() => double.Lerp(-60d, 60d, random.NextDouble());
    }

    internal static Building Populate(File3dm archive, int objects, int storeys = 8, int groupSize = 32) {
        Seq<string> systems = ["Walls", "Slabs", "Doors", "Windows", "Furniture"];
        systems.Iter(system => {
            using Material material = new() { Name = system };
            archive.AllMaterials.Add(material);
        });
        Seq<int> materials = toSeq(archive.AllMaterials.Select(static material => material.Index)).Strict();
        toSeq(Range(0, storeys)).Iter(storey => {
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
        int groups = (int)double.Ceiling((double)objects / groupSize);
        Building building = new(archive, layers, materials, blocks, toSeq(Range(0, groups)).Map(_ => archive.AllGroups.AddGroup()).Strict());
        _ = building.Place(objects, start: 0);
        return building;
    }
}
