using System.ComponentModel.DataAnnotations;
using System.Drawing;
using Rhino.Display;
using Rhino.DocObjects;

namespace Rasm.RhinoCommon.Display.Modes;

// --- [TYPES] ---------------------------------------------------------------------------

public enum ViewportFaceSource {
    Object,
    Assigned,
    Solid,
    Material,
    MatchFront,
    Culled,
}

public sealed record ViewportMaterial {
    public Option<Color> Diffuse { get; init => field = value.Unnamed(); }
    public Option<Color> Emission { get; init => field = value.Unnamed(); }
    public Option<int> Luminosity { get; init; }
    public Option<bool> DisableLighting { get; init; }
    [Range(0d, 1d)] public Option<double> Gloss { get; init; }
    public Option<int> ShineIntensity { get; init; }
    [Range(0d, 1d)] public Option<double> Reflectivity { get; init; }
    [Range(0d, 1d)] public Option<double> Transparency { get; init; }
    [Range(1d, 2.5d)] public Option<double> IndexOfRefraction { get; init; }
    public Option<bool> FlatShaded { get; init; }
    public Option<bool> UseObjectColor { get; init; }
    public Option<bool> UseObjectTransparency { get; init; }
    public Option<bool> UseObjectReflectivity { get; init; }

    internal Option<bool> Clear => Transparency.Filter(static amount => amount > 0d).Map(static _ => true);

    internal static ViewportMaterial Read(DisplayAttributeMaterial material)
        => new() {
            Diffuse = material.Diffuse, Emission = material.Emission, Luminosity = material.Luminosity, DisableLighting = material.DisableLighting,
            Gloss = material.Shine / Material.MaxShine, ShineIntensity = material.ShineIntensity, Reflectivity = material.Reflectivity,
            Transparency = material.Transparency, IndexOfRefraction = material.IndexOfRefraction, FlatShaded = material.FlatShaded,
            UseObjectColor = !material.OverrideObjectColor, UseObjectTransparency = !material.OverrideObjectTransparency,
            UseObjectReflectivity = !material.OverrideObjectReflectivity,
        };

    internal ViewportMaterial Implied()
        => this with {
            UseObjectColor = UseObjectColor || Diffuse.Map(static _ => false),
            UseObjectTransparency = UseObjectTransparency || Transparency.Map(static _ => false),
            UseObjectReflectivity = UseObjectReflectivity || Reflectivity.Map(static _ => false),
        };

    internal void Apply(DisplayAttributeMaterial slot) {
        Diffuse.Iter(value => slot.Diffuse = value);
        UseObjectColor.Iter(value => slot.OverrideObjectColor = !value);
        Emission.Iter(value => slot.Emission = value);
        Luminosity.Iter(value => slot.Luminosity = value);
        DisableLighting.Iter(value => slot.DisableLighting = value);
        Gloss.Iter(value => slot.Shine = value * Material.MaxShine);
        ShineIntensity.Iter(value => slot.ShineIntensity = value);
        Reflectivity.Iter(value => slot.Reflectivity = value);
        Transparency.Iter(value => slot.Transparency = value);
        IndexOfRefraction.Iter(value => slot.IndexOfRefraction = value);
        FlatShaded.Iter(value => slot.FlatShaded = value);
        UseObjectTransparency.Iter(value => slot.OverrideObjectTransparency = !value);
        UseObjectReflectivity.Iter(value => slot.OverrideObjectReflectivity = !value);
    }
}

public sealed record ViewportFace {
    public Option<ViewportFaceSource> Source { get; init; }
    public Option<Color> Color { get; init => field = value.Unnamed(); }
    public ViewportMaterial Material { get; init; } = new();

    internal Option<Color> Shown
        => Source.Bind(source => source switch {
            ViewportFaceSource.Solid => Color,
            ViewportFaceSource.Material => Material.Diffuse,
            _ => None,
        });

    internal ViewportFace Painted(Color color)
        => Source.Map(source => source switch {
            ViewportFaceSource.Solid => this with { Color = color },
            ViewportFaceSource.Material => this with { Material = Material with { Diffuse = color, UseObjectColor = false } },
            _ => this,
        }).IfNone(this);

    internal static ViewportFace ReadFront(DisplayPipelineAttributes attributes)
        => new() {
            Source = (attributes.ShadingEnabled, attributes.UseAssignedObjectMaterial, attributes.UseCustomObjectMaterial, attributes.UseCustomObjectColor) switch {
                (false, _, _, _) => ViewportFaceSource.Culled,
                (_, true, _, _) => ViewportFaceSource.Assigned,
                (_, _, true, _) => ViewportFaceSource.Material,
                (_, _, _, true) => ViewportFaceSource.Solid,
                _ => ViewportFaceSource.Object,
            },
            Color = attributes.ObjectColor, Material = ViewportMaterial.Read(attributes.FrontMaterial),
        };

    internal static ViewportFace ReadBack(DisplayPipelineAttributes attributes)
        => new() {
            Source = attributes.BackfaceDisplayStyle switch {
                DisplayPipelineAttributes.BackfaceStyle.CullBackfaces => ViewportFaceSource.Culled,
                DisplayPipelineAttributes.BackfaceStyle.UseObjectColor => ViewportFaceSource.Object,
                DisplayPipelineAttributes.BackfaceStyle.SingleColorAllBackfaces => ViewportFaceSource.Solid,
                DisplayPipelineAttributes.BackfaceStyle.UseRenderMaterial => ViewportFaceSource.Assigned,
                DisplayPipelineAttributes.BackfaceStyle.CustomMaterialAllBackfaces => ViewportFaceSource.Material,
                _ => ViewportFaceSource.MatchFront,
            },
            Color = attributes.BackMaterialDiffuseColor, Material = ViewportMaterial.Read(attributes.BackMaterial),
        };

    internal ViewportFace Implied()
        => this with { Source = Source || Color.Map(static _ => ViewportFaceSource.Solid), Material = Material.Implied() };

    internal void ApplyFront(DisplayPipelineAttributes attributes) {
        Source.Filter(static source => source is not ViewportFaceSource.MatchFront)
            .Iter(source => attributes.ShadingEnabled = source is not ViewportFaceSource.Culled);
        Source.Filter(static source => source is not (ViewportFaceSource.MatchFront or ViewportFaceSource.Culled)).Iter(source =>
            (attributes.UseAssignedObjectMaterial, attributes.UseCustomObjectColor, attributes.UseCustomObjectMaterial) =
                (source is ViewportFaceSource.Assigned, source is ViewportFaceSource.Solid, source is ViewportFaceSource.Material));
        Material.Apply(attributes.FrontMaterial);
        Color.Iter(value => attributes.ObjectColor = value);
    }

    internal void ApplyBack(DisplayPipelineAttributes attributes) {
        Source.Iter(source => attributes.BackfaceDisplayStyle = source switch {
            ViewportFaceSource.Object => DisplayPipelineAttributes.BackfaceStyle.UseObjectColor,
            ViewportFaceSource.Assigned => DisplayPipelineAttributes.BackfaceStyle.UseRenderMaterial,
            ViewportFaceSource.Solid => DisplayPipelineAttributes.BackfaceStyle.SingleColorAllBackfaces,
            ViewportFaceSource.Material => DisplayPipelineAttributes.BackfaceStyle.CustomMaterialAllBackfaces,
            ViewportFaceSource.Culled => DisplayPipelineAttributes.BackfaceStyle.CullBackfaces,
            _ => DisplayPipelineAttributes.BackfaceStyle.UseFrontFaceSettings,
        });
        Material.Apply(attributes.BackMaterial);
        Color.Filter(_ => Source == Some(ViewportFaceSource.Solid)).Iter(value => attributes.BackMaterialDiffuseColor = value);
    }
}
