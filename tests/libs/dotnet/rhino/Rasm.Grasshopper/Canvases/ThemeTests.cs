using System.Globalization;
using Eto.Drawing;
using Grasshopper2;
using Grasshopper2.Display;
using Grasshopper2.Eto.Drawing;
using Grasshopper2.Extensions;
using Grasshopper2.UI.Animation;
using Grasshopper2.UI.Icon;
using Grasshopper2.UI.Skinning;
using Rasm.Grasshopper.Styling;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Skia.Editing.Quantities;
using Rasm.Skia.Hosting;
using Rasm.Skia.Typography;
using Wacton.Unicolour;
using Xunit;

namespace Rasm.Grasshopper.Tests.Canvases;

// --- [TESTS] ---------------------------------------------------------------------------

[Collection(typeof(Grasshopper2PlugIn))]
public sealed class ThemeTests {

    // --- [SKINS]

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
            Assert.True(changed.Bb >= changed.Rb);
            Assert.NotEqual(baseColour.Rb, changed.Rb);
        }).OnMainThread);

    [Fact]
    public Task AColourBoundToAnIncompatiblePropertyReportsTheOffendingSkinToken()
        => RhinoHost.RunAsync(IO.lift(static () => {
            const PropertyId Width = PropertyId.Lit | PropertyId.Shape | PropertyId.Thickness;
            GrasshopperTheme theme = new("Invalid") {
                Layers = [static _ => [new SkinEdit.Set(Width, Binding.Literal(SkinValue.From(Colors.Blue)))]],
            };
            Assert.Equal("Lit.Shape.Thickness", Expect.FailedReason(theme.Definition, RhinoReason.Invalid).Subject);
        }).OnMainThread);

    [Fact]
    public Task FreezeSnapshotsInheritedValuesBeforeLaterSourceEditsAndDiffRoundTripsDefinitions()
        => RhinoHost.RunAsync((
            from basis in IO.lift(static () => SkinDefinition.Default)
            let face = PropertyId.Lit | PropertyId.Shade | PropertyId.Apex
            let side = PropertyId.Lit | PropertyId.Shade | PropertyId.Slab
            from edited in IO.lift(() => SkinEdit.Apply(basis, [
                SkinEdit.Colour(face, Colors.Red),
                SkinEdit.Inherit(side, face),
                new SkinEdit.Freeze(side),
                SkinEdit.Colour(face, Colors.Blue),
            ]))
            from frozen in IO.lift(() => {
                Assert.False(edited[side].IsInherited);
                Assert.Equal(Colors.Red, edited.Resolve(side).ToEto());
                Assert.Equal(Colors.Blue, edited.Resolve(face).ToEto());
            })
            from replayed in IO.lift(() => SkinEdit.Apply(basis, SkinEdit.Diff(basis, edited)))
            from observed in IO.lift(() => Assert.Equal(edited.ToText(), replayed.ToText()))
            select unit).OnMainThread);

    [Fact]
    public Task InModeRetargetsPropertyInheritanceAndModifierReferencesTogether()
        => RhinoHost.RunAsync(IO.lift(static () => {
            const PropertyId LitFace = PropertyId.Lit | PropertyId.Shade | PropertyId.Apex;
            const PropertyId LitSide = PropertyId.Lit | PropertyId.Shade | PropertyId.Slab;
            const PropertyId LitPaper = PropertyId.Lit | PropertyId.Canvas | PropertyId.Paper;
            SkinEdit moved = SkinEdit.Inherit(LitSide, LitFace, new Modifier.Mix(ColourOperand.Reference(LitPaper), 25)).InMode(PropertyId.Dim);
            SkinEdit.Set set = Assert.IsType<SkinEdit.Set>(moved);
            Assert.Equal(PropertyId.Dim | PropertyId.Shade | PropertyId.Slab, set.Property);
            Assert.Equal(PropertyId.Dim | PropertyId.Shade | PropertyId.Apex, set.Binding.Source);
            Modifier.Mix mix = Assert.IsType<Modifier.Mix>(Assert.Single(set.Binding.Modifiers));
            Assert.Equal(PropertyId.Dim | PropertyId.Canvas | PropertyId.Paper, mix.Operand.Property);
        }).OnMainThread);

    [Fact]
    public Task ComposeChainsSkinEditsAcrossIntermediateDefinitionsAndCompilesModes()
        => RhinoHost.RunAsync((
            from composed in IO.lift(static () => {
                const PropertyId Face = PropertyId.Lit | PropertyId.Shade | PropertyId.Apex;
                const PropertyId Side = PropertyId.Lit | PropertyId.Shade | PropertyId.Slab;
                GrasshopperTheme first = new("Base") {
                    Layers = [static _ => [SkinEdit.Colour(Face, Colors.Green)]],
                    Preview = Some<Func<Guises, Guises>>(static guises => guises.WithStandard(guises.Standard.WithColour(Colors.Red))),
                };
                GrasshopperTheme second = new("Overlay") {
                    Layers = [static basis => [SkinEdit.Colour(Side, basis.Resolve(Face).ToEto())]],
                    Preview = Some<Func<Guises, Guises>>(static guises => guises.WithSelected(guises.Selected.WithColour(Colors.Blue))),
                };
                return first.Compose(second);
            })
            from lit in IO.lift(() => composed.Compile(PropertyId.Lit))
            from observed in IO.lift(() => {
                Assert.Equal(Colors.Green, lit.Shades[ShadeKind.Normal].Apex);
                Assert.Equal(Colors.Green, lit.Shades[ShadeKind.Normal].Slab);
                _ = Expect.FailedReason(composed.Compile(PropertyId.None), RhinoReason.Invalid);
                Guises preview = composed.Preview.IfNone(static () => static guises => guises)(Defaults.GrasshopperDefault);
                Assert.Equal(Colors.Red, preview.Standard.Points.Colour);
                Assert.Equal(Colors.Blue, preview.Selected.Points.Colour);
            })
            select unit).OnMainThread);

    [Fact]
    public Task ShadeStateResolvesEffectiveSelectionFocusHoverAndIconTreatment()
        => RhinoHost.RunAsync(IO.lift(static () => {
            Skin skin = Skin.DefaultLit;
            Shade focused = new ShadeState(Focused: true).Resolve(skin);
            Assert.Equal(skin.Shades[ShadeKind.Normal].Apex, focused.Apex);
            Assert.Equal(skin.Shades[ShadeKind.NormalSelected].Edge, focused.Edge);
            Shade hovered = new ShadeState(Hovered: true).Resolve(skin);
            Assert.Equal(skin.Shades[ShadeKind.Normal].Apex.MoveTo(skin.Shades[ShadeKind.NormalSelected].Apex, 0.5f), hovered.Apex);
            Assert.IsType<IconTreatment.Disabled>(new ShadeState(Disabled: true).Treatment);
            Assert.IsType<IconTreatment.Identity>(ShadeState.Normal.Treatment);
        }).OnMainThread);

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public Task CanvasAppearanceCompositesDisabledShadeOverlayIntoGroundAndInk()
        => RhinoHost.RunAsync(IO.lift(static () => {
            using Shaping shaping = CanvasAppearance.Typography();
            HostAppearance platform = new(
                new(new Unicolour(ColourSpace.Rgb, 0, 0, 0), new Unicolour(ColourSpace.Rgb, 1, 1, 1), new Unicolour(ColourSpace.Rgb, 0, 0, 1)),
                TextFace.Empty, 12f, 20f, 0.25f, default, new QuantityFormat(CultureInfo.InvariantCulture), shaping);
            HostAppearance normal = CanvasAppearance.Of(platform, Skin.DefaultDim, ShadeState.Normal);
            HostAppearance disabled = CanvasAppearance.Of(platform, Skin.DefaultDim, new ShadeState(Disabled: true));
            Assert.True(disabled.Palette.Ground.RelativeLuminance > normal.Palette.Ground.RelativeLuminance);
        }).OnMainThread);

    // --- [ICONS]

    [Fact]
    public Task ComponentIconsSvgAndEmbeddedDistinguishMissingAndInvalidInputs()
        => RhinoHost.RunAsync(
            IO.lift(static () => ComponentIcons.Svg("""<svg viewBox="0 0 24 24"><rect x="2" y="2" width="20" height="20" fill="gh:Input" /></svg>""")).Bind(static parsed => IO.lift(() => {
                Assert.Equal(new Size(24, 24), parsed.Size);
                _ = Expect.FailedReason(ComponentIcons.Svg(""), RhinoReason.Invalid);
                _ = Expect.FailedReason(ComponentIcons.Svg("<svg"), RhinoReason.Invalid);
                _ = Expect.FailedReason(ComponentIcons.Embedded(typeof(ThemeTests).Assembly, "missing/icon.svg"), RhinoReason.Missing);
            })).OnMainThread);

    [Fact]
    public Task ComponentIconsTransitionHonoursMotionAndRejectsInvalidOrMissingStates()
        => RhinoHost.RunAsync((
            from animated in GrasshopperPreferences.Setting(Settings.Animations).Held(value: true)
            let icon = ComponentIcons.Vector(new Size(24, 24), static builder => builder.State("open"))
            from invalid in ComponentIcons.Transition(icon, "open", double.NaN).Try().Run().As()
            from missing in ComponentIcons.Transition(icon, "absent", 0.5).Try().Run().As()
            from moved in ComponentIcons.Transition(icon, "open", 0.25, motion: Motion.EaseOut)
            from observed in IO.lift(() => {
                _ = Expect.FailedReason(invalid, RhinoReason.Invalid);
                _ = Expect.FailedReason(missing, RhinoReason.Missing);
                IconState? state = icon.FindState("open");
                Assert.NotNull(state);
                Assert.Equal(0.25, state.ValueUx.Value1);
                Assert.Equal(Motion.EaseOut, state.ValueUx.Motion);
            })
            select unit).Bracket().OnMainThread);

    [Fact]
    [Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
    public Task IconTreatmentComposesWithSkinIconFilterWithoutDiscardingIt()
        => RhinoHost.RunAsync((
            from skin in IO.lift(static () => Skin.DefaultLit.WithIcons(new IconsSkin(IconPalette.GrasshopperDefault, [new Modifier.Saturation(-100)])))
            let treatment = IconTreatment.Empty + new IconTreatment.Filtered(static color => color.WithA(0.5f))
            let icon = ComponentIcons.Vector(new Size(24, 24), static builder => builder.Box(2, 2, 22, 22))
            let size = new Size(32, 28)
            from rejected in ComponentIcons.Raster(icon, skin, size, Colors.White, treatment, padding: -1).Try().Run().As()
            from bitmap in use(ComponentIcons.Raster(icon, skin, size, Colors.White, treatment))
            from observed in IO.lift(() => {
                _ = Expect.FailedReason(rejected, RhinoReason.OutOfRange);
                Assert.Equal(size, bitmap.Size);
                using Graphics graphics = new(bitmap);
                IconContext drawing = ComponentIcons.Drawing(Context.CreateFromBitmap(bitmap, graphics),
                    new RectangleF(0, 0, size.Width, size.Height), skin, Colors.White, treatment);
                Color resolved = drawing.ResolveSpecialColour(Colors.Red);
                Assert.InRange(float.Abs(resolved.R - resolved.G), 0f, 0.02f);
                Assert.InRange(float.Abs(resolved.G - resolved.B), 0f, 0.02f);
                Assert.InRange(resolved.A, 0.49f, 0.51f);
            })
            select unit).Bracket().OnMainThread);
}
