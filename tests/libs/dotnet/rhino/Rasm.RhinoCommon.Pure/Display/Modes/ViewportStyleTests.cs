using System.Drawing;
using System.Text.Json;
using Rasm.Editing;
using Rasm.Editing.Properties;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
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
            HiddenLines = new() { Visible = false, ColorSource = ViewportLineSource.Object, Color = Color.Silver, Pixels = 1f },
        },
    };

    // --- [MERGES]

    [Fact]
    public void AStatedZeroOrFalseReplacesTheValueBelowWhereAnEmptyFieldKeepsIt() {
        ViewportStyle basis = new() {
            LinearWorkflow = new() { Source = DisplayPipelineAttributes.LinearWorkflowUsages.Custom, InputColors = true, OutputGamma = 2.2f },
            Shadows = new() { Intensity = 60, Blur = 4d },
        };

        ViewportStyle laid = basis + new ViewportStyle {
            LinearWorkflow = new() { Source = DisplayPipelineAttributes.LinearWorkflowUsages.ByDocument, InputColors = false }, Shadows = new() { Blur = 0d },
        };

        Assert.Equal((Some(DisplayPipelineAttributes.LinearWorkflowUsages.ByDocument), Some(value: false), Some(2.2f)), (laid.LinearWorkflow.Source, laid.LinearWorkflow.InputColors, laid.LinearWorkflow.OutputGamma));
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
                Lights = Some(Seq(new ViewportLight(new Vector3d(-0.5d, -0.6d, -0.62d), Color.Orange) { Specular = Color.Black, Intensity = 0.4d })),
            },
            Contours = new() { Enabled = false, Bands = Some(Seq(Color.Navy, Color.Teal)), Point = new Point3d(1d, 2d, 3d) },
        };

        Assert.Equal(night, JsonSerializer.Deserialize<ViewportStyle>(JsonSerializer.Serialize(night, RhinoJson.Options), RhinoJson.Options));
    }

    // --- [FIELDS]

    [Fact]
    public void ASettingIsIdleWhileWhatItChangesIsNotDrawn() {
        ViewportStyle shown = s_pen with {
            Shadows = new() { Visible = false, Blur = 4d },
            Painting = new() { Enabled = true, Medium = PaintingMedium.Oil, Paint = true, OilBrush = 1f, WatercolorBleed = 1f },
        };

        Assert.Equal(toHashSet(Seq(
            Property.Keyed(static (ViewportStyle style) => style.Lines.HiddenLines.ColorSource),
            Property.Keyed(static (ViewportStyle style) => style.Lines.HiddenLines.Color),
            Property.Keyed(static (ViewportStyle style) => style.Lines.HiddenLines.Pixels),
            Property.Keyed(static (ViewportStyle style) => style.Shadows.Blur),
            Property.Keyed(static (ViewportStyle style) => style.Painting.WatercolorBleed))), shown.Idle());
    }

    [Fact]
    public void OnlyAChoiceALineDoesNotHaveIsLeftOutOfTheFieldsAPersonCanSet()
        => Assert.All(Property.Derived<ViewportStyle>().Filter(static field => !ViewportStyle.Fields.Exists(held => held.Key == field.Key)),
            static field => Assert.Equal(nameof(ViewportStyle.Lines), Assert.IsType<Key.Named>(Assert.IsType<Key.Path>(field.Key).Segments[0]).Name));
}
