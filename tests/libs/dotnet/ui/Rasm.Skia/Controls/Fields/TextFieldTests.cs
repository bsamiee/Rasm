using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Accessibility;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Hosting;
using Rasm.Skia.Input;
using Rasm.Skia.Interactions;
using Rasm.Skia.Sessions;
using Rasm.Skia.Styling;
using Rasm.Skia.Tests.Rendering;
using SkiaSharp;
using Xunit;
using static Rasm.Skia.Tests.Rendering.RasterFixture;
using static Rasm.Testing.DrawnViews;

namespace Rasm.Skia.Tests.Controls.Fields;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class TextFieldTests(RasterFixture ui) {
    internal sealed record Login(string Password);

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public void MaskedValuesStayOutOfFormAndTableSearchAndCannotBeDraggedOrSpoken(bool byRule) {
        const string Secret = "swordfish";
        Property<Login, string> password = Property.Of<Login, string>(static model => model.Password) with {
            Domain = _ => new Domain<string>.Text(new TextRules { Secret = byRule }),
        };
        Field<Login, string> field = new Field<Login, string>(password).Styled(control: byRule ? ControlKind.Text : ControlKind.Secret);
        Snapshot<Login> state = new([new Login(Secret)], static (_, _) => unitIO);
        Search filter = Search.Of(Secret);
        Form<Login> form = new(state, new Group<Login>(field)) { Filter = filter };
        CollectionView<Login> table = new(Bound.ReadOnly(Pane, nameof(Login), state.Targets), Item.Of, static _ => Pane) {
            Arrangement = new Arrangement.Table(), Columns = Seq(new Column<Login>(field)), Find = filter,
        };

        Assert.Empty(Flattened(form, ui.Context).OfType<TextField>());
        Assert.Empty(Assert.Single(Flattened(table, ui.Context).OfType<View.List>()).Keys);
        Assert.All([state, state with { Locked = [password.Key] }], held => {
            TextField entry = Assert.IsType<TextField>(Form.Control(field, held));
            Assert.True(entry.Behavior.Lift.IsNone);
            Assert.True(entry.Accessibility.Value.IsNone);
            View drawn = entry.Build(ui.Context);
            Assert.True(drawn.Behavior.Lift.IsNone);
            Assert.True(drawn.Style.Rules.Styles[StyleRole.Field].Face.Replacement.IsSome);
            Assert.DoesNotContain(ui.Open(entry, new SKSize(240f, 80f)).Accessibility[Pane].Flattened,
                static node => node.Properties.Label == Some(Secret) || node.Properties.Value.IsSome);
        });
    }

    [Theory]
    [InlineData(false, new[] { "cedar" })]
    [InlineData(true, new string[0])]
    public void TextNobodyCanEditIsStillSelectedAndCopiedUnlessItIsSecret(bool secret, string[] expected) {
        Bound<string> note = new(new Key.Named("note"), "Note", Some("cedar"), static _ => unitIO) { Domain = new Domain<string>.Text(new TextRules { Secret = secret }) };
        InputEvent.Perform Act(InputAction action) => new(action, new EventTarget.Focused());
        Mount selected = Dispatch(ui.Open(new TextField(note), new SKSize(240f, 80f)), (Act(InputAction.Next), 1, None), (Act(InputAction.SelectAll), 2, None));

        Seq<HostRequest> copied = selected.Receive(Pane, Act(InputAction.Copy), NodaTime.Duration.FromMilliseconds(3)).Dispatch.Lifted.Map(static lifted => lifted.Run());

        Assert.Equal(expected, copied.OfType<HostRequest.Copy>().Select(static copy => Assert.IsType<string>(copy.Transfer.Value)), StringComparer.Ordinal);
    }

    [Fact]
    public void ACollapsedSearchOpensWhereItIsPressedAndClosesOnceItIsLeftEmpty() {
        TextField search = new(new Bound<string>(new Key.Named("find"), "Find", Some(""), static _ => unitIO) { Settable = true }) { Kind = ControlKind.Search, Collapses = true };
        SKSize size = new(240f, 40f);
        float Width(Mount mount) => Assert.Single(mount.Advance(NodaTime.Duration.FromSeconds(1)).Next.Accessibility[Pane].Flattened,
            static node => node.Role == AccessibilityRole.TextBox).Frame.Width;
        Mount closed = ui.Open(search, size);
        SKPoint magnifier = new(6f, ui.Solved.Control / 2f);
        Mount opened = Dispatch(closed, (Pointer(EditPhase.Begin, magnifier), 10, None), (Pointer(EditPhase.Commit, magnifier), 20, None));

        Assert.True(Width(opened) > Width(closed) + size.Width / 2f);
        Assert.Equal(Width(closed), Width(Dispatch(opened, (new InputEvent.Pressed(ConsoleKey.Escape), 30, None))), 0.5f);
    }
}
