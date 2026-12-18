using CsCheck;
using Rasm.RhinoCommon.Documents.Contents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;
using Rhino.DocObjects;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests.Contents;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class StatisticsTests {
    [Theory]
    [InlineData(0)]
    [InlineData(2)]
    public Task FixtureBoundsCoverPlacedBlockMembersAndExcludeExistingObjects(int placements)
        => RhinoHost.RunAsync(RhinoHost.Headless(doc => IO.lift(() => {
            Guid existing = doc.Objects.AddPoint(new Point3d(10_000d, -20_000d, 30_000d));
            Assert.NotEqual(Guid.Empty, existing);
            SceneSpec spec = new(LayerCount: 0, CurveCount: 0, SurfaceCount: 0, BrepCount: 0,
                MeshResolution: 0, BlockDefinitionCount: 1, InstancesPerBlock: placements);
            SceneSummary summary = DeterministicFixtures.PopulateScene(doc, spec);
            InstanceObject[] instances = [.. doc.Objects.GetObjectList(ObjectType.InstanceReference).OfType<InstanceObject>()];
            BoundingBox expected = new(instances.SelectMany(instance => instance.InstanceDefinition.GetObjects().SelectMany(member => {
                Brep solid = Assert.IsType<Brep>(member.Geometry);
                return solid.Vertices.Select(vertex => instance.InstanceXform * vertex.Location);
            })));

            Assert.NotNull(doc.Objects.FindId(existing));
            Assert.Equal(placements, instances.Length);
            Assert.Equal(placements, summary.ObjectCount);
            Assert.Equal(expected.IsValid, summary.Bounds.IsValid);
            if (placements > 0) {
                const double Tolerance = 1e-9d;
                RhinoHost.PointsClose(expected.Min, summary.Bounds.Min, Tolerance);
                RhinoHost.PointsClose(expected.Max, summary.Bounds.Max, Tolerance);
            }
            return unit;
        })));

    [Fact]
    public Task InvalidFixtureCountLeavesDocumentTablesUntouched()
        => RhinoHost.RunAsync(RhinoHost.Headless(doc => IO.lift(() => {
            int layers = doc.Layers.Count;
            int definitions = doc.InstanceDefinitions.Count;
            SceneSpec spec = new(LayerCount: 1, CurveCount: 1, SurfaceCount: -1);

            Assert.Throws<ArgumentOutOfRangeException>(nameof(SceneSpec.SurfaceCount),
                () => DeterministicFixtures.PopulateScene(doc, spec));

            Assert.Equal(layers, doc.Layers.Count);
            Assert.Equal(definitions, doc.InstanceDefinitions.Count);
            Assert.Empty(doc.Objects.GetObjectList(ObjectType.AnyObject));
            return unit;
        })));

    [Fact]
    public Task RepeatedFixtureAddsNewDefinitionsAndKeepsEarlierInstances()
        => RhinoHost.RunAsync(RhinoHost.Headless(doc => IO.lift(() => {
            SceneSpec spec = new(LayerCount: 4, CurveCount: 0, SurfaceCount: 0, BrepCount: 0,
                MeshResolution: 0, BlockDefinitionCount: 1, InstancesPerBlock: 1, ObjectsPerBlock: 2);
            int layers = doc.Layers.ActiveCount;
            SceneSummary first = DeterministicFixtures.PopulateScene(doc, spec);
            InstanceObject before = Assert.Single(doc.Objects.GetObjectList(ObjectType.InstanceReference).OfType<InstanceObject>());
            Guid firstId = before.Id;
            Guid definitionId = before.InstanceDefinition.Id;

            SceneSummary second = DeterministicFixtures.PopulateScene(doc, spec);
            InstanceObject[] instances = [.. doc.Objects.GetObjectList(ObjectType.InstanceReference).OfType<InstanceObject>()];

            Assert.Equal(first.Bounds, second.Bounds);
            Assert.Equal(layers + 2 * spec.LayerCount, doc.Layers.ActiveCount);
            Assert.Equal(2, instances.Length);
            Assert.Equal(definitionId, Assert.IsType<InstanceObject>(doc.Objects.FindId(firstId)).InstanceDefinition.Id);
            Assert.Equal(2, instances.Select(static instance => instance.InstanceDefinition.Id).Distinct().Count());
            Assert.All(instances, instance => Assert.Equal(spec.ObjectsPerBlock, instance.InstanceDefinition.GetObjects().Length));
            return unit;
        })));

    [Fact]
    public Task PerturbedFixtureMeshStaysClosedAndReplaysTheSameVertices()
        => RhinoHost.RunAsync(RhinoHost.Native(IO.lift(static () => {
            using Mesh baseline = DeterministicFixtures.CreateClosedMeshBoxes(1, subdivisions: 3, perturbation: 0d)[0];
            using Mesh first = DeterministicFixtures.CreateClosedMeshBoxes(1, subdivisions: 3, perturbation: 0.25d)[0];
            using Mesh replay = DeterministicFixtures.CreateClosedMeshBoxes(1, subdivisions: 3, perturbation: 0.25d)[0];

            Assert.True(first.IsClosed);
            Assert.Equal(baseline.Faces.Count, first.Faces.Count);
            Assert.NotEqual(baseline.GetBoundingBox(false), first.GetBoundingBox(false));
            Assert.Equal(first.Vertices.ToPoint3dArray(), replay.Vertices.ToPoint3dArray());
            return unit;
        })));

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
