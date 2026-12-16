using System.Collections.Generic;
using CsCheck;
using Rasm.RhinoCommon.Render.Engines;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Render;

public sealed class SceneBatchTests {
    [Fact]
    public void CombiningPendingBatchesAppliesTheLastMaterialForEachObjectInArrivalOrder()
        => Gen.Const(static () => (Atom(SceneBatch.Unchanged), Atom(ImmutableDictionary<uint, uint>.Empty)))
            .SampleModelBased(
                Gen.Int[0, 5].Select(Gen.Int[0, 31]).Array[1, 8]
                    .Select(static rows => rows.Select(static pair => (Object: (uint)pair.Item1, Material: (uint)pair.Item2)).ToArray())
                    .Operation<Atom<SceneBatch>, Atom<ImmutableDictionary<uint, uint>>>(
                        static (actual, batch) => actual.Swap(held => held.Combine(new SceneBatch {
                            Materials = HashMap<uint, uint>().AddOrUpdateRange(batch),
                        })),
                        static (model, batch) => model.Swap(held => held.SetItems(batch.Select(static row => KeyValuePair.Create(row.Object, row.Material))))),
                equal: static (actual, model) => actual.Value.Materials.Count == model.Value.Count
                    && model.Value.All(row => actual.Value.Materials.Find(row.Key) == Some(row.Value)));
}
