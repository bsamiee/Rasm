using System.Collections.Concurrent;
using CsCheck;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino;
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
    public Task InvalidFixtureCountLeavesDocumentTablesUntouched()
        => RhinoHost.RunAsync(RhinoHost.Headless(doc => IO.lift(() => {
            int layers = doc.Layers.Count;
            int definitions = doc.InstanceDefinitions.Count;
            SceneSpec spec = new(LayerCount: 1, CurveCount: 1, SurfaceCount: -1);
            CancellationToken cancellation = TestContext.Current.CancellationToken;

            Assert.Throws<ArgumentOutOfRangeException>(nameof(SceneSpec.SurfaceCount),
                () => DeterministicFixtures.PopulateScene(doc, spec, cancellation));
            Assert.Throws<ArgumentOutOfRangeException>(nameof(SceneSpec.ObjectsPerBlock),
                () => DeterministicFixtures.PopulateScene(doc, spec with { SurfaceCount = 0, ObjectsPerBlock = 0 }, cancellation));
            Assert.Throws<OverflowException>(() => DeterministicFixtures.PopulateScene(doc,
                spec with {
                    SurfaceCount = 0,
                    CurveCount = int.MaxValue - 1,
                    BrepCount = 0,
                    MeshResolution = 0,
                    BlockDefinitionCount = 1,
                    InstancesPerBlock = 1,
                    ObjectsPerBlock = 1
                }, cancellation));

            Assert.Equal(layers, doc.Layers.Count);
            Assert.Equal(definitions, doc.InstanceDefinitions.Count);
            Assert.Empty(doc.Objects.GetObjectList(ObjectType.AnyObject));
            return unit;
        })));

    [Fact]
    public Task EmptyFixtureCanOmitBlockMembersWhenThereAreNoDefinitions()
        => RhinoHost.RunAsync(RhinoHost.Headless(doc => IO.lift(() => {
            SceneSummary summary = DeterministicFixtures.PopulateScene(doc, new SceneSpec(LayerCount: 0, CurveCount: 0, SurfaceCount: 0,
                BrepCount: 0, MeshResolution: 0, BlockDefinitionCount: 0, InstancesPerBlock: 0, ObjectsPerBlock: 0), TestContext.Current.CancellationToken);

            Assert.Equal(0, summary.ObjectCount);
            Assert.False(summary.Bounds.IsValid);
            Assert.Empty(doc.Objects.GetObjectList(ObjectType.AnyObject));
            return unit;
        })));

    [Fact]
    public Task CancellationAfterPlacingAnInstanceRemovesOnlyFixtureObjectsDefinitionsAndLayers()
        => RhinoHost.RunAsync(RhinoHost.Headless(doc => IO.lift(() => {
            Guid existing = doc.Objects.AddPoint(new Point3d(5d, -12d, 13d));
            Assert.NotEqual(Guid.Empty, existing);
            int layers = doc.Layers.ActiveCount;
            int definitions = doc.InstanceDefinitions.ActiveCount;
            uint serial = doc.RuntimeSerialNumber;
            ConcurrentQueue<Guid> placements = new();
            using CancellationTokenSource cancellation = new();
            using EventWatcher watcher = new(includeHeadlessDocuments: true);
            watcher.AddRhinoObject += (_, args) => _ = Optional(args.TheObject as InstanceObject)
                .Filter(instance => instance.Document?.RuntimeSerialNumber == serial)
                .Iter(instance => {
                    placements.Enqueue(instance.Id);
                    cancellation.Cancel();
                });

            OperationCanceledException stopped = Assert.Throws<OperationCanceledException>(() => DeterministicFixtures.PopulateScene(doc,
                new SceneSpec(LayerCount: 3, CurveCount: 2, SurfaceCount: 0, BrepCount: 0, MeshResolution: 0,
                    BlockDefinitionCount: 1, InstancesPerBlock: 2, ObjectsPerBlock: 2), cancellation.Token));

            Assert.Equal(cancellation.Token, stopped.CancellationToken);
            Assert.Single(placements);
            Assert.Equal(layers, doc.Layers.ActiveCount);
            Assert.Equal(definitions, doc.InstanceDefinitions.ActiveCount);
            Assert.Equal(existing, Assert.Single(doc.Objects.GetObjectList(ObjectType.AnyObject)).Id);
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
        static IO<Seq<Mesh>> Sample(double perturbation, uint seed = 57u)
            => Scopes.Acquired(IO.lift(() => toSeq(DeterministicFixtures.CreateClosedMeshBoxes(
                Boxes, subdivisions: 3, perturbation: perturbation, seed: seed))));

        return RhinoHost.RunAsync(RhinoHost.Native(
            from baseline in Sample(0d)
            from first in Sample(Amplitude)
            from replay in Sample(Amplitude)
            from otherSeed in Sample(Amplitude, 91u)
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
    public void BoundingBoxFixtureRejectsCollapsedOrOverflowingCoordinates() {
        Assert.Throws<ArgumentOutOfRangeException>("spread",
            static () => DeterministicFixtures.CreateBoundingBoxes(1, spread: 1e100d, minSize: 1d, maxSize: 1d));
        Assert.Throws<ArgumentOutOfRangeException>("spread",
            static () => DeterministicFixtures.CreateBoundingBoxes(1, spread: double.MaxValue, minSize: double.MaxValue, maxSize: double.MaxValue));
    }

    [Theory]
    [InlineData(0d, 0d, "extent")]
    [InlineData(double.Epsilon, 0d, "extent")]
    [InlineData(double.MaxValue, 0d, "extent")]
    [InlineData(10d, double.MaxValue, "perturbation")]
    public void GridFixtureRejectsUnrepresentableCoordinatesBeforeCallingRhino(double extent, double perturbation, string parameter)
        => Assert.Throws<ArgumentOutOfRangeException>(parameter, () => DeterministicFixtures.CreateGridMesh(3, 2, extent, perturbation));

    [Fact]
    public Task HiddenAndLockedObjectsCountOnTheirOwnLayerWhileDeletedObjectsAndEmptyAncestorsDoNot()
        => Gen.Int[1, 8].Select(Gen.Int[1, 8], Gen.Int[1, 8]).SampleAsync(static async (shown, locked, hidden) => {
            ObjectMode[] modes = [.. Enumerable.Repeat(ObjectMode.Normal, shown), .. Enumerable.Repeat(ObjectMode.Locked, locked), .. Enumerable.Repeat(ObjectMode.Hidden, hidden)];
            (DocumentStatistics report, Guid parent, Guid child) = await RhinoHost.RunAsync(RhinoHost.Headless(doc =>
                from root in use(static () => new Layer { Name = "Structure" })
                let rootId = doc.Layers[doc.Layers.Add(root)].Id
                from leaf in use(() => new Layer { Name = "Bracing", ParentLayerId = rootId })
                let index = doc.Layers.Add(leaf)
                from obsolete in use(() => new ObjectAttributes { LayerIndex = index })
                let removed = doc.Objects.AddPoint(Point3d.Origin, obsolete)
                from deleted in Calls.Accepted(() => doc.Objects.Delete(removed, quiet: true))
                from added in toSeq(modes).Map((mode, at) => (Mode: mode, At: at)).MapM(row =>
                    from attributes in use(() => new ObjectAttributes { LayerIndex = index, Mode = row.Mode })
                    select doc.Objects.AddPoint(new Point3d(row.At + 1, 0, 0), attributes))
                from reading in DocumentStatistics.Read(doc)
                select (reading, rootId, doc.Layers[index].Id)));

            Assert.Equal(modes.Length, report.ObjectCount);
            Assert.All(modes.GroupBy(static mode => mode), group => Assert.Equal(group.Count(), report.Modes[group.Key]));
            Assert.False(report.LayerUsage.ContainsKey(parent));
            Assert.Equal(modes.Length, report.LayerUsage[child]);
        });
}
