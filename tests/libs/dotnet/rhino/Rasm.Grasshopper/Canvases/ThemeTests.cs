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
            PropertyId[] colours = [.. SkinProperties.All.Where(static id => SkinProperties.KindOf(id) is PropertyType.Colour)];
            PropertyId[] shades = [.. colours.Where(static id => SkinProperties.Family(id) == PropertyId.Shade && !SkinProperties.Variant(id).HasFlag(PropertyId.Tentative) && SkinProperties.Mode(id) == PropertyId.Lit).Take(2)];
            PropertyId message = colours.First(static id => SkinProperties.Family(id) == PropertyId.Messaging);
            PropertyId icon = colours.First(static id => SkinProperties.Family(id) == PropertyId.Icons);
            PropertyId tentative = colours.First(static id => SkinProperties.Family(id) == PropertyId.Shade && SkinProperties.Variant(id).HasFlag(PropertyId.Tentative));
            Color baseColour = Color.FromArgb(190, 95, 60, 127);
            Binding literal = Binding.Literal(SkinValue.From(baseColour));
            Assert.All(new[] { shades[0], message, icon, tentative }, id => skin.Bind(id, literal));
            skin.Bind(shades[1], Binding.Inherit(shades[0]));
            SkinRule.Tinted tint = new(new Unicolour(ColourSpace.Rgb, 0.5, 0.5, 0.5), new Unicolour(ColourSpace.Rgb, 0, 0, 1));
            Assert.All(new[] { shades[1], message, icon, tentative }, id => Assert.True(tint.Bound(id, skin).IsNone));
            Color changed = Assert.Single(tint.Bound(shades[0], skin).ToSeq()).Value.ToEto();
            Assert.Equal(baseColour.Ab, changed.Ab);
            Assert.True(changed.B >= changed.R);
            Assert.NotEqual(baseColour.Rb, changed.Rb);
        }).OnMainThread);

    [Fact]
    public Task AColourBoundToAnIncompatiblePropertyReportsTheOffendingSkinToken()
        => RhinoHost.RunAsync(IO.lift(static () => {
            PropertyId width = SkinProperties.All.First(static id => SkinProperties.KindOf(id) is not PropertyType.Colour);
            GrasshopperTheme theme = new("Invalid") {
                Skin = (id, _) => id == width ? Some(Binding.Literal(SkinValue.From(Colors.Blue))) : None,
            };
            Assert.Equal(SkinProperties.ToToken(width), Expect.FailedReason(theme.Definition, RhinoReason.Invalid).Subject);
        }).OnMainThread);
}
