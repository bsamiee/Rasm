using Eto.Drawing;
using Grasshopper2.UI.Skinning;
using Rasm.Grasshopper.Styling;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Wacton.Unicolour;
using Xunit;

namespace Rasm.Grasshopper.Tests.Canvases;

[Collection(typeof(Grasshopper2PlugIn))]
public sealed class ThemeTests {
    [Fact]
    public Task TintChangesAnOrdinaryShadeWithoutRebindingStatusIconsTentativeColoursOrInheritedShades()
        => RhinoHost.RunAsync(IO.lift(static () => {
            SkinDefinition skin = SkinDefinition.Default;
            const PropertyId Face = PropertyId.Lit | PropertyId.Shade | PropertyId.Apex;
            const PropertyId Side = PropertyId.Lit | PropertyId.Shade | PropertyId.Slab;
            const PropertyId Message = PropertyId.Lit | PropertyId.Messaging | PropertyId.Error;
            const PropertyId InputIcon = PropertyId.Lit | PropertyId.Icons | PropertyId.Input;
            const PropertyId Tentative = Face | PropertyId.Tentative;
            Color baseColour = Color.FromArgb(190, 95, 60, 127);
            Assert.All([Face, Message, InputIcon, Tentative], id => skin.Set(id, baseColour));
            skin.Inherit(Side, Face);
            TintedSkin tint = new(new Unicolour(ColourSpace.Rgb, 0.5, 0.5, 0.5), new Unicolour(ColourSpace.Rgb, 0, 0, 1));
            Seq<SkinEdit> edits = tint.Apply(skin);
            Assert.All([Side, Message, InputIcon, Tentative], id => Assert.DoesNotContain(edits, edit => edit.Property == id));
            Color changed = Assert.Single(edits.OfType<SkinEdit.Set>(), edit => edit.Property == Face).Binding.Value.ToEto();
            Assert.Equal(baseColour.Ab, changed.Ab);
            Assert.True(changed.B >= changed.R);
            Assert.NotEqual(baseColour.Rb, changed.Rb);
        }).OnMainThread);

    [Fact]
    public Task AColourBoundToAnIncompatiblePropertyReportsTheOffendingSkinToken()
        => RhinoHost.RunAsync(IO.lift(static () => {
            const PropertyId Width = PropertyId.Lit | PropertyId.Shape | PropertyId.Thickness;
            GrasshopperTheme theme = new("Invalid") {
                Skin = static _ => [new SkinEdit.Set(Width, Binding.Literal(SkinValue.From(Colors.Blue)))],
            };
            Assert.Equal("Lit.Shape.Thickness", Expect.FailedReason(theme.Definition, RhinoReason.Invalid).Subject);
        }).OnMainThread);
}
