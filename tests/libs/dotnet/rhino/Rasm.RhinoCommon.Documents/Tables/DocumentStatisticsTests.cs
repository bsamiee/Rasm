using Rasm.RhinoCommon.Documents.Blocks;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.Traversals;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Tables;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class DocumentStatisticsTests {
    [Theory]
    [InlineData(0)]
    [InlineData(3)]
    public Task FixtureBoundsCoverPlacedBlockMembersAndExcludeExistingObjects(int placements)
        => RhinoHost.RunAsync(RhinoHost.Headless(doc => IO.lift(() => {
            Guid existing = doc.Objects.AddPoint(new Point3d(10_000d, -20_000d, 30_000d));
            Assert.NotEqual(Guid.Empty, existing);
            SceneSpec spec = new(LayerCount: 0, CurveCount: 0, SurfaceCount: 0, BrepCount: 0,
                MeshResolution: 0, BlockDefinitionCount: 2, InstancesPerBlock: placements, ObjectsPerBlock: 4);
            SceneSummary summary = DeterministicFixtures.PopulateScene(doc, spec, TestContext.Current.CancellationToken);
            InstanceObject[] instances = [.. doc.Objects.GetObjectList(ObjectType.InstanceReference).OfType<InstanceObject>()];
            BoundingBox expected = new(instances.SelectMany(instance => instance.InstanceDefinition.GetObjects().SelectMany(member => {
                Brep solid = Assert.IsType<Brep>(member.Geometry);
                return solid.Vertices.Select(vertex => instance.InstanceXform * vertex.Location);
            })));

            Assert.NotNull(doc.Objects.FindId(existing));
            Assert.Equal(2, doc.InstanceDefinitions.ActiveCount);
            Assert.Equal(2 * placements, instances.Length);
            Assert.Equal(instances.Length, summary.ObjectCount);
            Assert.Equal(expected.IsValid, summary.Bounds.IsValid);
            Assert.All<(Point3d Expected, Point3d Actual)>(
                expected.IsValid ? [(expected.Min, summary.Bounds.Min), (expected.Max, summary.Bounds.Max)] : [],
                static corner => RhinoHost.PointsClose(corner.Expected, corner.Actual, 1e-9d));
            return unit;
        })));

    [Fact]
    public Task RepeatedFixtureAddsNewDefinitionsAndKeepsEarlierInstances()
        => RhinoHost.RunAsync(RhinoHost.Headless(doc => IO.lift(() => {
            SceneSpec spec = new(LayerCount: 4, CurveCount: 3, SurfaceCount: 1, BrepCount: 1,
                MeshResolution: 3, BlockDefinitionCount: 1, InstancesPerBlock: 1, ObjectsPerBlock: 2);
            CancellationToken cancellation = TestContext.Current.CancellationToken;
            Guid[] existing = [.. doc.Layers.Select(static layer => layer.Id)];
            SceneSummary first = DeterministicFixtures.PopulateScene(doc, spec, cancellation);
            int firstObjects = doc.Objects.GetObjectList(ObjectType.AnyObject).Count(static found => !found.IsInstanceDefinitionGeometry);
            InstanceObject before = Assert.Single(doc.Objects.GetObjectList(ObjectType.InstanceReference).OfType<InstanceObject>());
            Guid firstId = before.Id;
            Guid definitionId = before.InstanceDefinition.Id;
            Layer[] firstLayers = [.. doc.Layers.Where(layer => !existing.Contains(layer.Id)).OrderBy(static layer => layer.Index)];

            SceneSummary second = DeterministicFixtures.PopulateScene(doc, spec, cancellation);
            InstanceObject[] instances = [.. doc.Objects.GetObjectList(ObjectType.InstanceReference).OfType<InstanceObject>()];

            Assert.Equal(first.Bounds, second.Bounds);
            Assert.Equal(firstObjects, first.ObjectCount);
            Assert.Equal(first.ObjectCount, second.ObjectCount);
            Assert.Equal(existing.Length + 2 * spec.LayerCount, doc.Layers.ActiveCount);
            Assert.Collection(firstLayers,
                layer => Assert.Equal(Guid.Empty, layer.ParentLayerId),
                layer => Assert.Equal(firstLayers[0].Id, layer.ParentLayerId),
                layer => Assert.Equal(firstLayers[1].Id, layer.ParentLayerId),
                layer => Assert.Equal(Guid.Empty, layer.ParentLayerId));
            ILookup<int, RhinoObject> placedByLayer = doc.Objects.GetObjectList(ObjectType.AnyObject)
                .Where(static found => !found.IsInstanceDefinitionGeometry)
                .ToLookup(static found => found.Attributes.LayerIndex);
            Assert.Equal([2, 2, 2, 1], firstLayers.Select(layer => placedByLayer[layer.Index].Count()));
            Assert.Equal(firstLayers[2].Index, before.Attributes.LayerIndex);
            Assert.Equal(2, instances.Length);
            Assert.Equal(definitionId, Assert.IsType<InstanceObject>(doc.Objects.FindId(firstId)).InstanceDefinition.Id);
            Assert.Equal(2, instances.Select(static instance => instance.InstanceDefinition.Id).Distinct().Count());
            Assert.All(instances, instance => Assert.Equal(spec.ObjectsPerBlock, instance.InstanceDefinition.GetObjects().Length));
            return unit;
        })));

    [Fact]
    public Task PerturbedFixtureMeshStaysClosedAndReplaysTheSameVertices() {
        const int Boxes = 3;
        const double Amplitude = 0.25d;
        static IO<Seq<Mesh>> Sample(double perturbation, int seed = 57)
            => Scopes.Acquired(IO.lift(() => toSeq(DeterministicFixtures.CreateClosedMeshBoxes(
                Boxes, subdivisions: 3, perturbation: perturbation, seed: seed))));

        return RhinoHost.RunAsync(RhinoHost.Native(
            from baseline in Sample(0d)
            from first in Sample(Amplitude)
            from replay in Sample(Amplitude)
            from otherSeed in Sample(Amplitude, 91)
            from verified in IO.lift(() => {
                Assert.All(Seq(baseline, first, replay, otherSeed), static run => Assert.Equal(Boxes, run.Count));
                Assert.All(first, mesh => {
                    Assert.True(mesh.IsSolid);
                    Assert.All(Enumerable.Range(0, mesh.TopologyEdges.Count),
                        edge => Assert.Equal(2, mesh.TopologyEdges.GetConnectedFaces(edge).Length));
                });
                Assert.All(first.Zip(replay), pair =>
                    Assert.Equal(pair.First.Vertices.ToPoint3dArray(), pair.Second.Vertices.ToPoint3dArray()));
                Assert.All(first.Zip(otherSeed), pair =>
                    Assert.False(pair.First.Vertices.ToPoint3dArray().SequenceEqual(pair.Second.Vertices.ToPoint3dArray())));
                Assert.All(first.Zip(baseline), pair => {
                    Point3d[] original = pair.Second.Vertices.ToPoint3dArray();
                    Point3d[] perturbed = pair.First.Vertices.ToPoint3dArray();
                    Assert.Equal(pair.Second.Faces.Count, pair.First.Faces.Count);
                    Assert.Contains(perturbed, vertex => !original.Contains(vertex));
                    Assert.All(perturbed, vertex => Assert.Contains(original, source =>
                        double.Abs(vertex.X - source.X) <= Amplitude
                        && double.Abs(vertex.Y - source.Y) <= Amplitude
                        && double.Abs(vertex.Z - source.Z) <= Amplitude));
                });
            })
            select unit));
    }

    [Fact]
    public async Task EveryStandingObjectAndLiveBlockMemberCountsOnItsOwnLayerAndNothingDeletedDoes() {
        Seq<ObjectMode> modes = [ObjectMode.Normal, ObjectMode.Normal, ObjectMode.Normal, ObjectMode.Locked, ObjectMode.Locked, ObjectMode.Hidden];
        using Point mark = new(Point3d.Origin);
        (DocumentStatistics report, Guid bracing, Guid current) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
            from structure in Layers.Table.Put(doc, "Structure", [])
            from bracing in Layers.Table.Put(doc, "Structure::Bracing", [])
            from added in modes.MapM(mode => use(() => new ObjectAttributes { LayerIndex = bracing.Index, Mode = mode })
                .Map(attributes => doc.Objects.AddPoint(Point3d.Origin, attributes)))
            from removed in IO.lift(() => doc.Objects.AddPoint(Point3d.Origin))
            from deleted in Calls.Accepted(() => doc.Objects.Delete(removed, quiet: true))
            from live in Definitions.Add(doc, new DefinitionMetadata("Live"), Point3d.Origin, [new GeometryPair(mark, None)])
            from gone in Definitions.Add(doc, new DefinitionMetadata("Gone"), Point3d.Origin, [new GeometryPair(mark, None)])
            from dropped in Definitions.Remove(doc, gone, Prune.Delete)
            from reading in DocumentStatistics.Read(doc)
            select (reading, bracing.Id, doc.Layers.CurrentLayer.Id)));

        Assert.Equal((7, 3, 2, 1), (report.ObjectCount, report.Modes[ObjectMode.Normal], report.Modes[ObjectMode.Locked], report.Modes[ObjectMode.Hidden]));
        Assert.Equal(HashMap((bracing, 6), (current, 1)), report.LayerUsage);
    }
}
