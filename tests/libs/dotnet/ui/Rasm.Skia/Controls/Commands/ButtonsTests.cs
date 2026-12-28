using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Interactions;
using SkiaSharp;
using Xunit;
using static Rasm.Testing.DrawnViews;

namespace Rasm.Skia.Tests.Controls.Commands;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ButtonsTests {
    [Fact]
    public void AnOperationPreparesOneActionPerTargetAndRunsThemOnlyOnPress() {
        Atom<Seq<int>> ran = Atom(Seq<int>());
        Atom<Seq<int>> prepared = Atom(Seq<int>());
        Command<int>.Run operation = new(target => {
            _ = prepared.Swap(prior => prior.Add(target));
            return Observe(ran)(target);
        });
        View button = operation.Button(new Snapshot<int>([3, 5], static (_, _) => unitIO));

        Assert.Equal<int>([3, 5], prepared.Value);
        Assert.Empty(ran.Value);
        _ = Assert.IsType<Interaction.Press>(Assert.Single(button.Behavior.Interaction.ToSeq())).Run(SKRect.Empty).Run();
        Assert.Equal<int>([3, 5], ran.Value);
    }
}
