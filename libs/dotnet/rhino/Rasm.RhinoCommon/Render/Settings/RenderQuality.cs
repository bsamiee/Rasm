using System.ComponentModel.DataAnnotations;
using Rasm.RhinoCommon.Documents.Editing;
using Rhino;
using Rhino.Render;

namespace Rasm.RhinoCommon.Render.Settings;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record RenderQuality(
    AntialiasLevel Preset = AntialiasLevel.Good,
    [property: Display(Name = "Override Preset")] bool UseDocumentSamples = false,
    [property: Range(1, int.MaxValue)] int Samples = 1000,
    [property: Range(0, int.MaxValue)] int Seed = 128) {
    public static IO<RenderQuality> Of(RenderSettingsSource source)
        => from preset in RenderSettingsSource.Read(source, static settings => IO.lift(() => settings.AntialiasLevel))
           from counts in CyclesSettings.UseDocumentSamples.Effective(source)
           from samples in CyclesSettings.Samples.Effective(source)
           from seed in CyclesSettings.Seed.Effective(source)
           let standard = new RenderQuality()
           select new RenderQuality(preset, counts.IfNone(standard.UseDocumentSamples), samples.IfNone(standard.Samples), seed.IfNone(standard.Seed));

    public Seq<Step<RenderSettings>> Chosen => [
        Step.Set<RenderSettings, AntialiasLevel>(static settings => settings.AntialiasLevel, static (settings, level) => settings.AntialiasLevel = level, Preset),
        CyclesSettings.UseDocumentSamples.Chosen(UseDocumentSamples),
        CyclesSettings.Samples.Chosen(Samples),
        CyclesSettings.Seed.Chosen(Seed),
    ];
}
