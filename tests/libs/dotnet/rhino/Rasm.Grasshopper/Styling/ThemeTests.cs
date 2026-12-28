using System.Numerics;
using Eto.Drawing;
using Grasshopper2.Display;
using Grasshopper2.Eto.Drawing;
using Grasshopper2.Extensions;
using Grasshopper2.UI.Icon;
using Grasshopper2.UI.Skinning;
using Rasm.Grasshopper.Styling;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Wacton.Unicolour;
using Xunit;

namespace Rasm.Grasshopper.Tests.Styling;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ThemeTests {
    private const PropertyId Face = PropertyId.Lit | PropertyId.Shade | PropertyId.Apex;
    private const PropertyId Side = PropertyId.Lit | PropertyId.Shade | PropertyId.Slab;
    private const PropertyId Paper = PropertyId.Lit | PropertyId.Canvas | PropertyId.Paper;
    private const string Square = """<svg viewBox="0 0 24 24"><rect x="2" y="2" width="20" height="20" fill="gh:Input" /></svg>""";

    // --- [SKINS]

    [Fact]
    public Task ATintLeavesStatusIconAndTentativeColorsAndInheritedShadesAsTheyWere()
        => RhinoHost.RunAsync(IO.lift(static () => {
            SkinDefinition skin = SkinDefinition.Default;
            Color painted = Color.FromArgb(190, 95, 60, 127);
            Seq<PropertyId> kept = [PropertyId.Lit | PropertyId.Messaging | PropertyId.Error, PropertyId.Lit | PropertyId.Icons | PropertyId.Input, Face | PropertyId.Tentative];
            Assert.All(kept.Add(Face), id => skin.Set(id, painted));
            skin.Inherit(Side, Face);
            _ = skin.Tint(new Unicolour(ColourSpace.Rgb, 0.5, 0.5, 0.5), new Unicolour(ColourSpace.Rgb, 0, 0, 1));
            Assert.All(kept, id => Assert.Equal(painted, skin[id].Value.ToEto()));
            Assert.Equal(Face, skin[Side].Source);
            Color tinted = skin[Face].Value.ToEto();
            Assert.Equal(painted.Ab, tinted.Ab);
            Assert.InRange(int.Abs(tinted.Rb - tinted.Bb), 0, 1);
        }).OnMainThread);

    [Fact]
    public Task AnEditTheSkinRefusesFailsTheThemeByItsNameAndKeepsTheOffendingProperty()
        => RhinoHost.RunAsync(IO.lift(static () => {
            const PropertyId Width = PropertyId.Lit | PropertyId.Shape | PropertyId.Thickness;
            GrasshopperTheme theme = new("Invalid") { Layers = [static skin => skin.Set(Width, Colors.Blue)] };
            Fault<RhinoReason> refused = Expect.FailedReason(theme.Definition, RhinoReason.Invalid);
            Assert.Equal(theme.Name, refused.Subject);
            Assert.Contains(SkinProperties.ToToken(Width), Assert.Single(refused.Inner.ToSeq()).Message, StringComparison.Ordinal);
        }).OnMainThread);

    [Fact]
    public Task MergingWhatAThemeChangedReversesAnInheritanceWithoutACycleAndLeavesOtherEdits()
        => RhinoHost.RunAsync(IO.lift(static () => {
            SkinDefinition basis = SkinDefinition.Default;
            basis.Set(Face, Colors.Red);
            basis.Inherit(Side, Face);
            SkinDefinition changed = basis.Duplicate();
            changed.Set(Side, Colors.Blue);
            changed.Inherit(Face, Side);
            SkinDefinition own = basis.Duplicate();
            own.Set(Paper, Colors.Green);
            _ = own.Merge(basis, changed);
            Assert.Equal((Side, Colors.Blue, Colors.Green), (own[Face].Source, own.Resolve(Face).ToEto(), own.Resolve(Paper).ToEto()));
        }).OnMainThread);

    [Fact]
    public Task CopyingAModeRetargetsPropertyInheritanceAndModifierReferencesTogether()
        => RhinoHost.RunAsync(IO.lift(static () => {
            SkinDefinition skin = SkinDefinition.Default;
            skin.Inherit(Side, Face, new Modifier.Mix(ColourOperand.Reference(Paper), 25));
            _ = skin.CopyMode(PropertyId.Lit, PropertyId.Dim, static id => id == Side);
            Binding copied = skin[PropertyId.Dim | PropertyId.Shade | PropertyId.Slab];
            Assert.Equal(PropertyId.Dim | PropertyId.Shade | PropertyId.Apex, copied.Source);
            Assert.Equal(PropertyId.Dim | PropertyId.Canvas | PropertyId.Paper, Assert.IsType<Modifier.Mix>(Assert.Single(copied.Modifiers)).Operand.Property);
        }).OnMainThread);

    [Fact]
    public Task AnOverlayBuildsOnTheSkinAndPreviewOfTheThemeBelow()
        => RhinoHost.RunAsync(IO.lift(static () => {
            GrasshopperTheme composed = new GrasshopperTheme("Base") {
                Layers = [static skin => skin.Set(Face, Colors.Green)],
                Preview = Some<Func<Guises, Guises>>(static guises => guises.WithStandard(guises.Standard.WithColour(Colors.Red))),
            }.Compose(new("Overlay") {
                Layers = [static skin => skin.Set(Side, skin.Resolve(Face).ToEto())],
                Preview = Some<Func<Guises, Guises>>(static guises => guises.WithSelected(guises.Standard)),
            });
            Shade shade = composed.Skins.ThrowIfFail().Lit.Shades[ShadeKind.Normal];
            Assert.Equal((Colors.Green, Colors.Green), (shade.Apex, shade.Slab));
            Assert.Equal(Some(Colors.Red), composed.Preview.Map(static style => style(Defaults.GrasshopperDefault).Selected.Points.Colour));
        }).OnMainThread);

    // --- [ICONS]

    [Fact]
    public Task AnIconTellsAMissingResourceFromAnUnreadableDrawing()
        => RhinoHost.RunAsync(IO.lift(static () => {
            Assert.Equal(new Size(24, 24), ComponentIcons.Svg(Square).ThrowIfFail().Size);
            Assert.All(["", "<svg"], static text => Expect.FailedReason(ComponentIcons.Svg(text), RhinoReason.Invalid));
            _ = Expect.FailedReason(ComponentIcons.Embedded(typeof(ThemeTests).Assembly, "missing/icon.svg"), RhinoReason.Missing);
        }).OnMainThread);

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public Task ATreatedIconKeepsTheSkinsOwnFilterUnderneath()
        => RhinoHost.RunAsync((
            from skin in IO.lift(static () => Skin.DefaultLit.WithIcons(new IconsSkin(IconPalette.GrasshopperDefault, [new Modifier.Saturation(-100)])))
            let size = new Size(32, 28)
            from bitmap in use(ComponentIcons.Svg(Square).ThrowIfFail().Raster(skin, size, Colors.White))
            from observed in IO.lift(() => {
                using Graphics graphics = new(bitmap);
                Color shown = skin.Drawing(Context.CreateFromBitmap(bitmap, graphics), new RectangleF(size), Colors.White)
                    .Treated(static drawing => drawing.WithFilter(static color => color.WithA(0.5f))).ResolveSpecialColour(Colors.Red);
                Expect.Close(new Vector4(shown.R, shown.R, shown.R, 0.5f), new Vector4(shown.R, shown.G, shown.B, shown.A), tolerance: 0.02);
            })
            select unit).Bracket().OnMainThread);
}
