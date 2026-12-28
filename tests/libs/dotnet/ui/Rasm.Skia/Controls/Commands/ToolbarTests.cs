using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Interactions;
using Rasm.Skia.Tests.Rendering;
using SkiaSharp;
using Xunit;
using static Rasm.Testing.DrawnViews;

namespace Rasm.Skia.Tests.Controls.Commands;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ToolbarTests(RasterFixture ui) {
    private static readonly Fault<SkiaReason> s_refusal = Fault.Of(SkiaReason.Missing, RasterFixture.Pane);

    public static TheoryData<Command<int>> RefusedCommands
        => new() {
            new Command<int>.Change(static target => target is 0 ? target : s_refusal) { Name = "Export", Help = "Write a copy" },
            new Command<int>.Run(static target => target is 0 ? Fin.Succ(unitIO) : s_refusal) { Name = "Export", Help = "Write a copy" },
        };

    private View Button(Command<int> command, params Seq<int> targets)
        => Assert.Single(Assert.IsType<View.Overflowing>(new Toolbar<int>([command], new Snapshot<int>(targets, static (_, _) => unitIO)).Build(ui.Context)).Views);

    [Theory]
    [MemberData(nameof(RefusedCommands), DisableDiscoveryEnumeration = true)]
    public void AButtonRefusedByAnyTargetSpeaksTheRefusalInPlaceOfItsHelpAndOffersNoAction(Command<int> command) {
        View button = Button(command, 0, 1);

        Assert.Equal(Some(s_refusal.Message), button.Accessibility.Description);
        Assert.Empty(button.Behavior.Interaction.ToSeq());
    }

    [Fact]
    public void AnOperationPreparesOneActionPerTargetAndRunsThemOnlyOnPress() {
        Atom<Seq<int>> prepared = Atom(Seq<int>());
        Atom<Seq<int>> ran = Atom(Seq<int>());
        View button = Button(new Command<int>.Run(target => {
            _ = prepared.Swap(prior => prior.Add(target));
            return Observe(ran)(target);
        }) { Name = "Export" }, 3, 5);

        Assert.Equal<int>([3, 5], prepared.Value);
        Assert.Empty(ran.Value);
        _ = Assert.IsType<Interaction.Press>(Assert.Single(button.Behavior.Interaction.ToSeq())).Run(SKRect.Empty).Run();
        Assert.Equal<int>([3, 5], ran.Value);
    }
}
