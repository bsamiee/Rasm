using Rasm.Editing;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;
using Rasm.Skia.Controls.Collections;
using Rasm.Skia.Controls.Fields;
using Rasm.Skia.Controls.Forms;
using Rasm.Skia.Mounting;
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
        Field<Login, string> field = new Field<Login, string>(password).Styled(control: byRule ? ControlKind.Entry : ControlKind.Secret);
        Snapshot<Login> state = new([new Login(Secret)], static (_, _) => unitIO);
        Search filter = Search.Of(Secret);
        Form<Login> form = new(state, new Group<Login>(field)) { Layout = new SessionLayout(Pane), Filter = filter };
        Table<Login> table = new(new Content<Seq<Login>>.Ready(state.Targets), static _ => Pane, [new Column<Login>(field)]) { Find = filter };

        Assert.Empty(Flattened(form, ui.Context).OfType<TextField>());
        Assert.Empty(Assert.Single(Flattened(table, ui.Context).OfType<View.List>()).Keys);
        Assert.All([state, state with { Locked = [password.Key] }], held => {
            TextField entry = Assert.IsType<TextField>(Form.Control(field, held));
            Assert.True(entry.Behavior.Lift.IsNone);
            Assert.True(entry.Spoken.Value.IsNone);
            View drawn = entry.Drawn(ui.Context);
            Assert.True(drawn.Behavior.Lift.IsNone);
            Assert.True(drawn.Style.Rules.Styles[StyleRole.Field].Face.Replacement.IsSome);
            Assert.DoesNotContain(ui.Open(entry, new SKSize(240f, 80f)).Spoken[Pane].Flattened,
                static node => node.Spoken.Label == Some(Secret) || node.Spoken.Value.IsSome);
        });
    }
}
