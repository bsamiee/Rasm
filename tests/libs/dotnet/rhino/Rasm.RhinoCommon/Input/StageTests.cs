using System.Globalization;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Input;
using Rhino;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Input;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class StageTests {
    private sealed record StepPrompt(int State, int Turn) : Prompt<StageStep<int, int>>(nameof(StepPrompt)) {
        public override IO<StageStep<int, int>> Ask(RhinoDoc doc)
            => Turn switch {
                0 when State is 0 && Accepts.Undo.IsNone => IO.pure<StageStep<int, int>>(new StageStep<int, int>.Next(1)),
                1 when State is 1 => IO.pure<StageStep<int, int>>(new StageStep<int, int>.Next(2)),
                2 when State is 2 => Assert.Single(Accepts.Refused.ToSeq())(Fault.Of(RhinoReason.Invalid, State)),
                3 when State is 2 => IO.pure<StageStep<int, int>>(new StageStep<int, int>.Next(1) { Undoable = false }),
                4 when State is 1 => Assert.Single(Accepts.Undo.ToSeq()),
                5 when State is 1 => Assert.Single(Accepts.Undo.ToSeq()),
                6 when Accepts.Undo.IsNone => IO.pure<StageStep<int, int>>(new StageStep<int, int>.Done(State)),
                _ => throw new InvalidOperationException(string.Create(CultureInfo.InvariantCulture, $"Unexpected state {State} at prompt {Turn}")),
            };
    }

    [Fact]
    public async Task RetryingAndEditingBackToAnEarlierValueNeitherAddsNorConsumesAnUndoStep() {
        Atom<int> turn = Atom(-1);
        Stages<int, int> stages = new(0, state => new StepPrompt(state, turn.Swap(static prior => prior + 1)));

        Assert.Equal(0, await RhinoHost.RunAsync(RhinoHost.Headless(stages.Ask)));
    }
}
