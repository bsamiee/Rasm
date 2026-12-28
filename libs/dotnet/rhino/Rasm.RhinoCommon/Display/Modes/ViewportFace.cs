using System.ComponentModel.DataAnnotations;
using System.Drawing;
using Rasm.Editing.Properties;
using UnitsNet.Units;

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
    [Range(0d, 1d), Unit(RatioUnit.DecimalFraction)] public Option<double> Gloss { get; init; }
    public Option<int> ShineIntensity { get; init; }
    [Range(0d, 1d), Unit(RatioUnit.DecimalFraction)] public Option<double> Reflectivity { get; init; }
    [Range(0d, 1d), Unit(RatioUnit.DecimalFraction)] public Option<double> Transparency { get; init; }
    [Range(1d, 2.5d)] public Option<double> IndexOfRefraction { get; init; }
    public Option<bool> FlatShaded { get; init; }
    public Option<bool> UseObjectColor { get; init; }
    public Option<bool> UseObjectTransparency { get; init; }
    public Option<bool> UseObjectReflectivity { get; init; }

    internal Option<bool> Clear => Transparency.Filter(static amount => amount > 0d).Map(static _ => true);

    internal ViewportMaterial Implied()
        => this with {
            UseObjectColor = UseObjectColor || Diffuse.Map(static _ => false),
            UseObjectTransparency = UseObjectTransparency || Transparency.Map(static _ => false),
            UseObjectReflectivity = UseObjectReflectivity || Reflectivity.Map(static _ => false),
        };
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

    internal ViewportFace Implied()
        => this with { Source = Source || Color.Map(static _ => ViewportFaceSource.Solid), Material = Material.Implied() };
}
