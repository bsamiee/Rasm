using System.Drawing;
using Rasm.Editing;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Tables;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Traversals;
using Rasm.Storage.Digests;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.Render.PostEffects;
using UnitsNet;
using Wacton.Unicolour;

namespace Rasm.RhinoCommon.Documents.Objects;

// --- [TYPES] ---------------------------------------------------------------------------

public enum LightSpace { World, Camera }

[ComplexValueObject]
[ValidationError<Fault<RhinoReason>>]
public sealed partial class ColorFilter {
    public double Red { get; }
    public double Green { get; }
    public double Blue { get; }

    public Unicolour Light => Lights.Peaked(new Unicolour(ColourSpace.RgbLinear, Red, Green, Blue));

    [MethodShape]
    public static Fin<ColorFilter> Validated(double red, double green, double blue) => TryCreate(red, green, blue, out ColorFilter? filter, out Fault<RhinoReason>? fault) ? filter : fault;

    static partial void ValidateFactoryArguments(ref Fault<RhinoReason>? validationError, ref double red, ref double green, ref double blue)
        => validationError = double.Min(red, double.Min(green, blue)) >= 0d && double.Max(red, double.Max(green, blue)) is > 0d and < double.PositiveInfinity
            ? null
            : Fault.Of(RhinoReason.OutOfRange, (red, green, blue));
}

public closed record LightShape {
    public sealed record PointLight(Point3d Location, double Radius, LightSpace Space = LightSpace.World) : LightShape;

    public sealed record SpotLight(Point3d Location, Vector3d Direction, Angle Angle, double HotSpot, double Radius, LightSpace Space = LightSpace.World) : LightShape;

    public sealed record DirectionalLight(Point3d Location, Vector3d Direction, LightSpace Space = LightSpace.World) : LightShape;

    public sealed record LinearLight(Point3d Location, Vector3d Length, Vector3d Width) : LightShape;

    public sealed record RectangularLight(Point3d Location, Vector3d Length, Vector3d Width, Vector3d Direction) : LightShape;

    public sealed record AmbientLight : LightShape;

    public Option<Point3d> Center => this switch {
        PointLight { Space: LightSpace.World } point => point.Location,
        SpotLight { Space: LightSpace.World } spot => spot.Location,
        DirectionalLight { Space: LightSpace.World } directional => directional.Location,
        LinearLight line => line.Location + line.Length / 2d,
        RectangularLight rectangle => rectangle.Location + (rectangle.Length + rectangle.Width) / 2d,
        PointLight or SpotLight or DirectionalLight or AmbientLight => None,
    };

    public Option<LightAim> Aim => Center.Bind<LightAim>(center => this switch {
        SpotLight spot => new LightAim(center, spot.Direction),
        DirectionalLight directional => new LightAim(center, directional.Direction),
        RectangularLight rectangle => new LightAim(center, rectangle.Direction),
        PointLight or LinearLight or AmbientLight => None,
    });

    public Option<(Vector3d Length, Vector3d Width)> Sides => this switch {
        LinearLight line => (line.Length, line.Width),
        RectangularLight rectangle => (rectangle.Length, rectangle.Width),
        PointLight or SpotLight or DirectionalLight or AmbientLight => None,
    };

    public bool Fades => this is not (DirectionalLight or AmbientLight);

    public LightStyle Style
        => this switch {
            PointLight point => point.Space switch { LightSpace.Camera => LightStyle.CameraPoint, LightSpace.World => LightStyle.WorldPoint },
            SpotLight spot => spot.Space switch { LightSpace.Camera => LightStyle.CameraSpot, LightSpace.World => LightStyle.WorldSpot },
            DirectionalLight directional => directional.Space switch { LightSpace.Camera => LightStyle.CameraDirectional, LightSpace.World => LightStyle.WorldDirectional },
            LinearLight => LightStyle.WorldLinear,
            RectangularLight => LightStyle.WorldRectangular,
            AmbientLight => LightStyle.Ambient,
        };

    public LightShape Translated(Vector3d offset) => this switch {
        PointLight point => point with { Location = point.Location + offset },
        SpotLight spot => spot with { Location = spot.Location + offset },
        DirectionalLight directional => directional with { Location = directional.Location + offset },
        LinearLight line => line with { Location = line.Location + offset },
        RectangularLight rectangle => rectangle with { Location = rectangle.Location + offset },
        AmbientLight => this,
    };

    public LightShape Resized(Vector3d length, Vector3d width) => this switch {
        LinearLight line => line with { Location = line.Location + (line.Length - length) / 2d, Length = length, Width = width },
        RectangularLight rectangle => rectangle with {
            Location = rectangle.Location + (rectangle.Length + rectangle.Width - length - width) / 2d,
            Length = length,
            Width = width,
        },
        PointLight or SpotLight or DirectionalLight or AmbientLight => this,
    };

    public Fin<LightShape> AimedAt(Point3d target, double tolerance)
        => from aim in Aim.ToFin(Fault.Of(RhinoReason.Unavailable, Style))
           from axis in aim.Toward(target, tolerance)
           select Reoriented(aim, axis);

    private LightShape Reoriented(LightAim aim, Line axis) => this switch {
        SpotLight spot => spot with { Direction = axis.Direction },
        DirectionalLight directional => directional with { Direction = axis.Direction },
        RectangularLight rectangle => Rotated(rectangle, Transform.Rotation(aim.Direction, axis.Direction, aim.Origin)) with { Direction = axis.Direction },
        _ => this,
    };

    private static RectangularLight Rotated(RectangularLight rectangle, Transform rotation)
        => rectangle with {
            Location = rotation * rectangle.Location,
            Length = rotation * rectangle.Length,
            Width = rotation * rectangle.Width,
        };

    public Step<Light> Written() => Step.Write<Light>(light => IO.lift(() => Write(light))) with { Holds = Some(Matches) };

    internal bool Matches(Light light) => Of(light).Exists(found => found.Exists(shape => shape == this));

    internal void Write(Light target) {
        LightStyle style = Style;
        bool keepFocus = this is SpotLight current && target.LightStyle == style && target.HotSpot == current.HotSpot;
        target.LightStyle = style;
        Action<Light, bool> apply = this switch {
            PointLight point => (light, _) => (light.Location, light.Radius) = (point.Location, point.Radius),
            SpotLight spot => (light, keepFocus) => {
                (light.Location, light.Direction, light.SpotAngleRadians, light.Radius) =
                    (spot.Location, spot.Direction, spot.Angle.Radians.ToDouble(), spot.Radius);
                Conversions.Present(!keepFocus, spot.HotSpot).Iter(focus => light.HotSpot = focus);
            },
            DirectionalLight directional => (light, _) => (light.Location, light.Direction) = (directional.Location, directional.Direction),
            LinearLight linear => (light, _) => (light.Location, light.Length, light.Width) = (linear.Location, linear.Length, linear.Width),
            RectangularLight rectangular => (light, _) => (light.Location, light.Length, light.Width, light.Direction) =
                (rectangular.Location, rectangular.Length, rectangular.Width, rectangular.Direction),
            AmbientLight => static (_, _) => { },
        };
        apply(target, keepFocus);
    }

    public static Fin<Option<LightShape>> Of(Light light)
        => Conversions.Known(light.LightStyle).Map(Option<LightShape> (style) => style switch {
            LightStyle.CameraPoint or LightStyle.WorldPoint
                => new PointLight(light.Location, light.Radius, light.CoordinateSystem is CoordinateSystem.Camera ? LightSpace.Camera : LightSpace.World),
            LightStyle.CameraSpot or LightStyle.WorldSpot => new SpotLight(
                light.Location, light.Direction, Angle.FromRadians(Quantities.Exact(light.SpotAngleRadians)),
                    light.HotSpot, light.Radius, light.CoordinateSystem is CoordinateSystem.Camera ? LightSpace.Camera : LightSpace.World),
            LightStyle.CameraDirectional or LightStyle.WorldDirectional =>
                new DirectionalLight(light.Location, light.Direction,
                    light.CoordinateSystem is CoordinateSystem.Camera ? LightSpace.Camera : LightSpace.World),
            LightStyle.WorldLinear => new LinearLight(light.Location, light.Length, light.Width),
            LightStyle.WorldRectangular => new RectangularLight(light.Location, light.Length, light.Width, light.Direction),
            LightStyle.Ambient => new AmbientLight(),
            LightStyle.None => None,
        });
}

public readonly union LightColor(Color, UnitsNet.Temperature, ColorFilter) {
    public Unicolour Light
        => this switch {
            Color diffuse => new Unicolour(ColourSpace.Rgb255, diffuse.R, diffuse.G, diffuse.B),
            UnitsNet.Temperature temperature => Lights.Peaked(new Unicolour(temperature.Kelvins.ToDouble())),
            ColorFilter filter => filter.Light,
        };

    public static LightColor Of(Unicolour light) {
        Rgb255 bytes = light.Rgb.Byte255.Clipped;
        return Color.FromArgb(bytes.R, bytes.G, bytes.B);
    }

    internal (Color Diffuse, double Gain) Emitted(float gamma) => this is Color diffuse ? (diffuse, 1d) : Lights.Emitted(Light, gamma);
}

public readonly union LightPower(Power, LuminousFlux, LuminousIntensity) {
    internal (string Key, Action<Light> Apply) Setting
        => this switch {
            Power stated => (nameof(Light.PowerWatts), light => light.PowerWatts = stated.Watts.ToDouble()),
            LuminousFlux flux => (nameof(Light.PowerLumens), light => light.PowerLumens = flux.Lumens.ToDouble()),
            LuminousIntensity intensity => (nameof(Light.PowerCandela), light => light.PowerCandela = intensity.Candela.ToDouble()),
        };

    public static Option<LightPower> Of(Light light)
        => light.PowerWatts switch {
            > 0d and var watts => Some<LightPower>(light.GetUserString(nameof(LightPower)) switch {
                nameof(Light.PowerLumens) => LuminousFlux.FromLumens(Quantities.Exact(light.PowerLumens)),
                nameof(Light.PowerCandela) => LuminousIntensity.FromCandela(Quantities.Exact(light.PowerCandela)),
                _ => Power.FromWatts(Quantities.Exact(watts)),
            }),
            _ => None,
        };

    public static Step<Light> Written(Option<LightPower> power) => Step.Write<Light>(light => IO.lift(() => Write(light, power))) with {
        Holds = Some<Func<Light, bool>>(light => Of(light) == power),
    };

    internal static Fin<Unit> Write(Light light, Option<LightPower> power) {
        Option<(string Key, Action<Light> Apply)> setting = power.Map(static held => held.Setting);
        setting.Match(Some: held => { held.Apply(light); }, None: () => { light.PowerWatts = 0d; });
        string? key = setting.Map(static held => held.Key).ValueUnsafe();
        return Fault.Unless(string.Equals(light.GetUserString(nameof(LightPower)), key, StringComparison.Ordinal)
            || light.SetUserString(nameof(LightPower), key), RhinoReason.Unwritable, nameof(LightPower));
    }
}

public sealed record LightSpec(
    Option<string> Name, bool Enabled, LightShape Shape, LightColor Color, double Intensity, Option<LightPower> Power, double ShadowIntensity, Vector3d AttenuationVector) {
    public Option<Color> Ambient { get; init; }

    public Option<Color> Specular { get; init; }

    public Option<double> SpotExponent { get; init; }

    public Option<Vector3d> PerpendicularDirection { get; init; }

    public static Fin<Option<LightSpec>> Of(Light light)
        => LightShape.Of(light).Map(found => found.Map(shape => new LightSpec(
            Conversions.Present(light.Name), light.IsEnabled, shape, light.Diffuse, light.Intensity, LightPower.Of(light), light.ShadowIntensity, light.AttenuationVector) {
            Ambient = Some(light.Ambient),
            Specular = Some(light.Specular),
            SpotExponent = shape is LightShape.SpotLight { HotSpot: 1d } ? Some(light.SpotExponent).Filter(static exponent => exponent > 0d) : None,
            PerpendicularDirection = Conversions.Present(light.PerpendicularDirection),
        }));

    public Step<Light> Written(float gamma) {
        (Color diffuse, double gain) = Color.Emitted(gamma);
        double intensity = Intensity * gain;
        return Step.Then<Light>(light => IO.lift(() => {
            (light.Diffuse, light.Name, light.IsEnabled, light.Intensity, light.ShadowIntensity, light.AttenuationVector) =
                (diffuse, Conversions.Unset(Name), Enabled, intensity, ShadowIntensity, AttenuationVector);
            Shape.Write(light);
            Ambient.Iter(value => light.Ambient = value);
            Specular.Iter(value => light.Specular = value);
            SpotExponent.Iter(value => light.SpotExponent = value);
            return LightPower.Write(light, Power).Map(_ => light);
        })) with {
            Holds = Some<Func<Light, bool>>(light =>
                light.IsEnabled == Enabled && light.Intensity == intensity && light.ShadowIntensity == ShadowIntensity &&
                light.AttenuationVector == AttenuationVector && Conversions.Present(light.Name) == Name &&
                Conversions.Same(light.Diffuse, diffuse) && Ambient.ForAll(value => Conversions.Same(light.Ambient, value)) &&
                Specular.ForAll(value => Conversions.Same(light.Specular, value)) && SpotExponent.ForAll(value => light.SpotExponent == value) &&
                LightPower.Of(light) == Power && Shape.Matches(light)),
        };
    }
}

public sealed record LightState(Guid Id, LightSpec Spec, bool Solo, string Description) {
    public bool Editable { get; init; }
    public double Watts { get; init; }
    public LengthUnit Unit { get; init; } = LengthUnit.Meters;

    internal LightState Shaped(LightShape shape) => this with { Spec = Spec with { Shape = shape } };
}

public sealed record LightAim(Point3d Origin, Vector3d Direction) {
    public static Option<LightAim> Of(Light light) => light.LightStyle switch {
        LightStyle.WorldDirectional or LightStyle.WorldSpot => Some(new LightAim(light.Location, light.Direction)),
        LightStyle.WorldRectangular => Some(new LightAim(light.Location + (light.Length + light.Width) / 2d, light.Direction)),
        _ => None,
    };

    public Fin<Line> Toward(Point3d target, double tolerance)
        => Fault.Unless(Origin.IsValid && target.IsValid && Origin.DistanceTo(target) > tolerance
            && Direction.IsValid && !Direction.IsZero, RhinoReason.Invalid, target)
            .Map(_ => new Line(Origin, target));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Lights {

    // --- [EMISSION]

    public static UInt128 AppearanceKey(Light light)
        => ContentKeys.Of(nameof(Light), key => key.Integer((int)light.LightStyle).Integer(Convert.ToInt32(light.IsEnabled))
            .Integer(light.Diffuse.ToArgb()).Integer(light.Ambient.ToArgb()).Integer(light.Specular.ToArgb())
            .Number(light.Intensity).Number(light.PowerWatts).Number(light.ShadowIntensity)
            .Number(light.Radius).Number(light.SpotAngleRadians).Number(light.HotSpot).Number(light.SpotExponent)
            .Rows(Seq(new Vector3d(light.Location), light.Direction, light.Length, light.Width, light.AttenuationVector),
                static (hash, value) => hash.Number(value.X).Number(value.Y).Number(value.Z)));

    public static Unicolour Peaked(Unicolour light) => Scaled(Scaled(light).MapToRgbGamut());

    private static Unicolour Scaled(Unicolour light)
        => double.Abs(double.MaxMagnitude(light.RgbLinear.R, double.MaxMagnitude(light.RgbLinear.G, light.RgbLinear.B))) switch {
            0d => light,
            var peak => new Unicolour(light.Configuration, ColourSpace.RgbLinear, light.RgbLinear.R / peak, light.RgbLinear.G / peak, light.RgbLinear.B / peak),
        };

    internal static (Color Diffuse, double Gain) Emitted(Unicolour light, float gamma)
        => (Color4f.ApplyGamma(new Color4f((float)light.RgbLinear.R, (float)light.RgbLinear.G, (float)light.RgbLinear.B, 1f), 1f / gamma).AsSystemColor(),
            light.Xyz.Y switch {
                > 0d and var luminance => 1d / luminance,
                _ => 1d,
            });

    public static IO<float> PreProcessGamma(RhinoDoc doc)
        => (from settings in use(() => doc.RenderSettings)
            from flow in use(() => settings.LinearWorkflow)
            let gamma = flow.PreProcessColors && flow.PreProcessGammaOn ? flow.PreProcessGamma : 1f
            from valid in IO.lift(Fault.Unless(gamma is > 0f and < float.PositiveInfinity, RhinoReason.OutOfRange, gamma))
            select gamma).Bracket().OnMainThread;

    public static IO<Option<float>> PostProcessGamma(RhinoDoc doc)
        => (from settings in use(() => doc.RenderSettings)
            from flow in use(() => settings.LinearWorkflow)
            from effects in use(Calls.Of(() => settings.PostEffects))
            from held in Scopes.Acquired(Calls.Maybe(() => effects.PostEffectDataFromId(PostEffectUuids.Gamma)))
            select Conversions.Present(flow.PostProcessGammaOn && held.Exists(static data => data.On && data.Shown), flow.PostProcessGamma)).Bracket().OnMainThread;

    // --- [READS]

    public static Option<Vector3d> PerpendicularDirection(Light light) => Conversions.Present(light.PerpendicularDirection);

    public static IO<Option<LightObject>> Default(RhinoDoc doc) => IO.lift(() => Optional(doc.Lights.DefaultLight)).OnMainThread;

    public static IO<Seq<LightState>> Read(RhinoDoc doc)
        => use(() => new LightManagerSupportClient(doc.RuntimeSerialNumber))
            .Bind(client => IO.lift(() => Conversions.Rows(doc.Lights).Filter(static row => !row.IsDeleted)
                .Traverse(row => {
                    Light light = row.LightGeometry;
                    return LightSpec.Of(light).Map(found => found.Map(spec => new LightState(row.Id, spec, client.GetLightSolo(light), client.LightDescription(light)) {
                        Editable = !row.IsReference && !row.IsLocked && row.Attributes.Space is ActiveSpace.ModelSpace,
                        Watts = light.PowerWatts,
                        Unit = doc.ModelUnits,
                    }));
                })
                .As()
                .Map(static rows => rows.Somes().Strict())))
            .Bracket()
            .OnMainThread;

    public static StateSource<Seq<LightState>> State(RhinoDoc doc)
        => new(Read(doc).Map(static lights => Seq(lights)),
            (DocumentEvents.LightsChanged.In(doc).Signal() + DocumentEvents.LayersChanged.In(doc).Signal()
                + DocumentEvents.UndoRedone.In(doc).Choose(static change => Conversions.Present(change.IsEndUndo || change.IsEndRedo, unit))).PerTurn().Signal().Feed,
            commit => from before in Read(doc)
                      from after in IO.lift(() => commit.Change(before))
                      from written in unless(before == after, Commits.Commit(doc, commit.Name, Rewritten(doc, before, after), new Redraw.AllViews()).Map(unit)).As()
                      select unit);

    public static IO<Seq<(string Slot, LightObject Light)>> Slotted(RhinoDoc doc, KeyName owner) => IO.lift(() => SlotKey(owner).Map(key => Slotted(doc, key))).OnMainThread;

    private static Seq<(string Slot, LightObject Light)> Slotted(RhinoDoc doc, string key)
        => Conversions.Rows(doc.Lights).Filter(static row => !row.IsDeleted)
            .Choose(row => Conversions.Present(row.Attributes.GetUserString(key)).Map(slot => (Slot: slot, Light: row))).Strict();

    private static Fin<string> SlotKey(KeyName owner) => Session.Product.Map(product => $"{product:N}.{owner}");

    // --- [WRITES]

    public static Step<Light> SpotExponent(double exponent)
        => Step.Write<Light>(light => IO.lift(() => Fault.Unless(exponent is >= 0d and <= 128d, RhinoReason.OutOfRange, exponent).Map(_ => {
            light.SpotExponent = exponent;
            return unit;
        }))) with { Holds = Some<Func<Light, bool>>(light => light.SpotExponent == exponent) };

    public static IO<Unit> Solo(RhinoDoc doc, Guid id, bool enabled)
        => (from row in Editable(doc, id)
            from client in use(() => new LightManagerSupportClient(doc.RuntimeSerialNumber))
            let light = row.LightGeometry
            let active = client.LightsInSoloStorage() > 0 && client.GetLightSolo(light)
            from set in active == enabled
                ? unitIO
                : EditTransaction.Recorded(Calls.Accepted(() => client.SetLightSolo(light, enabled)), _ => Solo(doc, id, active))
            select unit).Bracket().OnMainThread;

    public static IO<LightObject> Editable(RhinoDoc doc, Guid id)
        => IO.lift(() => Conversions.Present(doc.Lights.Find(id, ignoreDeleted: true))
            .Bind(index => Optional(doc.Lights.FindIndex(index)))
            .Filter(static row => !row.IsDeleted && !row.IsReference && !row.IsLocked && row.Attributes.Space is ActiveSpace.ModelSpace)
            .ToFin(Fault.Of(RhinoReason.Unwritable, id))).OnMainThread;

    public static IO<RowChanges> Edit(RhinoDoc doc, Guid id, Step<Light> change)
        => Commits.Commit(doc, nameof(Edit), Editable(doc, id).Bind(row => Edited(doc, row, change)), new Redraw.Silent())
            .Map(static committed => committed.Value)
            .OnMainThread;

    public static IO<RowChanges> AimAt(RhinoDoc doc, Guid id, Point3d target)
        => EditShape(doc, id, current => current.AimedAt(target, doc.ModelAbsoluteTolerance));

    public static IO<RowChanges> EditShape(RhinoDoc doc, Guid id, Func<LightShape, Fin<LightShape>> change)
        => Commits.Commit(doc, nameof(EditShape),
            from row in Editable(doc, id)
            from current in IO.lift(() => LightShape.Of(row.LightGeometry).Bind(found => found.ToFin(Fault.Of(RhinoReason.Unavailable, id))))
            from next in IO.lift(() => change(current))
            from edited in Edited(doc, row, next.Written())
            select edited, new Redraw.Silent()).Map(static committed => committed.Value).OnMainThread;

    public static IO<Guid> Duplicate(RhinoDoc doc, Guid id, Step<Light> change)
        => Commits.Commit(doc, nameof(Duplicate),
            (from row in Editable(doc, id)
             from light in use(row.DuplicateLightGeometry)
             from attributes in use(doc.CreateDefaultAttributes)
             from copied in Scopes.Retained(light, change.Run(light))
             from prepared in IO.lift(() => (attributes.LayerIndex, copied.Id) = (row.Attributes.LayerIndex, Guid.Empty))
             from added in Inserted(doc, copied, attributes)
             select added.Id).Bracket(),
            new Redraw.Silent()).Map(static committed => committed.Value).OnMainThread;

    public static IO<Unit> Remove(RhinoDoc doc, Guid id)
        => Commits.Commit(doc, nameof(Remove),
            Editable(doc, id).Bind(row => Deleted(doc, row)),
            new Redraw.Silent()).Map(static _ => unit).OnMainThread;

    public static IO<Unit> Undelete(RhinoDoc doc, int index)
        => Commits.Commit(doc, nameof(Undelete), Undeleted(doc, index), new Redraw.Silent())
            .Map(static _ => unit)
            .OnMainThread;

    public static IO<Unit> Undelete(RhinoDoc doc, Guid id)
        => Commits.Commit(doc, nameof(Undelete),
            IO.lift(() => Conversions.Present(doc.Lights.Find(id, ignoreDeleted: false)).ToFin(Fault.Of(RhinoReason.Missing, id)))
                .Bind(index => Undeleted(doc, index)),
            new Redraw.Silent()).Map(static _ => unit).OnMainThread;

    public static IO<Guid> Put(RhinoDoc doc, Option<Guid> id, LightSpec spec, Option<ObjectAttributes> attributes = default)
        => Commits.Commit(doc, nameof(Put),
            from gamma in PreProcessGamma(doc)
            let written = spec.Written(gamma)
            from placed in id.Match(
                Some: held =>
                    from row in IO.lift(()
                        => Conversions.Present(doc.Lights.Find(held, ignoreDeleted: true)).Map(index => doc.Lights[index]).ToFin(Fault.Of(RhinoReason.Missing, held)))
                    from edited in Edited(doc, row, written)
                    from styled in attributes.Traverse(style =>
                        EditTransaction.Keep(doc, [held]) >> Calls.Accepted(() => doc.Objects.ModifyAttributes(held, style, quiet: true))).As()
                    select held,
                None: () => Added(doc, written, attributes).Map(static added => added.Id))
            select placed, new Redraw.Silent()).Map(static committed => committed.Value).OnMainThread;

    public static IO<(RowChanges Changes, Seq<Guid> Members)> Reconcile(RhinoDoc doc, KeyName owner, Seq<(string Slot, LightSpec Spec)> lights)
        => Commits.Commit(doc, nameof(Reconcile),
            from gamma in PreProcessGamma(doc)
            from key in IO.lift(() => SlotKey(owner))
            let held = Slotted(doc, key)
            from plan in IO.lift(() => RowPlan.Of(held, lights, static row => row.Slot, static light => light.Slot, StringComparer.Ordinal, Some(Prune.Delete)))
            let retained = plan.Choose(static step => step is RowPlan<(string Slot, LightObject Light), (string Slot, LightSpec Spec)>.Change change
                ? Some(change.Row.Light.Id) : None).Strict()
            from changes in plan.MapM(step => step switch {
                RowPlan<(string Slot, LightObject Light), (string Slot, LightSpec Spec)>.Create create =>
                    (from attributes in use(doc.CreateDefaultAttributes)
                     from keyed in IO.lift(() => Fault.Unless(attributes.SetUserString(key, create.Spec.Slot), RhinoReason.Unwritable, create.Spec.Slot))
                     from added in Added(doc, create.Spec.Spec.Written(gamma), Some(attributes))
                     select new RowChanges { Created = [ComponentIdentity.Of(added)] }).Bracket(),
                RowPlan<(string Slot, LightObject Light), (string Slot, LightSpec Spec)>.Change change =>
                    Edited(doc, change.Row.Light, change.Spec.Spec.Written(gamma)),
                RowPlan<(string Slot, LightObject Light), (string Slot, LightSpec Spec)>.Remove remove =>
                    from identity in IO.lift(() => ComponentIdentity.Of(remove.Row.Light))
                    from removed in Deleted(doc, remove.Row.Light)
                    select new RowChanges { Removed = [identity] },
                RowPlan<(string Slot, LightObject Light), (string Slot, LightSpec Spec)>.Order => IO.pure(new RowChanges()),
            })
            let result = RowChanges.All(changes)
            select (result, retained + result.Created.Map(static item => item.Id)),
            new Redraw.Silent()).Map(static committed => committed.Value).OnMainThread;

    private static IO<Unit> Rewritten(RhinoDoc doc, Seq<LightState> before, Seq<LightState> after) {
        HashMap<Guid, LightState> held = toHashMap(before.Map(static light => (light.Id, light)));
        return before.Map(static light => light.Id).Filter(id => !after.Exists(light => light.Id == id)).IterM(id => Remove(doc, id))
            >> after.Map(light => (Old: held.Find(light.Id), New: light)).Filter(static row => row.Old != Some(row.New)).IterM(row =>
                from kept in row.Old.Traverse(old => Editable(doc, old.Id).Map(static light => light.Id)).As()
                from id in kept.Filter(_ => row.Old.Exists(old => old.Spec == row.New.Spec)).Match(Some: IO.pure, None: () => Put(doc, kept, row.New.Spec))
                from isolated in when(row.New.Solo != row.Old.Exists(static old => old.Solo), Solo(doc, id, row.New.Solo)).As()
                select unit);
    }

    private static IO<LightObject> Added(RhinoDoc doc, Step<Light> written, Option<ObjectAttributes> attributes)
        => (from staged in use(static () => new Light())
            from light in written.Run(staged)
            from added in Inserted(doc, light, attributes.ValueUnsafe())
            select added).Bracket();

    private static IO<LightObject> Inserted(RhinoDoc doc, Light light, ObjectAttributes? attributes)
        => EditTransaction.Created(
                IO.lift(() => Conversions.Present(doc.Lights.Add(light, attributes)).ToFin(Fault.Of(RhinoReason.Declined, light.LightStyle))),
                index => Calls.Accepted(() => doc.Lights.Delete(index, quiet: true)))
            .Map(index => doc.Lights[index]);

    private static IO<Unit> Deleted(RhinoDoc doc, LightObject row) {
        (Guid id, int index) = (row.Id, row.Index);
        return EditTransaction.Recorded(
            IO.lift(() => Fault.Unless(doc.Lights.Delete(row), RhinoReason.Declined, id)), _ => Calls.Accepted(() => doc.Lights.Undelete(index)));
    }

    private static IO<Unit> Undeleted(RhinoDoc doc, int index)
        => EditTransaction.Recorded(Calls.Accepted(() => doc.Lights.Undelete(index)), _ => Calls.Accepted(() => doc.Lights.Delete(index, quiet: true)));

    private static IO<RowChanges> Edited(RhinoDoc doc, LightObject row, Step<Light> written)
        => (from live in IO.lift(() => row.LightGeometry)
            let identity = ComponentIdentity.Of(row)
            let index = row.Index
            from staged in Scopes.Retained(live, EditStage.Geometry<Light>().Apply(live, [written]))
            from changes in ReferenceEquals(live, staged)
                ? IO.pure(new RowChanges())
                : EditTransaction.Recorded(Scopes.Acquired(IO.lift(row.DuplicateLightGeometry)), Modified(doc, index, staged), (prior, _) => Modified(doc, index, prior))
                    .Map(_ => new RowChanges { Changed = [identity] })
            select changes).Bracket();

    private static IO<Unit> Modified(RhinoDoc doc, int index, Light light)
        => IO.lift(() => Fault.Unless(doc.Lights.Modify(index, light), RhinoReason.Declined, light.Id));
}
