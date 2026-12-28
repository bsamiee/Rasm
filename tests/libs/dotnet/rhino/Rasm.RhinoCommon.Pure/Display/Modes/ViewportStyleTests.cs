using System.Drawing;
using System.Text.Json;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents.Attachments;
using Rhino.Display;
using Rhino.Geometry;
using Xunit;

namespace Rasm.RhinoCommon.Pure.Tests.Display.Modes;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ViewportStyleTests {
    private static readonly ViewportStyle s_pen = new() {
        Background = ViewportBackground.Of(Color.White),
        Lines = new() {
            Silhouettes = ViewportLineStyle.Of(Color.Black, 2f),
            Creases = ViewportLineStyle.Of(Color.Gray, 1f),
            HiddenLines = new() { Visible = false, ColorSource = ViewportLineSource.Object, Color = Color.Silver, Pixels = 1f },
        },
        Section = new() { FromObjects = true, DrawEdges = true, DrawFill = true },
    };

    // --- [MERGES]

    [Fact]
    public void APersonsChangesOutlastTheNextOfficeVersionAndTurnNothingElseOn() {
        ViewportStyle mine = s_pen with {
            Lines = s_pen.Lines with { Silhouettes = s_pen.Lines.Silhouettes with { Pixels = 3f }, HiddenLines = s_pen.Lines.HiddenLines with { Color = Color.Red } },
        };
        ViewportStyle next = s_pen with {
            Background = ViewportBackground.Of(Color.Ivory),
            Lines = s_pen.Lines with { Silhouettes = s_pen.Lines.Silhouettes with { Pixels = 4f }, Creases = s_pen.Lines.Creases with { Pixels = 2f } },
        };

        Assert.Equal(next with {
            Lines = next.Lines with { Silhouettes = next.Lines.Silhouettes with { Pixels = 3f }, HiddenLines = mine.Lines.HiddenLines },
        }, mine.Rebased(s_pen, next));
    }

    [Fact]
    public void AStatedZeroOrFalseReplacesTheValueBelowWhereAnEmptyFieldKeepsIt() {
        ViewportStyle basis = new() {
            Workflow = new() { Source = DisplayPipelineAttributes.LinearWorkflowUsages.Custom, Colors = true, OutputGamma = 2.2f },
            Shadows = new() { Intensity = 60, Blur = 4d },
        };

        ViewportStyle laid = basis + new ViewportStyle {
            Workflow = new() { Source = DisplayPipelineAttributes.LinearWorkflowUsages.ByDocument, Colors = false }, Shadows = new() { Blur = 0d },
        };

        Assert.Equal((Some(DisplayPipelineAttributes.LinearWorkflowUsages.ByDocument), Some(value: false), Some(2.2f)), (laid.Workflow.Source, laid.Workflow.Colors, laid.Workflow.OutputGamma));
        Assert.Equal((Some(60), Some(0d)), (laid.Shadows.Intensity, laid.Shadows.Blur));
    }

    [Fact]
    public void AColorGivenToALineThatFollowsItsObjectIsTheColorDrawn() {
        ViewportLineStyle drawn = (s_pen + new ViewportStyle { Lines = new() { HiddenLines = new() { Color = Color.Red } } }).Lines.HiddenLines;

        Assert.Equal((Some(ViewportLineSource.Fixed), Some(value: true)), (drawn.ColorSource, drawn.Visible));
    }

    // --- [FILES]

    [Fact]
    public void AStyleKeptAsTextInASharedFolderReadsBackTheSame() {
        ViewportStyle night = s_pen with {
            Lighting = new() {
                Scheme = DisplayPipelineAttributes.LightingSchema.CustomLighting,
                Lights = Some(Seq(new ViewportLight(new Vector3d(-0.5d, -0.6d, -0.62d), Color.Orange, Color.Black) { Id = Guid.CreateVersion7(), Intensity = 0.4d })),
            },
            Contours = new() { Enabled = false, Bands = Some(Seq(Color.Navy, Color.Teal)), Point = new Point3d(1d, 2d, 3d) },
        };

        Assert.Equal(night, JsonSerializer.Deserialize<ViewportStyle>(JsonSerializer.Serialize(night, DictionaryCodec.Options), DictionaryCodec.Options));
    }

    // --- [FIELDS]

    [Fact]
    public void ASettingIsIdleWhileWhatItChangesIsNotDrawn() {
        ViewportStyle shown = s_pen with {
            Shadows = new() { Visible = false, Blur = 4d },
            Painting = new() { Enabled = true, Medium = PaintingMedium.Oil, Paint = true, Oil = new() { Brush = 1f }, Watercolor = new() { Bleed = 1f } },
        };

        Assert.Equal(toHashSet(Seq(
            Property.Keyed(static (ViewportStyle style) => style.Lines.HiddenLines.ColorSource),
            Property.Keyed(static (ViewportStyle style) => style.Lines.HiddenLines.Color),
            Property.Keyed(static (ViewportStyle style) => style.Lines.HiddenLines.Pixels),
            Property.Keyed(static (ViewportStyle style) => style.Shadows.Blur),
            Property.Keyed(static (ViewportStyle style) => style.Painting.Watercolor.Bleed))), shown.Idle());
    }

    [Fact]
    public void ALineOffersTheSourcesRhinoHasForIt()
        => Assert.Equal([ViewportLineSource.Object, ViewportLineSource.Fixed], Assert.IsType<Domain<ViewportLineSource>.Offered>(
            Property.Of(static (ViewportStyle style) => style.Lines.MeshWires.ColorSource).Inside().Domain(s_pen)).Items);

    [Fact]
    public void OnlyAChoiceALineDoesNotHaveIsLeftOutOfTheFieldsAPersonCanSet()
        => Assert.All(Property.Derived<ViewportStyle>().Filter(static field => !ViewportStyle.Fields.Exists(held => held.Key == field.Key)),
            static field => Assert.Equal(nameof(ViewportStyle.Lines), Assert.IsType<Key.Named>(Assert.IsType<Key.Path>(field.Key).Segments[0]).Name));
}
