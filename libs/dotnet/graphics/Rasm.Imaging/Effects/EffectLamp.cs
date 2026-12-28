using System.ComponentModel;
using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Shading;
using UnitsNet;

namespace Rasm.Imaging.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("A lamp that lights a scene of materials, smoke, fog, rain and the surfaces of a picture. Its radiance is the light of its face in the values of the picture, linear Rec.709")]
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
        [Description("Power of the cosine off its axis. 0 shines evenly, as a softbox does, more gathers the light into a beam")] [Range(0d, 1024d)] [Usual(0d, 16d)] public float Focus { get; init; }
        [Description("Light at its rim over that in its middle, less 1, at the same power: -0.6 as a softbox fades toward its rim, 0.3 as tubes around a frame")] [Range(-1d, 0.5d)] public float Edge { get; init; }
        [Description("How much its light rises toward the end across points to and falls toward the other, as a share of its mean, at the same power")] [Range(-1d, 1d)] public float Fade { get; init; }
        [Description("Whole angle of the cone it shines within about its axis, as a spotlight does. None to shine to every side")] public Option<Angle> Beam { get; init; }
        [Description("Share of that cone, inward from its rim, over which its light fades out")] [Range(0d, 1d)] public float Blend { get; init; } = 0.15f;
    }

    public sealed record Tube(Vector3 Start, Vector3 End, UnitsNet.Length Radius, Vector3 Radiance) : EffectLamp;

    [Description("The lamp by the light that falls on a surface facing it: from a direction, or where the last number of its place is 1 as a ball a meter away. None is smaller than the sun, as a point has no face to shine")]
    public static EffectLamp Facing(Vector4 place, Vector3 irradiance, [Description("Half the angle it fills")] Angle radius) {
        float half = float.Clamp((float)radius.Radians, 0.00465f, 1.5f);
        float sine = float.Sin(half);
        Vector3 radiance = irradiance / (float.Pi * sine * sine);
        return place.W > 0f ? new Sphere(place.AsVector3(), UnitsNet.Length.FromMeters(sine), radiance) : new Distant(place.AsVector3(), radiance) { Radius = Angle.FromRadians(half) };
    }

    [Description("A face of a width and a height that stands at one place and shines at another, upright under +z unless another direction is given")]
    public static Face Aimed(Vector3 from, Vector3 at, Vector2 size, Vector3 radiance, Vector3 up = default) {
        Vector3 facing = Vector3.Normalize(at - from);
        Vector3 upright = Seq(up == default ? Vector3.UnitZ : Vector3.Normalize(up), Vector3.UnitY).Find(axis => float.Abs(Vector3.Dot(axis, facing)) < 0.999f).IfNone(Vector3.UnitX);
        Vector3 right = Vector3.Normalize(Vector3.Cross(upright, facing));
        return new(from, 0.5f * size.X * right, 0.5f * size.Y * Vector3.Cross(facing, right), radiance);
    }

    [Description("The lamp carried by a frame that turns and moves it and sizes it alike along every axis. One so far away only turns")]
    public EffectLamp Placed(Matrix4x4 frame) {
        return this switch {
            Distant sun => sun with { Direction = Vector3.TransformNormal(sun.Direction, frame) },
            Sphere globe => globe with { Center = Vector3.Transform(globe.Center, frame), Radius = Sized(globe.Radius) },
            Face face => face with { Center = Vector3.Transform(face.Center, frame), Across = Vector3.TransformNormal(face.Across, frame), Up = Vector3.TransformNormal(face.Up, frame) },
            Tube tube => tube with { Start = Vector3.Transform(tube.Start, frame), End = Vector3.Transform(tube.End, frame), Radius = Sized(tube.Radius) },
        };

        UnitsNet.Length Sized(UnitsNet.Length side) => UnitsNet.Length.FromMeters(Vector3.TransformNormal(Vector3.UnitX, frame).Length() * (float)side.Meters);
    }

    // --- [RECORD]

    public static EffectLamp Of(shading_light light)
        => light.shape switch {
            shading_light_shape.distant => new Distant(light.center, light.radiance) { Radius = Angle.FromRadians(light.angular_radius) },
            shading_light_shape.sphere => new Sphere(light.center, UnitsNet.Length.FromMeters(light.across.Length()), light.radiance),
            shading_light_shape.tube => new Tube(light.center - light.across, light.center + light.across, UnitsNet.Length.FromMeters(light.up.Length()), light.radiance),
            _ => new Face(light.center, light.across, light.up, light.radiance) {
                Round = light.shape is shading_light_shape.ellipse, Focus = light.focus, Edge = light.edge, Fade = light.fade,
                Beam = light.beam > 0f ? Some(Angle.FromRadians(light.beam)) : None, Blend = light.blend,
            },
        };

    [Description("The lamp as every shader of the library reads one")]
    public shading_light Parameters()
        => this switch {
            Distant sun => new() { shape = shading_light_shape.distant, center = Vector3.Normalize(sun.Direction), angular_radius = (float)sun.Radius.Radians, radiance = sun.Radiance },
            Sphere globe => new() { shape = shading_light_shape.sphere, center = globe.Center, across = (float)globe.Radius.Meters * Vector3.UnitX, radiance = globe.Radiance },
            Face face => new() {
                shape = face.Round ? shading_light_shape.ellipse : shading_light_shape.rectangle, center = face.Center, across = face.Across, up = face.Up,
                focus = face.Focus, edge = face.Edge, fade = face.Fade, radiance = face.Radiance, beam = face.Beam.Map(static beam => (float)beam.Radians).IfNone(0f), blend = face.Blend,
            },
            Tube { End: var end, Start: var start } tube => new() {
                shape = shading_light_shape.tube, center = (start + end) / 2f, across = (end - start) / 2f, radiance = tube.Radiance,
                up = (float)tube.Radius.Meters * Vector3.Normalize(Vector3.Cross(end - start, float.Abs(end.Y - start.Y) < 0.9f * Vector3.Distance(start, end) ? Vector3.UnitY : Vector3.UnitX)),
            },
        };

    [Description("Its middle in the world, or with a last number of 0 the direction toward it")]
    internal Vector4 Middle
        => this switch {
            Distant { Direction: var direction } => new(direction, 0f),
            Sphere { Center: var center } => new(center, 1f),
            Face { Center: var center } => new(center, 1f),
            Tube { Start: var start, End: var end } => new((start + end) / 2f, 1f),
        };
}

[Description("A window, blind, leaves or card that hides what lies behind it, lamps and surroundings alike. It faces along across × up and is itself not in the picture")]
public sealed record LampMask(Vector3 Center, [property: Description("Half its width")] Vector3 Across, [property: Description("Half its height")] Vector3 Up) {
    [Description("Goes on over the whole plane in place of its rim")] public bool Repeats { get; init; }

    [Description("A mask of a width and a height that stands at one place and faces another, upright under +z unless another direction is given")]
    public static LampMask Aimed(Vector3 from, Vector3 at, Vector2 size, Vector3 up = default) {
        EffectLamp.Face face = EffectLamp.Aimed(from, at, size, Vector3.Zero, up);
        return new(face.Center, face.Across, face.Up);
    }

    [Description("The mask carried by a frame that turns and moves it and sizes it alike along every axis")]
    public LampMask Placed(Matrix4x4 frame)
        => this with { Center = Vector3.Transform(Center, frame), Across = Vector3.TransformNormal(Across, frame), Up = Vector3.TransformNormal(Up, frame) };

    public static LampMask Of(shading_light_mask mask) => new(mask.center, mask.across, mask.up) { Repeats = mask.repeats is not 0u };

    [Description("The mask as every shader of the library reads one, a dark card until a picture is bound to it")]
    public shading_light_mask Parameters() => new() { center = Center, across = Across, up = Up, repeats = Repeats ? 1u : 0u };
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
