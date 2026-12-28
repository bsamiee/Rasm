using System.ComponentModel;
using System.Drawing;
using System.Globalization;
using System.Numerics;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using System.Text.Json;
using CommunityToolkit.HighPerformance;
using Metal;
using Rasm.Editing.Values;
using Rasm.Imaging;
using Rasm.Imaging.Analysis;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Masks;
using Rasm.Imaging.Patterns;
using Rasm.Imaging.Pixels;
using Rasm.Metal;
using Rasm.Metal.Textures;
using Rasm.RhinoCommon.Display.Cameras;
using Rasm.RhinoCommon.Display.Capture;
using Rasm.RhinoCommon.Display.Drawing;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Frames;
using Rasm.RhinoCommon.Render.PostEffects;
using Rasm.RhinoCommon.Widgets;
using Rasm.RhinoCommon.Widgets.Drawing;
using Rasm.RhinoCommon.Widgets.Pictures;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Geometry.Intersect;
using Rhino.Render;
using Rhino.Render.PostEffects;
using UnitsNet;

namespace Rasm.RhinoCommon.Imaging;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>]
public sealed partial class RenderGuide {
    public static readonly RenderGuide Depth = new(nameof(Depth), PlaneRole.Depth, RenderWindow.StandardChannels.DistanceFromCamera);
    public static readonly RenderGuide Normal = new(nameof(Normal), PlaneRole.Normal, RenderWindow.StandardChannels.NormalXYZ);
    public static readonly RenderGuide Albedo = new(nameof(Albedo), PlaneRole.Albedo, RenderWindow.StandardChannels.AlbedoRGB);
    public static readonly RenderGuide ObjectId = new(nameof(ObjectId), PlaneRole.ObjectId, RenderWindow.StandardChannels.ObjectIds);
    public static readonly RenderGuide MaterialId = new(nameof(MaterialId), PlaneRole.MaterialId, RenderWindow.StandardChannels.MaterialIds);

    public PlaneRole Plane { get; }
    public RenderChannel.Standard Channel { get; }

    private RenderGuide(string name, PlaneRole plane, RenderWindow.StandardChannels channel)
        : this(JsonNamingPolicy.KebabCaseLower.ConvertName(name), plane, new RenderChannel.Standard(channel)) { }

    public static Option<RenderGuide> For(PlaneRole plane) => toSeq(Items).Find(guide => guide.Plane == plane);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class FrameImaging {
    internal static IO<PixelFrame> Subject(PixelFrame light)
        => OperatingSystem.IsMacOSVersionAtLeast(26) ? ForegroundMask.Read(light) : IO.fail<PixelFrame>(Fault.Of(RhinoReason.Unsupported, nameof(ForegroundMask)));

    public static PixelContent Light(Gamut working) => new PixelContent.Colors(AlphaConvention.Associated, ColorEncoding.Linear(working));

    // --- [FRAMES]

    extension(IRenderedFrame frame) {
        [Description("Gamut the light was saved or captured in, none for one Rhino still holds")]
        public Option<Gamut> Working => frame.Source switch { FrameSource source => source.Working, FrameArchive archive => archive.Working, _ => None };

        [Description("Part of a channel, placed where it lies in the whole picture")]
        public IO<PixelFrame> Plane(RenderChannel.Standard channel, PixelContent content, Option<Rectangle> region = default)
            => from size in frame.Size
               from area in IO.lift(RenderRegion.Within(size, region))
               from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
               from part in IO.lift(PixelExtent.Validated(area.Width, area.Height))
               from read in frame switch {
                   FrameSource source => IO.lift(source.Plane(channel.Channel).Map(plane => area == plane.Window ? plane.As(content)
                       : new PixelFrame(area.Location, part, extent, content, pixels => plane.View.Span.Slice(area.Y, area.X, area.Height, area.Width)
                           .CopyTo(MemoryMarshal.Cast<float, Vector4>(pixels))))),
                   FrameArchive archive => archive.Plane(channel, area).Map(plane => plane.As(content)),
                   RenderFrame live => live.Read(channel.Channel, area, fill => new PixelFrame(area.Location, part, extent, content, fill)),
                   _ => from pixels in frame.Read(channel.Channel, area)
                        from aligned in guard<Error>(pixels.Height == area.Height && pixels.Width == 4 * area.Width,
                            () => Fault.Of(RhinoReason.Mismatched, (channel, area, pixels.Width, pixels.Height)))
                        select new PixelFrame(area.Location, part, extent, content, block => pixels.Span.CopyTo(block)),
               }
               select read;

        internal IO<Memory2D<float>> Samples(RenderWindow.StandardChannels channel, Option<Rectangle> region)
            => frame.Plane(new RenderChannel.Standard(channel), new PixelContent.Values(), region)
                .Map(static plane => new Memory2D<float>(plane.Block.ToArray(), plane.Size.Height, 4 * plane.Size.Width));

        [Description("A channel read a part at a time")]
        public IO<PixelReader> Stream(RenderChannel.Standard channel, PixelContent content)
            => from size in frame.Size
               from extent in IO.lift(PixelExtent.Validated(size.Width, size.Height))
               select PixelReader.Declared(extent, content) with { Read = region => frame.Plane(channel, content, region) };
    }

    // --- [VIEWS]

    extension(PixelView view) {
        [SupportedOSPlatform("macos")]
        public Fin<TextureLease> Upload(TexturePool textures)
            => PixelExtent.Validated(view.Size.Width, view.Size.Height) switch {
                Fin<PixelExtent>.Succ(var extent) => textures.Leased(new TextureShape(extent, view.Format.Map(
                    rgba32f: MTLPixelFormat.RGBA32Float, rgba16f: MTLPixelFormat.RGBA16Float,
                    rgba8: MTLPixelFormat.RGBA8Unorm, bgra8: MTLPixelFormat.BGRA8Unorm), MTLTextureUsage.ShaderRead),
                    view.Bytes.AsSpan2D(0, extent.Height, view.Row(0).Length, view.Stride - view.Row(0).Length), view.BottomUp),
                _ => Fault.Of(ImagingReason.Range, view.Size),
            };
    }

    extension(CameraView view) {
        public Fin<Camera> Imaging {
            get {
                CameraView metric = view.In(LengthUnit.Meters);
                Rectangle3d sheet = metric.SheetAt(1d);
                Vector2 center = new((float)sheet.X.Mid, (float)sheet.Y.Mid);
                Vector2 size = new((float)sheet.X.Length, (float)sheet.Y.Length);
                return from toWorld in metric.Map(CoordinateSystem.Camera, CoordinateSystem.World)
                       from extent in PixelExtent.Validated(metric.Pixels.Width, metric.Pixels.Height)
                       let signs = Vector2.CopySign(Vector2.One, size)
                       from window in ViewWindow.Validated(center * signs, size * signs)
                       let lens = metric.Lens is CameraLens.Parallel ? (LensProjection)new LensProjection.Orthographic(extent, window) : new LensProjection.Rectilinear(extent, window)
                       from focus in metric.Blur.Filter(static blur => blur.Mode is ViewInfoFocalBlurModes.Manual)
                           .Traverse(blur => metric.Lens.FocalLength.Traverse(length =>
                               new LensFocus { FocalLength = length, Distance = UnitsNet.Length.FromMeters(blur.Distance), FNumber = (float)blur.Aperture }.On(lens).Focusing).As())
                           .As().Map(static found => found.Bind(static value => value))
                       let basis = MemoryMarshal.Cast<float, Matrix4x4>(toWorld.ToFloatArray(rowDominant: false))[0]
                       select new Camera(Matrix4x4.CreateScale(signs.X, signs.Y, 1f) * basis, lens, focus);
            }
        }
    }

    extension(ViewTile tile) {
        [Description("Light of the tile where it lies in the whole picture, with the samples a renderer took")]
        [SupportedOSPlatform("macos")]
        public IO<(PixelFrame Frame, Option<int> Samples)> Frame(Gamut gamut)
            => from size in IO.lift(PixelExtent.Validated(tile.Area.Width, tile.Area.Height))
               from extent in IO.lift(PixelExtent.Validated(tile.FrameSize.Width, tile.FrameSize.Height))
               from read in tile.Light(static (light, samples) => (Light: light.ToArray(), Samples: samples))
               select (new PixelFrame(tile.Area.Location, size, extent, Light(gamut),
                   block => read.Light.AsSpan().CopyTo(MemoryMarshal.Cast<float, Vector4>(block))), read.Samples);
    }

    // --- [EFFECTS]

    extension(EffectChain stack) {
        public Seq<RenderGuide> Guides => stack.Needs.RequestedGuides.Choose(RenderGuide.For).Strict();
        public Seq<RenderChannel> Channels => stack.Guides.Map<RenderChannel>(static guide => guide.Channel);
        internal bool Runs => stack.Effects.Exists(static effect => effect.Runs) || stack.Unread.Exists(static effect => effect.Runs);
    }

    extension(PipelinePosition position) {
        internal bool Forms => position.Stage is not PostEffectType.Early || position.ToneMapper == Some(PostEffectUuids.ToneMapper_Clamp);

        internal Fin<EffectChain> Sliced(EffectChain stack) {
            EffectStage from = position.Stage is PostEffectType.Late ? EffectStage.Display : EffectStage.SceneLight;
            EffectStage through = position.Forms ? EffectStage.Display : EffectStage.SceneLight;
            Seq<Effect> held = stack.Effects.Filter(effect => effect.Kind.Stage >= from && effect.Kind.Stage <= through).Strict();
            return held.Count == stack.Effects.Count ? stack : EffectChain.Validated(held, stack.Unread);
        }

        internal Fin<EffectContext> Entered(EffectContext context)
            => Signal(position.Applied).Map(applied => applied.Match(
                Some: signal => context with { Signal = signal, DisplayReferred = true },
                None: () => context with { DisplayReferred = position.Stage is PostEffectType.Late }));

        internal Fin<Picture> Left(EffectGraph graph)
            => (Signal(position.Applied), Signal(position.Pending)).Apply((applied, pending) => applied.Match(
                Some: signal => graph.Root.Converted(graph.Context.Encoding, graph.Context.Encoding with { Transfer = signal }),
                None: () => pending.Filter(_ => graph.Context.Signal is not Transfer.Linear)
                    .Fold(graph.Root, static Picture (root, gamma) => new Picture.Transformed(root, gamma.Decode)))).As();
    }

    private static Fin<Option<Transfer.Gamma>> Signal(Option<float> gamma) => gamma.Traverse(static exponent => Transfer.Gamma.Of(exponent)).As();

}

public static class SceneImaging {
    // --- [LIGHTS]

    extension(LightingSetup setup) {
        [Description("Lights of a model that light a subject as the setup does, the sun of a clear day, the slope and the rim among them. A graded sky becomes even light. Cards are refused, as a model has no light that holds others back")]
        public Fin<Seq<RigLight>> Lights => Fault.Unless(setup.Cards.IsEmpty, RhinoReason.Unsupported, nameof(LightingSetup.Cards)).Bind(_ => Standing(setup.Plain));

        [Description("Setup of the lights that stand around a subject, whose colors a model holds by a gamma. Each keeps its direction, its distance, the angle it covers and its light on the subject. A light without the name of a role is an accent")]
        public static LightingSetup Around(Seq<RigLight> lights, float gamma)
            => LightingSetup.Unlit with {
                Sky = lights.Find(static light => light.Emitter is RigEmitter.AmbientLight).Map(light => Seen(light, gamma) switch {
                    var (gel, brightness) => LightSky.Even with { Level = brightness, Gel = gel },
                }).IfNone(LightSky.None),
                Lamps = lights.Choose(light => Lamp(light).Map(lamp => Seen(light, gamma) switch {
                    var (gel, brightness) => lamp with {
                        Role = toSeq(Enum.GetValues<LightRigRole>()).Find(role => string.Equals(role.ToString(), light.Name, StringComparison.Ordinal)).IfNone(LightRigRole.Accent),
                        Azimuth = light.Azimuth,
                        Elevation = light.Elevation,
                        Distance = (float)light.Distance,
                        Size = UnitMath.Max(light.Size, LightRigLamp.Sun.Size),
                        Stops = float.Log2(brightness),
                        Gel = gel,
                    },
                })).Filter(static lamp => float.IsFinite(lamp.Stops)).Strict(),
            };
    }

    private static Fin<Seq<RigLight>> Standing(LightingSetup plain)
        => (plain.Lamps.Map(static (lamp, index) => Colored(lamp.Temperature, lamp.Gel, lamp.Light).Bind(color => Lit(lamp, index, color)))
            + (plain.Sky.Level > 0f
                ? Seq(Colored(plain.Sky.Temperature, plain.Sky.Gel, plain.Sky.Light).Map(color => new RigLight(nameof(LightingSetup.Sky), nameof(LightingSetup.Sky), new RigEmitter.AmbientLight(),
                    Angle.Zero, Angle.Zero, 0d, Angle.Zero, double.Log2(plain.Sky.Level), color, Light.ConstantAttenuationVector)))
                : [])).Traverse(identity).As();

    private static Fin<RigLight> Lit(LightRigLamp lamp, int index, LightColor color) {
        Fin<RigEmitter> emitter = lamp.Shape switch {
            LampShape.Distant => new RigEmitter.DirectionalLight(),
            LampShape.Tube => new RigEmitter.LinearLight(Angle.FromRadians(2d * double.Atan(double.Tan((double)lamp.Size.Radians / 2d) / lamp.Aspect))),
            LampShape.Rectangle or LampShape.Ellipse or LampShape.Sphere when lamp.Coned => new RigEmitter.SpotLight(lamp.Beam / 2, 1d - lamp.Blend),
            LampShape.Rectangle or LampShape.Ellipse => new RigEmitter.RectangularLight(lamp.Aspect),
            LampShape.Sphere => new RigEmitter.PointLight(),
            _ => Fault.Of(RhinoReason.Unsupported, lamp.Shape),
        };
        return emitter.Map(source => new RigLight(string.Create(CultureInfo.InvariantCulture, $"{lamp.Role}{index}"), lamp.Role.ToString(), source, lamp.Azimuth, lamp.Elevation, lamp.Distance, lamp.Size, lamp.Stops, color,
            source is RigEmitter.DirectionalLight ? Light.ConstantAttenuationVector : Light.InverseSquaredAttenuationVector));
    }

    private static Option<LightRigLamp> Lamp(RigLight light)
        => light.Emitter switch {
            RigEmitter.PointLight => LightRigLamp.Bulb,
            RigEmitter.SpotLight spot => LightRigLamp.Spot with { Beam = 2 * spot.Angle, Blend = (float)(1d - spot.HotSpot) },
            RigEmitter.RectangularLight face => LightRigLamp.SquareSoftbox with { Aspect = (float)face.Aspect },
            RigEmitter.LinearLight line => LightRigLamp.Tube with { Aspect = (float)(double.Tan((double)light.Size.Radians / 2d) / double.Tan((double)line.Width.Radians / 2d)) },
            RigEmitter.DirectionalLight => LightRigLamp.Sun,
            RigEmitter.AmbientLight => None,
        };

    private static (LightGel Gel, float Brightness) Seen(RigLight light, float gamma) {
        Vector3 color = light.Color switch {
            Color diffuse => Color4f.ApplyGamma(new Color4f(diffuse), gamma) switch { var linear => new Vector3(linear.R, linear.G, linear.B) },
            UnitsNet.Temperature or ColorFilter => Gamut.StandardRgb.Linear(light.Color.Light) switch { var linear => new Vector3(linear.X, linear.Y, linear.Z) },
        };
        return (LightGel.Of(color), (float)double.Exp2(light.Stops) * (light.Color is Color ? Vector3.Dot(Gamut.StandardRgb.Luminance, color) : 1f));
    }

    private static Fin<LightColor> Colored(UnitsNet.Temperature body, LightGel gel, Vector3 light)
        => body.Kelvins > 0d && gel.Light == Vector3.One ? Fin.Succ<LightColor>(body) : ColorFilter.Validated(light.X, light.Y, light.Z).Map<LightColor>(static held => held);

    // --- [CONTOURS]

    extension(Rectangle3d sheet) {
        public Widget Contour(PixelExtent extent, DistanceField.Placed boundary, WidgetStyle? style = null, Option<UnitRect> clip = default) {
            Rectangle3d region = clip.Map(area => sheet.Cropped(area)).IfNone(sheet);
            Rhino.Geometry.Plane plane = sheet.Plane with { Origin = sheet.PointAt(0d, 1d) };
            Transform mapped = Transform.PlaneToPlane(Rhino.Geometry.Plane.WorldXY, plane)
                * Transform.Scale(Rhino.Geometry.Plane.WorldXY, sheet.Width / extent.Width, -sheet.Height / extent.Height, 1d);
            return region is not { IsValid: true, Width: > 0d, Height: > 0d } ? Widget.Empty : new WidgetPart(new Primitive.Built((mapped, boundary, region), conditions => IO.lift(() =>
                Contours(boundary, mapped, region, conditions.Tolerances.Absolute)))) {
                Role = WidgetRole.Line, Style = style ?? WidgetStyle.Empty,
            };
        }
    }

    private static Seq<GeometryBase> Contours(DistanceField field, Transform transform, Rectangle3d region, double tolerance)
        => field switch {
            DistanceField.Placed placed => Contours(placed.Field, transform * Transform.Translation(placed.Center.X, placed.Center.Y, 0d)
                * Transform.Rotation((double)placed.Rotation.Radians, Vector3d.ZAxis, Point3d.Origin), region, tolerance),
            DistanceField.Inverted inverted => Contours(inverted.Field, transform, region, tolerance),
            DistanceField.Joined { Amount: 0f } morph when morph.Operation == ShapeOperation.Morph => Contours(morph.First, transform, region, tolerance),
            DistanceField.Joined { Amount: 1f } morph when morph.Operation == ShapeOperation.Morph => Contours(morph.Second, transform, region, tolerance),
            _ => Curves(field).Bind(make => {
                using Curve? source = make();
                bool deformable = source is { IsDeformable: true };
                using NurbsCurve? converted = deformable ? null : source?.ToNurbsCurve();
                return (deformable ? source : converted) is { IsClosed: true, IsValid: true } curve && curve.Transform(transform)
                    ? Clipped(curve, region, tolerance) : Seq<GeometryBase>();
            }).Strict(),
        };

    private static Seq<Func<Curve?>> Curves(DistanceField field)
        => field switch {
            DistanceField.Shape({ Exponent: 2f } shape, var half) when shape.Kind == ShapeKind.Ellipse => [() => new Ellipse(Rhino.Geometry.Plane.WorldXY, half.X, half.Y).ToNurbsCurve()],
            DistanceField.Shape({ Exponent: 1f } shape, var half) when shape.Kind == ShapeKind.Ellipse => [
                () => new PolylineCurve([new Point3d(half.X, 0d, 0d), new Point3d(0d, half.Y, 0d), new Point3d(-half.X, 0d, 0d),
                    new Point3d(0d, -half.Y, 0d), new Point3d(half.X, 0d, 0d)]),
            ],
            DistanceField.Shape({ Roundness: >= 0f and <= 1f and var rounding } shape, { X: > 0f, Y: > 0f } half) when shape.Kind == ShapeKind.Box
                => [() => BoxCurve(half, rounding * float.Min(half.X, half.Y))],
            DistanceField.Shape({ Exponent: 2f, Inset: > 0f and var inset } shape, var half) when shape.Kind == ShapeKind.Ring && half.X.Equals(half.Y)
                => Seq(half.X, half.X * (1f - inset)).Filter(static radius => radius > 0f)
                    .Map<Func<Curve?>>(static radius => () => new Circle(Rhino.Geometry.Plane.WorldXY, radius).ToNurbsCurve()),
            DistanceField.Shape({ Apex: var apex, Roundness: 0f } shape, var half) when shape.Kind == ShapeKind.Triangle => [() => new PolylineCurve([
                new Point3d(-half.X, -half.Y, 0d), new Point3d(half.X, -half.Y, 0d), new Point3d(apex * half.X, half.Y, 0d), new Point3d(-half.X, -half.Y, 0d),
            ])],
            DistanceField.Empty or DistanceField.Shape or DistanceField.Capsule or DistanceField.Traced or DistanceField.Placed or DistanceField.Inverted or DistanceField.Outlined or DistanceField.Repeated
                or DistanceField.Joined => [],
        };

    private static Seq<GeometryBase> Clipped(Curve curve, Rectangle3d region, double tolerance) {
        using NurbsCurve edge = region.ToNurbsCurve();
        using CurveIntersections? hits = Intersection.CurveCurve(curve, edge, tolerance, tolerance);
        Interval domain = curve.Domain;
        Seq<double> cuts = toSeq(Conversions.Rows(hits).Bind(static hit => hit.IsOverlap ? Seq(hit.OverlapA.T0, hit.OverlapA.T1) : Seq(hit.ParameterA))
            .Filter(at => domain.IncludesParameter(at, strict: true)).Distinct().Order()).Strict();
        return Conversions.Rows<GeometryBase>(domain.T0.Cons(cuts).Zip(cuts.Add(domain.T1), static (from, to) => new Interval(from, to))
            .Filter(span => region.Contains(curve.PointAt(span.Mid)) is PointContainment.Inside or PointContainment.Coincident)
            .Map(span => curve.Trim(span)));
    }

    private static Curve? BoxCurve(Vector2 half, float radius) {
        Rectangle3d bounds = new(Rhino.Geometry.Plane.WorldXY, new Interval(-half.X, half.X), new Interval(-half.Y, half.Y));
        return radius switch {
            0f => bounds.ToNurbsCurve(),
            _ when radius < float.Min(half.X, half.Y) => Curve.CreateArcCornerRectangle(bounds, radius),
            _ when half.X.Equals(half.Y) => new ArcCurve(new Circle(Rhino.Geometry.Plane.WorldXY, radius)),
            _ => Capsule(half - new Vector2(radius), radius),
        };
    }

    private static PolyCurve Capsule(Vector2 reach, double radius) {
        Point3d center = new(reach.X, reach.Y, 0d);
        double turn = double.Atan2(reach.Y, reach.X) - double.Pi / 2d;
        Arc near = new(new Circle(center, radius), new Interval(turn, turn + double.Pi));
        Arc far = new(new Circle(Point3d.Origin - (center - Point3d.Origin), radius), new Interval(turn + double.Pi, turn + double.Tau));
        PolyCurve outline = new();
        _ = outline.Append(near);
        _ = outline.Append(new Line(near.EndPoint, far.StartPoint));
        _ = outline.Append(far);
        _ = outline.Append(new Line(far.EndPoint, near.StartPoint));
        return outline;
    }
}
