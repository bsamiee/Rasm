using System.Drawing;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Display;
using Xunit;

namespace Rasm.RhinoCommon.Tests.Display.Modes;

// --- [TESTS] ---------------------------------------------------------------------------

[Trait(nameof(RhinoMode), nameof(RhinoMode.Interface))]
public sealed class DisplayModeTests {
    private static readonly ModeKey s_shadowMap = new("Lighting", "ShadowMapType");

    [Fact]
    public Task AStyleReadFromAModeAndLaidBackOnItLeavesEveryStoredRowAsItWas()
        => RhinoHost.RunAsync(RhinoHost.Native(DisplayModes.Temporary(
            new DisplayModeDefinition(nameof(DisplayModeTests), DisplayModeDescription.RenderedId) { Rows = HashMap<ModeKey, ModeValue>((s_shadowMap, 3)) },
            static id => from before in DisplayModes.Keys(id)
                         from style in DisplayModes.Style(id)
                         from edited in DisplayModes.Edit([id], style)
                         from after in DisplayModes.Keys(id)
                         from verified in IO.lift(() => {
                             Assert.Equal(Some("3"), before.Rows.Find(s_shadowMap));
                             Assert.Equal(before.Rows, after.Rows);
                         })
                         select verified)));

    [Fact]
    public Task AWholeStyleLaidOnAnotherModeReadsBackAsItWas() {
        return RhinoHost.RunAsync(RhinoHost.Native(IO.lift(static () => Seq(DisplayModeDescription.TechId, DisplayModeDescription.PenId, DisplayModeDescription.AmbientOcclusionId))
            .Bind(static sources => sources.IterM(Compared))));

        static IO<Unit> Compared(Guid source)
            => from style in DisplayModes.Style(source)
               from read in DisplayModes.Temporary(new DisplayModeDefinition(source.ToString("D"), DisplayModeDescription.WireframeId) { Style = style },
                   static id => DisplayModes.Style(id))
               from verified in IO.lift(() => Assert.Empty(Differences.Between(style, read).Rows))
               select verified;
    }

    [Fact]
    public Task ATechnicalStyleClearsInheritedLinesWithoutHidingLinesThatUseObjectColors() {
        ViewportLineStyle stroke = ViewportLineStyle.Of(Color.Black, 1f);
        ViewportLineStyle hidden = new() { Visible = false };
        ViewportStyle strokes = new() {
            Lines = new() { HiddenLines = stroke, TechnicalEdges = stroke, Silhouettes = stroke, Creases = stroke, Seams = stroke, Intersections = stroke },
        };
        ViewportStyle sparse = new() {
            Lines = new() {
                HiddenLines = new() { Visible = true, Pixels = 1f, ColorSource = ViewportLineSource.Object }, Intersections = ViewportLineStyle.Of(Color.Red, 2f),
                TechnicalEdges = hidden, Silhouettes = hidden, Creases = hidden, Seams = hidden,
            },
            ParallelLines = new() { Pixels = 2, Separation = 3, RotationDegrees = 23 },
        };
        DisplayModeDefinition basis = new(nameof(strokes), DisplayModeDescription.TechId) { Style = strokes };

        return RhinoHost.RunAsync(RhinoHost.Native(DisplayModes.Temporary(basis, parent =>
            DisplayModes.Temporary(new DisplayModeDefinition(nameof(sparse), parent) { Basis = Some(DisplayModeBasis.Registered), Style = sparse },
                id => from catalog in DisplayModes.Catalog
                      from style in DisplayModes.Style(id)
                      from verified in IO.lift(() => {
                          using DisplayModeDescription actual = DisplayModeDescription.GetDisplayMode(id);
                          using DisplayModeDescription source = DisplayModeDescription.GetDisplayMode(parent);
                          Assert.NotNull(actual);
                          Assert.NotNull(source);
                          DisplayModeInfo entry = Assert.Single(catalog.Filter(mode => mode.Id == id));
                          Assert.False(entry.InMenu);
                          Assert.Equal(actual.AllowObjectAssignment, entry.AllowObjectAssignment);
                          Assert.True(source.DisplayAttributes.ShowEdges);
                          Assert.Equal(sparse.ParallelLines with { Enabled = true }, style.ParallelLines);
                          Assert.Equal(Some(ViewportLineSource.Object), style.Lines.HiddenLines.ColorSource);
                          Assert.Equal((Some(ViewportLineSource.Fixed), sparse.Lines.Intersections.Color), (style.Lines.Intersections.ColorSource, style.Lines.Intersections.Color));
                          DisplayPipelineAttributes lines = actual.DisplayAttributes;
                          Assert.True(lines.ShowHiddenLines);
                          Assert.True(lines.ShowIntersections);
                          Assert.False(lines.ShowEdges);
                          Assert.False(lines.ShowSilhouttes);
                          Assert.False(lines.ShowCreases);
                          Assert.False(lines.ShowSeams);
                      })
                      select verified))));
    }

    [Theory]
    [InlineData(float.NaN)]
    [InlineData(float.PositiveInfinity)]
    public async Task AnInvalidModeValueCannotReachTheDrawingOrLeaveARegisteredMode(float value) {
        string name = Guid.NewGuid().ToString();
        DisplayModeDefinition mode = new(name, DisplayModeDescription.ShadedId) {
            Rows = HashMap<ModeKey, ModeValue>((new(None, nameof(value)), value)),
        };
        await Expect.FailReasonAsync(RhinoHost.Native(DisplayModes.Temporary(mode, static _ => IO.fail<Unit>(Errors.Cancelled))), RhinoReason.Invalid);
        await RhinoHost.RunAsync(IO.lift(() => {
            using DisplayModeDescription? leaked = DisplayModeDescription.FindByName(name);
            Assert.Null(leaked);
        }).OnMainThread);
    }

    [Fact]
    public async Task AFailedDrawingReleasesItsTemporaryModeWithoutRemovingTheOuterMode() {
        DisplayModeDefinition outer = new(nameof(DisplayModeTests), DisplayModeDescription.ShadedId);
        await RhinoHost.RunAsync(RhinoHost.Native(DisplayModes.Temporary(outer, parent =>
            from child in IO.liftVAsync(async env => Expect.FailedReason(await DisplayModes.Temporary(
                outer with { Base = parent, Name = Guid.NewGuid().ToString() },
                id => IO.fail<Unit>(Fault.Of(RhinoReason.Declined, id))).RunSafeAsync(env), RhinoReason.Declined))
            let removed = Assert.IsType<Guid>(child.Subject)
            from observed in IO.lift(() => {
                Assert.NotEqual(parent, removed);
                using DisplayModeDescription held = DisplayModeDescription.GetDisplayMode(parent);
                Assert.NotNull(held);
                using DisplayModeDescription? dropped = DisplayModeDescription.GetDisplayMode(removed);
                Assert.Null(dropped);
            })
            select unit)));
    }
}
