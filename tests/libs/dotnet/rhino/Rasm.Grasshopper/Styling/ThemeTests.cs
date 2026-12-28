using Eto.Drawing;
using Grasshopper2;
using Grasshopper2.Display;
using Grasshopper2.Eto.Drawing;
using Grasshopper2.Extensions;
using Grasshopper2.UI.Animation;
using Grasshopper2.UI.Icon;
using Grasshopper2.UI.Icon.Vector;
using Grasshopper2.UI.Skinning;
using Rasm.Grasshopper.PlugIns;
using Rasm.Grasshopper.Styling;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI.Styling;
using Wacton.Unicolour;
using Xunit;

namespace Rasm.Grasshopper.Tests.Styling;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ThemeTests {
    private const PropertyId Face = PropertyId.Lit | PropertyId.Shade | PropertyId.Apex;
    private const PropertyId Side = PropertyId.Lit | PropertyId.Shade | PropertyId.Slab;

    // --- [SKINS]

    [Fact]
    public Task TintChangesAnOrdinaryShadeWithoutRebindingStatusIconsTentativeColoursOrInheritedShades()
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
            Assert.True(tinted.Bb >= tinted.Rb);
            Assert.NotEqual(painted.Rb, tinted.Rb);
        }).OnMainThread);

    [Fact]
    public Task AColourBoundToAnIncompatiblePropertyReportsTheOffendingSkinToken()
        => RhinoHost.RunAsync(IO.lift(static () => {
            GrasshopperTheme theme = new("Invalid") { Layers = [static skin => skin.Set(PropertyId.Lit | PropertyId.Shape | PropertyId.Thickness, Colors.Blue)] };
            Fault<RhinoReason> refused = Expect.FailedReason(theme.Definition, RhinoReason.Invalid);
            Assert.Equal(theme.Name, refused.Subject);
            Assert.Contains("Lit.Shape.Thickness", Assert.Single(refused.Inner.ToSeq()).Message, StringComparison.Ordinal);
        }).OnMainThread);

    [Fact]
    public Task MergingWhatAThemeChangedRebuildsItsFrozenAndLaterColoursOnTheSameBasis()
        => RhinoHost.RunAsync(IO.lift(static () => {
            SkinDefinition basis = SkinDefinition.Default;
            SkinDefinition edited = basis.Duplicate();
            edited.Set(Face, Colors.Red);
            edited.Inherit(Side, Face);
            edited.Freeze(Side);
            edited.Set(Face, Colors.Blue);
            SkinDefinition replayed = basis.Duplicate();
            _ = replayed.Merge(basis, edited);
            Assert.Equal((Colors.Red, Colors.Blue), (replayed.Resolve(Side).ToEto(), replayed.Resolve(Face).ToEto()));
            Assert.Equal(edited.ToText(), replayed.ToText());
        }).OnMainThread);

    [Fact]
    public Task CopyingAModeRetargetsPropertyInheritanceAndModifierReferencesTogether()
        => RhinoHost.RunAsync(IO.lift(static () => {
            SkinDefinition skin = SkinDefinition.Default;
            skin.Inherit(Side, Face, new Modifier.Mix(ColourOperand.Reference(PropertyId.Lit | PropertyId.Canvas | PropertyId.Paper), 25));
            _ = skin.CopyMode(PropertyId.Lit, PropertyId.Dim, static id => id == Side);
            Binding copied = skin[PropertyId.Dim | PropertyId.Shade | PropertyId.Slab];
            Assert.Equal(PropertyId.Dim | PropertyId.Shade | PropertyId.Apex, copied.Source);
            Assert.Equal(PropertyId.Dim | PropertyId.Canvas | PropertyId.Paper, Assert.IsType<Modifier.Mix>(Assert.Single(copied.Modifiers)).Operand.Property);
        }).OnMainThread);

    [Fact]
    public Task ComposeChainsSkinEditsAcrossIntermediateDefinitionsAndCompilesModes()
        => RhinoHost.RunAsync(IO.lift(static () => {
            GrasshopperTheme composed = new GrasshopperTheme("Base") {
                Layers = [static skin => skin.Set(Face, Colors.Green)],
                Preview = Some<Func<Guises, Guises>>(static guises => guises.WithStandard(guises.Standard.WithColour(Colors.Red))),
            }.Compose(new("Overlay") {
                Layers = [static skin => skin.Set(Side, skin.Resolve(Face).ToEto())],
                Preview = Some<Func<Guises, Guises>>(static guises => guises.WithSelected(guises.Selected.WithColour(Colors.Blue))),
            });
            Shade shade = composed.Skins.ThrowIfFail().Lit.Shades[ShadeKind.Normal];
            Assert.Equal((Colors.Green, Colors.Green), (shade.Apex, shade.Slab));
            Guises preview = Assert.Single(composed.Preview.ToSeq())(Defaults.GrasshopperDefault);
            Assert.Equal((Colors.Red, Colors.Blue), (preview.Standard.Points.Colour, preview.Selected.Points.Colour));
        }).OnMainThread);

    [Fact]
    public Task ShadeStateResolvesEffectiveSelectionFocusAndHover()
        => RhinoHost.RunAsync(IO.lift(static () => {
            Skin skin = Skin.DefaultLit;
            (Shade normal, Shade selected) = (skin.Shades[ShadeKind.Normal], skin.Shades[ShadeKind.NormalSelected]);
            Shade focused = new ShadeState(Focused: true).Resolve(skin);
            Assert.Equal((normal.Apex, selected.Edge), (focused.Apex, focused.Edge));
            Assert.Equal(normal.Apex.MoveTo(selected.Apex, 0.5f), new ShadeState(Hovered: true).Resolve(skin).Apex);
        }).OnMainThread);

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public Task CanvasAppearanceCompositesDisabledShadeOverlayIntoGroundAndInk()
        => RhinoHost.RunAsync((
            from fonts in use(CanvasAppearance.Typography)
            from platform in HostTheme.Read(fonts)
            let luminance = fun((ShadeState state) => CanvasAppearance.Of(platform, Skin.DefaultDim, state).ColorScheme.Ground.RelativeLuminance)
            from observed in IO.lift(() => Assert.True(luminance(new ShadeState(Disabled: true)) > luminance(ShadeState.Normal)))
            select unit).Bracket().OnMainThread);

    // --- [ICONS]

    [Fact]
    public Task ComponentIconsSvgAndEmbeddedDistinguishMissingAndInvalidInputs()
        => RhinoHost.RunAsync(IO.lift(static () => {
            Assert.Equal(new Size(24, 24), Drawn.ThrowIfFail().Size);
            Assert.All(["", "<svg"], static text => Expect.FailedReason(ComponentIcons.Svg(text), RhinoReason.Invalid));
            _ = Expect.FailedReason(ComponentIcons.Embedded(typeof(ThemeTests).Assembly, "missing/icon.svg"), RhinoReason.Missing);
        }).OnMainThread);

    private static Fin<VectorIcon> Drawn => ComponentIcons.Svg("""<svg viewBox="0 0 24 24"><rect x="2" y="2" width="20" height="20" fill="gh:Input" /></svg>""");

    [Fact]
    public Task ComponentIconsTransitionHonoursMotionAndRejectsInvalidOrMissingStates()
        => RhinoHost.RunAsync((
            from animated in Settings.Animations.Preference.Held(value: true)
            let builder = new Builder(24, 24)
            from stated in IO.lift(() => builder.State("open"))
            let icon = new VectorIcon(builder)
            from invalid in icon.Transition("open", double.NaN).Try().Run().As()
            from missing in icon.Transition("absent", 0.5).Try().Run().As()
            from moved in icon.Transition("open", 0.25, motion: Motion.EaseOut)
            from observed in IO.lift(() => {
                _ = Expect.FailedReason(invalid, RhinoReason.Invalid);
                _ = Expect.FailedReason(missing, RhinoReason.Missing);
                Animated<double> shown = Assert.IsType<IconState>(icon.FindState("open")).ValueUx;
                Assert.Equal((0.25, Motion.EaseOut), (shown.Value1, shown.Motion));
            })
            select unit).Bracket().OnMainThread);

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public Task IconTreatmentComposesWithSkinIconFilterWithoutDiscardingIt()
        => RhinoHost.RunAsync((
            from skin in IO.lift(static () => Skin.DefaultLit.WithIcons(new IconsSkin(IconPalette.GrasshopperDefault, [new Modifier.Saturation(-100)])))
            from icon in IO.lift(Drawn)
            let size = new Size(32, 28)
            let treatment = new Func<IconContext, IconContext>(static drawing => drawing.WithFilter(static color => color.WithA(0.5f)))
            from rejected in icon.Raster(skin, size, Colors.White, padding: -1, treatment).Try().Run().As()
            from bitmap in use(icon.Raster(skin, size, Colors.White, treatment: treatment))
            from observed in IO.lift(() => {
                _ = Expect.FailedReason(rejected, RhinoReason.OutOfRange);
                Assert.Equal(size, bitmap.Size);
                using Graphics graphics = new(bitmap);
                IconContext drawing = skin.Drawing(Context.CreateFromBitmap(bitmap, graphics), new RectangleF(size), Colors.White);
                Color shown = drawing.Treated(treatment).ResolveSpecialColour(Colors.Red);
                Assert.InRange(float.Abs(shown.R - shown.G), 0f, 0.02f);
                Assert.InRange(float.Abs(shown.G - shown.B), 0f, 0.02f);
                Assert.InRange(shown.A, 0.49f, 0.51f);
                IconContext plain = drawing.WithFilter(null);
                Assert.Same(plain, ShadeState.Normal.Drawn(plain));
                Assert.Equal(plain.WithDisabledFilter().ResolveSpecialColour(Colors.Red), new ShadeState(Disabled: true).Drawn(plain).ResolveSpecialColour(Colors.Red));
            })
            select unit).Bracket().OnMainThread);
}
