using System.Collections.Generic;
using CsCheck;
using Rasm.RhinoCommon.Render.Engines;
using Rhino.Render;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Render;

public sealed class SceneBatchTests {
    [Fact]
    public void ClearingTheBackgroundSurvivesRegroupingPendingUpdatesWithoutClearingReflections()
        => Gen.Guid.Select(Gen.Guid).Sample(static (background, reflection) => {
            RenderSettings.EnvironmentUsage sky = RenderSettings.EnvironmentUsage.Background;
            RenderSettings.EnvironmentUsage mirror = RenderSettings.EnvironmentUsage.Reflection;
            SceneBatch assigned = new() { Environments = HashMap((sky, Some(background)), (mirror, Some(reflection))) };
            SceneBatch cleared = new() { Environments = HashMap((sky, Option<Guid>.None)) };
            SceneBatch relit = new() { Environments = HashMap((mirror, Some(background))) };
            var expected = HashMap((sky, Option<Guid>.None), (mirror, Some(background)));

            Assert.Equal(expected, assigned.Combine(cleared).Combine(relit).Environments);
            Assert.Equal(expected, assigned.Combine(cleared.Combine(relit)).Environments);
        });

    [Fact]
    public void CombiningPendingBatchesAppliesTheLastMaterialForEachObjectInArrivalOrder()
        => Gen.Const(static () => (Atom(SceneBatch.Unchanged), Atom(ImmutableDictionary<uint, uint>.Empty)))
            .SampleModelBased(
                Gen.UInt[0, 5].Select(Gen.UInt[0, 31], static (id, material) => (Object: id, Material: material)).Array[1, 8]
                    .Operation<Atom<SceneBatch>, Atom<ImmutableDictionary<uint, uint>>>(
                        static (actual, batch) => actual.Swap(held => held.Combine(new SceneBatch {
                            Materials = HashMap<uint, uint>().AddOrUpdateRange(batch),
                        })),
                        static (model, batch) => model.Swap(held => held.SetItems(batch.Select(static row => KeyValuePair.Create(row.Object, row.Material))))),
                equal: static (actual, model) => actual.Value.Materials.Count == model.Value.Count
                    && model.Value.All(row => actual.Value.Materials.Find(row.Key) == Some(row.Value)));
}
