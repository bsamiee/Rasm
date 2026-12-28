using System.Collections.Generic;
using CsCheck;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.Testing;
using Rasm.Traversals;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Pure.Tests.Events;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class HostEventTests {
    [Fact]
    public Task InterleavedKeysDeliverOnlyTheFirstChangeOfEachRunInArrivalOrder()
        => Gen.Int[0, 3].Select(Gen.Int[0, 2]).Array[1, 48].SampleAsync(static async rows => {
            (int Key, int Mark, int Index)[] events = [.. rows.Select(static (row, index) => (Key: row.Item1, Mark: row.Item2, Index: index))];
            Atom<(int Key, int Mark, int Index)> input = Atom((-1, -1, -1));
            Atom<Seq<int>> delivered = Atom(Seq<int>());
            _ = (await Expect.RunSafeAsync(HostEvent.Of(input)
                .Distinct(static row => row.Key, static row => row.Mark)
                .Subscribe(row => delivered.Swap(prior => prior.Add(row.Index)))
                .Bind(_ => toSeq(events).MapM(row => input.SwapIO(_ => row))).Bracket())).ThrowIfFail();
            input.Swap(static _ => (-1, -1, -1));
            IEnumerable<(int Key, int Mark, int Index)> runs = events.GroupBy(static row => row.Key).SelectMany(static group =>
                group.Take(1).Concat(group.Zip(group.Skip(1)).Where(static pair => pair.First.Mark != pair.Second.Mark).Select(static pair => pair.Second)));
            Assert.Equal(runs.Select(static row => row.Index).Order(), delivered.Value.AsEnumerable());
        });
}
