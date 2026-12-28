using System.Globalization;
using Rasm.RhinoCommon.Input;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Input;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class StageTests {
    private sealed record StepRequest(int State, int Turn) : Request<StageStep<int, int>> {
        public override IO<T> Ask<T>(RhinoDoc doc, Prompt<T> prompt, Func<StageStep<int, int>, IO<T>> answered)
            => Turn switch {
                0 when State is 0 && prompt.Accepts.Undo.IsNone => answered(new StageStep<int, int>.Next(1)),
                1 when State is 1 => answered(new StageStep<int, int>.Next(2)),
                2 when State is 2 => answered(new StageStep<int, int>.Next(1) { Undoable = false }),
                3 or 4 when State is 1 => Assert.Single(prompt.Accepts.Undo.ToSeq()),
                5 when prompt.Accepts.Undo.IsNone => answered(new StageStep<int, int>.Done(State)),
                _ => throw new InvalidOperationException(string.Create(CultureInfo.InvariantCulture, $"Unexpected state {State} at prompt {Turn}")),
            };
    }

    [Fact]
    public async Task EditingBackToAnEarlierValueNeitherAddsNorConsumesAnUndoStep() {
        Atom<int> turn = Atom(-1);
        Stages<int, int> stages = new(0, state => Prompt.Of(nameof(StepRequest), new StepRequest(state, turn.Swap(static prior => prior + 1))));

        Assert.Equal(0, await RhinoHost.RunAsync(RhinoHost.Headless(stages.Ask)));
    }
}
