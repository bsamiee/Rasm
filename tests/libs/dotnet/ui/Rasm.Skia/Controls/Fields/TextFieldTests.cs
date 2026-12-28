using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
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
    public void MaskedValuesStayOutOfFormAndTableSearchAndCannotBeSeenDraggedOrSpoken(bool byRule) {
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
            View drawn = entry.Build(ui.Context);
            Assert.True(drawn.Behavior.Lift.IsNone);
            Assert.True(drawn.Style.Rules.Styles[StyleRole.Field].TextStyle.Replacement.IsSome);
            Assert.DoesNotContain(ui.Open(entry, new SKSize(240f, 80f)).Accessibility[Pane].Flattened,
                static node => node.Properties.Label == Some(Secret) || node.Properties.Value.IsSome);
        });
    }
}
