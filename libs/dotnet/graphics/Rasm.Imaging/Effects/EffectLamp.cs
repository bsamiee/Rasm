using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Cameras;
using UnitsNet;

namespace Rasm.Imaging.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A lamp that lights smoke, fog, rain and the surfaces of a picture. Its radiance is the light of its face in the values of the picture, linear Rec.709")]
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

    [Description("The lamp by the light that falls on a surface facing it: from a direction, or where the last number of its place is 1 as a ball a meter away. None is smaller than the sun, as a point has no face to shine")]
    public static EffectLamp Facing(Vector4 place, Vector3 irradiance, [Description("Half the angle it fills")] Angle radius) {
        float half = float.Clamp((float)radius.Radians, 0.00465f, 1.5f);
        float sine = float.Sin(half);
        Vector3 radiance = irradiance / (float.Pi * sine * sine);
        return place.W > 0f ? new Sphere(place.AsVector3(), UnitsNet.Length.FromMeters(sine), radiance) : new Distant(place.AsVector3(), radiance) { Radius = Angle.FromRadians(half) };
    }

    [Description("Its middle in the world, or with a last number of 0 the direction toward it")]
    internal Vector4 Middle
        => this switch {
            Distant { Direction: var direction } => new(direction, 0f),
            Sphere { Center: var center } => new(center, 1f),
            Face { Center: var center } => new(center, 1f),
            Tube { Start: var start, End: var end } => new((start + end) / 2f, 1f),
        };
}

[Description("Where a lamp stands: with the lights of a scene, or where a person puts it")]
public closed record LampPlace {
    [Description("The sun of the scene, which shines while it is up")]
    public sealed record Sun : LampPlace;

    [Description("A light of the scene")]
    public sealed record Light(Guid Id) : LampPlace;

    public sealed record At([property: Description("Meters in the world")] Vector3 Position) : LampPlace;

    [Description("So far away that its light comes from one direction")]
    public sealed record Toward([property: Description("Direction toward it in the world")] Vector3 Direction) : LampPlace;

    [Description("Behind the camera, which it follows")]
    public sealed record Headlight : LampPlace {
        public Angle Azimuth { get; init; } = Angle.FromDegrees(38);
        public Angle Elevation { get; init; } = Angle.FromDegrees(28);
    }

    [Description("Far behind a place of the picture")]
    public sealed record Seen([property: Description("Shares of its width and height, from the top left")] Vector2 Share) : LampPlace;

    [Description("Where a lamp with a shape of its own stands, as a softbox or a tube")]
    public sealed record Shaped(EffectLamp Lamp) : LampPlace;

    public EffectNeeds Needs => this is Light { Id: var id } ? new() { Lights = [id] } : EffectNeeds.None;

    [Description("The same place with a light of the scene where it stands now. None for a sun that is down")]
    internal Fin<Option<LampPlace>> In(EffectContext context) {
        return this switch {
            Sun => context.Lights.ToFin(Fault.Of(ImagingReason.Missing, this)).Map(static lights => lights.Sun.Map(Standing)),
            Light { Id: var id } => context.Light(id).Map(static target => Some(Standing(target))),
            At or Toward or Headlight or Seen or Shaped => Some(this),
        };

        static LampPlace Standing(Vector4 target) => target.W > 0f ? new At(target.AsVector3()) : new Toward(target.AsVector3());
    }

    [Description("Its place in the world of a camera, or with a last number of 0 the direction toward it. None for a light of the scene")]
    public Option<Vector4> From(Camera camera) {
        return this switch {
            Sun or Light => None,
            At { Position: var position } => new Vector4(position, 1f),
            Toward { Direction: var direction } => Standing(new(direction, 0f)),
            Shaped { Lamp.Middle: var middle } => Standing(middle),
            Headlight turned => Turned(Vector3.Transform(Vector3.UnitZ, Quaternion.CreateFromYawPitchRoll((float)turned.Azimuth.Radians, -(float)turned.Elevation.Radians, 0f))),
            Seen { Share: var share } => Turned(new Vector3(
                camera.Rectilinear.Map(lens => lens.Window.Center + (share - new Vector2(0.5f)) * new Vector2(1f, -1f) * lens.Window.Size).IfNone(Vector2.Zero), -1f)),
        };

        static Option<Vector4> Standing(Vector4 place) => Some(place).Filter(static held => held.LengthSquared() is > 0f and < float.PositiveInfinity);

        Vector4 Turned(Vector3 way) => new(Vector3.TransformNormal(way, camera.ViewToWorld), 0f);
    }
}
