using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Skia.Controls.Commands;
using Rasm.Skia.Tests.Rendering;
using Xunit;

namespace Rasm.Skia.Tests.Controls.Commands;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ToolbarTests(RasterFixture ui) {
    private static readonly Fault<SkiaReason> s_refusal = Fault.Of(SkiaReason.Missing, RasterFixture.Pane);

    public static TheoryData<Command<int>, int[]> RefusedCommands
        => new() {
            { new Command<int>.Change(static target => target is 0 ? target : s_refusal) { Name = "Export", Help = "Write a copy" }, [0, 1] },
            { new Command<int>.Run(static target => target is 0 ? Fin.Succ(unitIO) : s_refusal) { Name = "Export", Help = "Write a copy" }, [0, 1] },
        };

    [Theory]
    [MemberData(nameof(RefusedCommands), DisableDiscoveryEnumeration = true)]
    public void AToolbarButtonRefusedByAnyTargetSpeaksTheRefusalInPlaceOfItsHelpAndOffersNoAction(Command<int> command, int[] targets) {
        Toolbar<int> strip = new([command], new Snapshot<int>([.. targets], static (_, _) => unitIO));

        View button = Assert.Single(Assert.IsType<View.Overflowing>(strip.Build(ui.Context)).Views);
        Assert.Equal(Some(s_refusal.Message), button.Accessibility.Description);
        Assert.Empty(button.Behavior.Interaction.ToSeq());
    }
}
