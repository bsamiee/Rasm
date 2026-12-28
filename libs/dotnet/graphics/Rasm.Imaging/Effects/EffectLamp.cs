using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using UnitsNet;

namespace Rasm.Imaging.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A lamp that lights smoke, fog and rain. Its radiance is the light of its face in the values of the picture, linear Rec.709")]
public closed record EffectLamp {
    [Description("So far away that its light comes from one direction, as the sun")]
    public sealed record Distant([property: Description("Direction toward it in the world")] Vector3 Direction, Vector3 Radiance) : EffectLamp {
        public Angle Radius { get; init; } = Angle.FromDegrees(0.2665d);
    }

    public sealed record Sphere(Vector3 Center, UnitsNet.Length Radius, Vector3 Radiance) : EffectLamp;

    [Description("A flat face that shines along across × up")]
    public sealed record Face(
        Vector3 Center, [property: Description("Half its width in meters, along the world")] Vector3 Across, [property: Description("Half its height")] Vector3 Up, Vector3 Radiance) : EffectLamp {
        [Description("Cuts its corners into an ellipse")] public bool Round { get; init; }
        [Description("Power of the cosine off its axis. 0 shines evenly, as a softbox does, more gathers the light into a beam"), Range(0d, 1024d), Usual(0d, 16d)] public float Focus { get; init; }
    }

    public sealed record Tube(Vector3 Start, Vector3 End, UnitsNet.Length Radius, Vector3 Radiance) : EffectLamp;
}
