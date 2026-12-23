using System.Text.Json;
using System.Text.Json.Serialization;
using System.Text.Json.Serialization.Metadata;
using CsCheck;
using Xunit;
using Rasm.Storage.Documents;
using Rasm.Storage.Serialization;

namespace Rasm.Storage.Tests.Documents;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class MergeTests {
    private sealed record Line(int Id, [property: JsonPropertyName("cost/ea~")] int Price);
    private sealed record Order(Line[] Lines);

    private static readonly JsonTypeInfo<Order> s_info = StoreCodec.JsonOptions(new DefaultJsonTypeInfoResolver()).GetTypeInfo<Order>();
    private static readonly KeyRule<Order> s_lines = KeyRule.Of<Order, Line, int>(static order => order.Lines, static line => line.Id);

    [Fact]
    public void RemovingOneLineAndReplacingItsNeighborNeverResurrectsAnEarlierDeletion()
        => Gen.Const(static () => (Atom(new Order([])), Atom(ImmutableDictionary<int, int>.Empty)))
            .SampleModelBased(
                Gen.Int[0, 3].Select(Gen.Int).Operation<Atom<Order>, Atom<ImmutableDictionary<int, int>>>(
                    static (actual, edit) => actual.Swap(ancestor => {
                        (int remove, int price) = edit;
                        Line replacement = new(remove ^ 1, price);
                        Order local = new([.. ancestor.Lines.Where(row => row.Id != remove)]);
                        Order remote = new([replacement, .. ancestor.Lines.Where(row => row.Id != replacement.Id)]);
                        MergeOutcome<Order> outcome = Document.Merge(ancestor, local, remote, s_info, [s_lines]).ThrowIfFail();
                        return Assert.IsType<MergeOutcome<Order>.Merged>(outcome).Value;
                    }),
                    static (model, edit) => model.Swap(lines => lines.Remove(edit.Item1).SetItem(edit.Item1 ^ 1, edit.Item2))),
                equal: static (actual, model) => actual.Value.Lines.OrderBy(static row => row.Id)
                    .SequenceEqual(model.Value.OrderBy(static pair => pair.Key).Select(static pair => new Line(pair.Key, pair.Value))));

    [Fact]
    public void AReorderAndAnIndependentEditFollowTheSameIdentityRegardlessOfWhichSideMoved()
        => Gen.Int.Array[2, 24].Select(Gen.Bool).Sample(static (prices, swapped) => {
            Order ancestor = new([.. prices.Select(static (price, id) => new Line(id, price))]);
            Order moved = new([.. ancestor.Lines.Reverse()]);
            Order edited = new([ancestor.Lines[0] with { Price = ~prices[0] }, .. ancestor.Lines.Skip(1)]);
            MergeOutcome<Order> result = Document.Merge(ancestor, swapped ? edited : moved, swapped ? moved : edited, s_info, [s_lines]).ThrowIfFail();
            Assert.Equal(edited.Lines.Reverse(), Assert.IsType<MergeOutcome<Order>.Merged>(result).Value.Lines);
        });

    [Fact]
    public void ADeletionConflictsWithAnEditWhileUnrelatedAdditionsSurviveInTheDraft() {
        Order original = new([new(1, 8), new(2, 9)]);
        Order local = new([new(2, 9)]);
        Order remote = new([new(1, 11), new(2, 9), new(3, 10)]);
        MergeOutcome<Order>.Conflicted conflict = Assert.IsType<MergeOutcome<Order>.Conflicted>(
            Document.Merge(original, local, remote, s_info, [s_lines]).ThrowIfFail());

        Assert.Equal(new[] { new Line(2, 9), new Line(3, 10) }, conflict.Draft.Lines);
        (string Pointer, Option<string> Base, Option<string> Local, Option<string> Remote) difference = Assert.Single(conflict.Conflicts);
        Assert.Equal($"/{nameof(Order.Lines)}/1", difference.Pointer);
        Assert.Equal(None, difference.Local);
        Assert.Equal(original.Lines[0], JsonSerializer.Deserialize<Line>(Assert.Single(difference.Base.ToSeq())));
        Assert.Equal(remote.Lines[0], JsonSerializer.Deserialize<Line>(Assert.Single(difference.Remote.ToSeq())));
    }

    [Fact]
    public void DivergentEditsKeepTheLocalDraftAndIdentifyEverySideAtTheEscapedKeyedPointer() {
        MergeOutcome<Order> result = Document.Merge(new Order([new(7, 10)]), new Order([new(7, 13)]), new Order([new(7, 8)]), s_info, [s_lines]).ThrowIfFail();
        MergeOutcome<Order>.Conflicted conflict = Assert.IsType<MergeOutcome<Order>.Conflicted>(result);
        Assert.Equal(new Line(7, 13), Assert.Single(conflict.Draft.Lines));
        Assert.Equal(($"/{nameof(Order.Lines)}/7/cost~1ea~0", Some("10"), Some("13"), Some("8")), Assert.Single(conflict.Conflicts));
    }
}
