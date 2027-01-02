using System.ComponentModel.DataAnnotations;
using System.Numerics;
using Rasm.Editing.Properties;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Shading;
using UnitsNet;

namespace Rasm.Imaging.Effects;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record EffectLamp {
    public sealed record Distant(Vector3 Direction, Vector3 Radiance) : EffectLamp {
        public Angle Radius { get; init; } = Angle.FromDegrees(0.2665d);
        private double Projection => double.Pow(double.Sin((double)Radius.Radians), 2d);
        public Vector3 Irradiance => Radiance * (float)(double.Pi * Projection);
        public Vector3 OnWhite => Radiance * (float)Projection;
    }

    public sealed record Sphere(Vector3 Center, UnitsNet.Length Radius, Vector3 Radiance) : EffectLamp;

    public sealed record Face(
        Vector3 Center, Vector3 Across, Vector3 Up, Vector3 Radiance) : EffectLamp {
        public bool Round { get; init; }

        [Range(0d, 1024d)][Usual(0d, 16d)] public float Focus { get; init; }

        [Range(-1d, 0.5d)] public float Edge { get; init; }

        [Range(-1d, 1d)] public float Fade { get; init; }

        public Option<Angle> Beam { get; init; }

        [Range(0d, 1d)] public float Blend { get; init; } = 0.15f;
    }

    public sealed record Tube(Vector3 Start, Vector3 End, UnitsNet.Length Radius, Vector3 Radiance) : EffectLamp;

    internal Vector4 Middle
        => this switch {
            Distant { Direction: var direction } => new(direction, 0f),
            Sphere { Center: var center } => new(center, 1f),
            Face { Center: var center } => new(center, 1f),
            Tube { Start: var start, End: var end } => new((start + end) / 2f, 1f),
        };

    public static EffectLamp Facing(Vector3 direction, Vector3 irradiance, Angle radius)
        => Of(ShadingTypes.shading_light_facing(shading_light_shape.distant, direction, (float)radius.Radians, irradiance));

    public static EffectLamp Facing(Vector3 center, Vector3 irradiance, UnitsNet.Length radius)
        => Of(ShadingTypes.shading_light_facing(shading_light_shape.sphere, center, (float)radius.Meters, irradiance));

    public static Face Aimed(Vector3 from, Vector3 at, Vector2 size, Vector3 radiance, Vector3 up = default) {
        Vector3 facing = Vector3.Normalize(at - from);
        Vector3 upright = Seq(up == default ? Vector3.UnitZ : Vector3.Normalize(up), Vector3.UnitY).Find(axis => float.Abs(Vector3.Dot(axis, facing)) < 0.999f).IfNone(Vector3.UnitX);
        Vector3 right = Vector3.Normalize(Vector3.Cross(upright, facing));
        return new(from, 0.5f * size.X * right, 0.5f * size.Y * Vector3.Cross(facing, right), radiance);
    }

    public EffectLamp Placed(Matrix4x4 frame) {
        return this switch {
            Distant sun => sun with { Direction = Vector3.TransformNormal(sun.Direction, frame) },
            Sphere globe => globe with { Center = Vector3.Transform(globe.Center, frame), Radius = Sized(globe.Radius) },
            Face face => face with { Center = Vector3.Transform(face.Center, frame), Across = Vector3.TransformNormal(face.Across, frame), Up = Vector3.TransformNormal(face.Up, frame) },
            Tube tube => tube with { Start = Vector3.Transform(tube.Start, frame), End = Vector3.Transform(tube.End, frame), Radius = Sized(tube.Radius) },
        };

        UnitsNet.Length Sized(UnitsNet.Length side) => UnitsNet.Length.FromMeters(Vector3.TransformNormal(Vector3.UnitX, frame).Length() * (float)side.Meters);
    }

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

    public shading_light Parameters()
        => this switch {
            Distant sun => new() { shape = shading_light_shape.distant, center = Vector3.Normalize(sun.Direction), angular_radius = (float)sun.Radius.Radians, radiance = sun.Radiance },
            Sphere globe => new() { shape = shading_light_shape.sphere, center = globe.Center, across = (float)globe.Radius.Meters * Vector3.UnitX, radiance = globe.Radiance },
            Face face => new() {
                shape = face.Round ? shading_light_shape.ellipse : shading_light_shape.rectangle, center = face.Center, across = face.Across, up = face.Up,
                focus = face.Focus, edge = face.Edge, fade = face.Fade, radiance = face.Radiance, beam = face.Beam.Map(static beam => (float)beam.Radians).IfNone(0f), blend = face.Blend,
            },
            Tube tube when tube.Start == tube.End => new Sphere(tube.Start, tube.Radius, tube.Radiance).Parameters(),
            Tube { End: var end, Start: var start } tube => new() {
                shape = shading_light_shape.tube, center = (start + end) / 2f, across = (end - start) / 2f, radiance = tube.Radiance,
                up = (float)tube.Radius.Meters * Vector3.Normalize(Vector3.Cross(end - start, float.Abs(end.Y - start.Y) < 0.9f * Vector3.Distance(start, end) ? Vector3.UnitY : Vector3.UnitX)),
            },
        };
}

public sealed record LampMask(Vector3 Center, Vector3 Across, Vector3 Up) {
    public bool Repeats { get; init; }

    public static LampMask Aimed(Vector3 from, Vector3 at, Vector2 size, Vector3 up = default) {
        EffectLamp.Face face = EffectLamp.Aimed(from, at, size, Vector3.Zero, up);
        return new(face.Center, face.Across, face.Up);
    }

    public LampMask Placed(Matrix4x4 frame)
        => this with { Center = Vector3.Transform(Center, frame), Across = Vector3.TransformNormal(Across, frame), Up = Vector3.TransformNormal(Up, frame) };

    public static LampMask Of(shading_light_mask mask) => new(mask.center, mask.across, mask.up) { Repeats = mask.repeats is not 0u };

    public shading_light_mask Parameters() => new() { center = Center, across = Across, up = Up, repeats = Repeats ? 1u : 0u };
}

public closed record LampPlace {
    public sealed record Sun : LampPlace;

    public sealed record Light(Guid Id) : LampPlace;

    public sealed record At(Vector3 Position) : LampPlace;

    public sealed record Toward(Vector3 Direction) : LampPlace;

    public sealed record Headlight : LampPlace {
        public Angle Azimuth { get; init; } = Angle.FromDegrees(38);
        public Angle Elevation { get; init; } = Angle.FromDegrees(28);
    }

    public sealed record Seen(Vector2 Share) : LampPlace;

    public sealed record Shaped(EffectLamp Lamp) : LampPlace;

    public EffectNeeds Needs => this is Light { Id: var id } ? new() { Lights = [id] } : EffectNeeds.None;

    internal Fin<Option<LampPlace>> In(EffectContext context) {
        return this switch {
            Sun => context.Lights.ToFin(Fault.Of(ImagingReason.Missing, this)).Map(static lights => lights.Sun.Map(Standing)),
            Light { Id: var id } => context.Light(id).Map(static target => Some(Standing(target))),
            At or Toward or Headlight or Seen or Shaped => Some(this),
        };

        static LampPlace Standing(Vector4 target) => target.W > 0f ? new At(target.AsVector3()) : new Toward(target.AsVector3());
    }

    public Option<Vector4> From(Camera camera) {
        return this switch {
            Sun or Light => None,
            At { Position: var position } => new Vector4(position, 1f),
            Toward { Direction: var direction } => Standing(new(direction, 0f)),
            Shaped { Lamp.Middle: var middle } => Standing(middle),
            Headlight turned => Turned(Vector3.Transform(Vector3.UnitZ, Quaternion.CreateFromYawPitchRoll((float)turned.Azimuth.Radians, -(float)turned.Elevation.Radians, 0f))),
            Seen { Share: var share } => Standing(Turned(ShadingTypes.shading_camera_direction(camera.Lens.Parameters(),
                share * new Vector2(camera.Lens.Extent.Width, camera.Lens.Extent.Height)))),
        };

        static Option<Vector4> Standing(Vector4 place) => Some(place).Filter(static held => held.LengthSquared() is > 0f and < float.PositiveInfinity);

        Vector4 Turned(Vector3 way) => new(Vector3.TransformNormal(way, camera.ViewToWorld), 0f);
    }
}
