using System.Globalization;
using Rasm.RhinoCommon.PlugIns.Input;
using Rhino;
using Rhino.Input;
using Rhino.Input.Custom;
using Xunit;

namespace Rasm.RhinoCommon.Tests.PlugIns.Input;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class StageTests {
    private sealed record StepRequest(int State, int Turn) : Request<Next<int, int>> {
        public override IO<T> Ask<T>(RhinoDoc doc, Prompt<T> prompt, Func<Next<int, int>, IO<T>> answered)
            => Turn switch {
                0 when State is 0 && !prompt.Accepts(GetResult.Undo) => answered(Next.Loop<int, int>(1)),
                1 when State is 1 => answered(Next.Loop<int, int>(2)),
                2 when State is 2 => answered(Next.Loop<int, int>(1)),
                3 or 4 when State is 1 => use(static () => new GetOption())
                    .Bind(getter => Assert.Single(prompt.Routes.Rows.Filter(static row => row.Result is GetResult.Undo))
                        .Open(getter, doc, new System.Collections.Generic.HashSet<string>(StringComparer.CurrentCultureIgnoreCase)))
                    .Bind(static undo => undo.Then).Bracket(),
                5 when !prompt.Accepts(GetResult.Undo) => answered(Next.Done<int, int>(State)),
                _ => throw new InvalidOperationException(string.Create(CultureInfo.InvariantCulture, $"Unexpected state {State} at prompt {Turn}")),
            };
    }

    [Fact]
    public async Task EditingBackToAnEarlierValueNeitherAddsNorConsumesAnUndoStep() {
        Atom<int> turn = Atom(-1);
        Stages<int, int> stages = new(0, state => Prompt.Of(nameof(StepRequest), new StepRequest(state, turn.Swap(static prior => prior + 1)))) {
            Undoable = Some<Func<int, int, bool>>(static (from, to) => to > from),
        };

        Assert.Equal(0, await RhinoHost.RunAsync(RhinoHost.Headless(stages.Ask)));
    }
}
