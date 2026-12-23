using System.Drawing;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents.Editing;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Display.Styles;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ViewportMaterial(Option<Color> Diffuse = default) {
    public Option<Color> Emission { get; init; }
    public Option<int> Luminosity { get; init; }
    public Option<bool> DisableLighting { get; init; }
    public Option<double> Shine { get; init; }
    public Option<double> Gloss { get; init; }
    public Option<int> ShineIntensity { get; init; }
    public Option<double> Reflectivity { get; init; }
    public Option<double> Transparency { get; init; }
    public Option<double> IndexOfRefraction { get; init; }
    public Option<bool> FlatShaded { get; init; }
    public Option<bool> UseObjectColor { get; init; }
    public Option<bool> UseObjectTransparency { get; init; }
    public Option<bool> UseObjectReflectivity { get; init; }

    public static ViewportMaterial Read(DisplayAttributeMaterial material) => new(material.Diffuse) {
        Emission = material.Emission,
        Luminosity = material.Luminosity,
        DisableLighting = material.DisableLighting,
        Shine = material.Shine,
        Gloss = material.Shine / Material.MaxShine,
        ShineIntensity = material.ShineIntensity,
        Reflectivity = material.Reflectivity,
        Transparency = material.Transparency,
        IndexOfRefraction = material.IndexOfRefraction,
        FlatShaded = material.FlatShaded,
        UseObjectColor = !material.OverrideObjectColor,
        UseObjectTransparency = !material.OverrideObjectTransparency,
        UseObjectReflectivity = !material.OverrideObjectReflectivity,
    };

    internal void Apply(DisplayAttributeMaterial slot) {
        Diffuse.Iter(value => slot.Diffuse = value);
        (UseObjectColor || Diffuse.Map(static _ => false)).Iter(value => slot.OverrideObjectColor = !value);
        Emission.Iter(value => slot.Emission = value);
        Luminosity.Iter(value => slot.Luminosity = value);
        DisableLighting.Iter(value => slot.DisableLighting = value);
        (Shine || Gloss.Map(static amount => amount * Material.MaxShine)).Iter(value => slot.Shine = value);
        ShineIntensity.Iter(value => slot.ShineIntensity = value);
        Reflectivity.Iter(value => slot.Reflectivity = value);
        Transparency.Iter(value => slot.Transparency = value);
        IndexOfRefraction.Iter(value => slot.IndexOfRefraction = value);
        FlatShaded.Iter(value => slot.FlatShaded = value);
        (UseObjectTransparency || Transparency.Map(static _ => false)).Iter(value => slot.OverrideObjectTransparency = !value);
        (UseObjectReflectivity || Reflectivity.Map(static _ => false)).Iter(value => slot.OverrideObjectReflectivity = !value);
    }
}

public closed record ViewportFace {
    public sealed record ObjectColor : ViewportFace;
    public sealed record Assigned : ViewportFace;
    public sealed record Solid(Color Color) : ViewportFace;
    public sealed record Material(ViewportMaterial Surface) : ViewportFace;
    public sealed record MatchFront : ViewportFace;
    public sealed record Culled : ViewportFace;

    public static ViewportFace ReadFront(DisplayPipelineAttributes attributes)
        => (attributes.ShadingEnabled, attributes.UseAssignedObjectMaterial, attributes.UseCustomObjectMaterial, attributes.UseCustomObjectColor) switch {
            (false, _, _, _) => new Culled(),
            (_, true, _, _) => new Assigned(),
            (_, _, true, _) => new Material(ViewportMaterial.Read(attributes.FrontMaterial)),
            (_, _, _, true) => new Solid(attributes.ObjectColor),
            _ => new ObjectColor(),
        };

    public static ViewportFace ReadBack(DisplayPipelineAttributes attributes)
        => attributes.BackfaceDisplayStyle switch {
            DisplayPipelineAttributes.BackfaceStyle.UseFrontFaceSettings => new ViewportFace.MatchFront(),
            DisplayPipelineAttributes.BackfaceStyle.CullBackfaces => new ViewportFace.Culled(),
            DisplayPipelineAttributes.BackfaceStyle.UseObjectColor => new ViewportFace.ObjectColor(),
            DisplayPipelineAttributes.BackfaceStyle.SingleColorAllBackfaces => new ViewportFace.Solid(attributes.BackMaterialDiffuseColor),
            DisplayPipelineAttributes.BackfaceStyle.UseRenderMaterial => new ViewportFace.Assigned(),
            DisplayPipelineAttributes.BackfaceStyle.CustomMaterialAllBackfaces => new ViewportFace.Material(ViewportMaterial.Read(attributes.BackMaterial)),
            _ => new ViewportFace.MatchFront(),
        };

    internal static ModeSetting<(bool Enabled, bool Assigned, bool Solid, bool Custom, Color Color, bool DisableTransparency, ViewportMaterial Surface)> FrontSettings { get; }
        = new(static attributes => (attributes.ShadingEnabled, attributes.UseAssignedObjectMaterial,
                attributes.UseCustomObjectColor, attributes.UseCustomObjectMaterial, attributes.ObjectColor, attributes.DisableTransparency,
                ViewportMaterial.Read(attributes.FrontMaterial)),
            static (attributes, value) => {
                (attributes.ShadingEnabled, attributes.UseAssignedObjectMaterial, attributes.UseCustomObjectColor,
                    attributes.UseCustomObjectMaterial, attributes.ObjectColor, attributes.DisableTransparency) =
                    (value.Enabled, value.Assigned, value.Solid, value.Custom, value.Color, value.DisableTransparency);
                value.Surface.Apply(attributes.FrontMaterial);
            });

    internal static ModeSetting<(DisplayPipelineAttributes.BackfaceStyle Style, bool DisableTransparency, ViewportMaterial Surface)> BackSettings { get; }
        = new(static attributes => (attributes.BackfaceDisplayStyle, attributes.DisableTransparency, ViewportMaterial.Read(attributes.BackMaterial)),
            static (attributes, value) => {
                (attributes.BackfaceDisplayStyle, attributes.DisableTransparency) = (value.Style, value.DisableTransparency);
                value.Surface.Apply(attributes.BackMaterial);
            });

    internal static DisplayModeAppearance RestoreMaterial(bool back)
        => DisplayModeAppearance.FromBasis((draft, basis) => {
            DisplayAttributeMaterial target = back ? draft.DisplayAttributes.BackMaterial : draft.DisplayAttributes.FrontMaterial;
            DisplayAttributeMaterial source = back ? basis.DisplayAttributes.BackMaterial : basis.DisplayAttributes.FrontMaterial;
            return IO.lift(() => ViewportMaterial.Read(source).Apply(target)) >> DisplayModes.CopyTextures(target, source);
        });

    internal Step<DisplayModeDescription> Shaded(bool back) => DisplayModes.Attributes(attributes => {
        if (back) {
            attributes.BackfaceDisplayStyle = this switch {
                ObjectColor => DisplayPipelineAttributes.BackfaceStyle.UseObjectColor,
                Assigned => DisplayPipelineAttributes.BackfaceStyle.UseRenderMaterial,
                Solid => DisplayPipelineAttributes.BackfaceStyle.SingleColorAllBackfaces,
                Material => DisplayPipelineAttributes.BackfaceStyle.CustomMaterialAllBackfaces,
                MatchFront => DisplayPipelineAttributes.BackfaceStyle.UseFrontFaceSettings,
                Culled => DisplayPipelineAttributes.BackfaceStyle.CullBackfaces,
            };
        } else {
            (attributes.ShadingEnabled, attributes.UseAssignedObjectMaterial, attributes.UseCustomObjectColor, attributes.UseCustomObjectMaterial)
                = this switch {
                    ObjectColor => (true, false, false, false),
                    Assigned => (true, true, false, false),
                    Solid => (true, false, true, false),
                    Material => (true, false, false, true),
                    MatchFront => (attributes.ShadingEnabled, attributes.UseAssignedObjectMaterial, attributes.UseCustomObjectColor, attributes.UseCustomObjectMaterial),
                    Culled => (false, attributes.UseAssignedObjectMaterial, attributes.UseCustomObjectColor, attributes.UseCustomObjectMaterial),
                };
        }

        (this is Solid solid ? Some(solid.Color) : None).Iter(back
            ? color => attributes.BackMaterialDiffuseColor = color
            : color => attributes.ObjectColor = color);
        if (this is Material material) {
            material.Surface.Apply(back ? attributes.BackMaterial : attributes.FrontMaterial);
            material.Surface.Transparency.Filter(static amount => amount > 0d)
                .Iter(_ => attributes.DisableTransparency = false);
        }
    });
}
