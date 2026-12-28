using Rasm.Editing.Fields;
using Rasm.RhinoCommon.Render.Lighting;

namespace Darkroom.Lighting;

// --- [TYPES] ---------------------------------------------------------------------------

internal closed record LightAddition {
    internal sealed record Single(string Command, LightStyle Style) : LightAddition;
    internal sealed record Rig(RigPreset Preset) : LightAddition;
    internal sealed record Matched(string Name, RigMatch Match) : LightAddition;

    internal static Seq<LightAddition> All { get; } = [
        new Single("PointLight", LightStyle.WorldPoint), new Single("Spotlight", LightStyle.WorldSpot), new Single("RectangularLight", LightStyle.WorldRectangular),
        new Single("LinearLight", LightStyle.WorldLinear), new Single("DirectionalLight", LightStyle.WorldDirectional),
        .. RigPreset.Items.Map<LightAddition>(static preset => new Rig(preset)),
        .. RigMatch.Named.Map<LightAddition>(static style => new Matched(style.Name, style.Match)),
    ];

    internal Item<LightAddition> Face
        => this switch {
            Single { Style: var style } => new(SceneLighting.Word(LocalText.Culture, style.ToString())),
            Rig { Preset.Name: var name } => new(name) { Section = SceneLighting.Word(LocalText.Culture, "Rig") },
            Matched { Name: var name } => new(name) { Section = SceneLighting.Word(LocalText.Culture, "LikePicture") },
        };
}
