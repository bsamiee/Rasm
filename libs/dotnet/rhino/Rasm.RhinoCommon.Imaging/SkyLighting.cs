using System.ComponentModel;
using System.Drawing;
using System.Globalization;
using System.Numerics;
using System.Text.Json.Serialization.Metadata;
using BitFaster.Caching.Lru;
using Rasm.Imaging.Cameras;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Skies;
using Rasm.Metal;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.Render;
using Rasm.RhinoCommon.Render.Content;
using Rasm.RhinoCommon.Render.Lighting;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.Display;
using Rhino.Render;

namespace Rasm.RhinoCommon.Imaging;

// --- [OPERATIONS] ----------------------------------------------------------------------

[Description("""
    One sky that lights a model, is mirrored and stands behind it, in Rhino's own sun and environment, so every renderer and display mode shows it.
    The model keeps the weather. Place, day and hour are those of Rhino's sun, or its direction where a person set it by hand
    """)]
public static class SkyLighting {
    [Description("A weather over the place, day and hour of a sun, and the color Rhino gives its own sun at that height")]
    private sealed record Moment(Sky Sky, Color Sun);

    [Description("A sky as it is drawn, in its own white: all around without its lamps, its lamps below the clouds with the sun first, and the most that falls on a card of paper")]
    private sealed record Shine(PixelFrame Around, Seq<EffectLamp.Distant> Lamps, float Exposed);

    private const int Fine = 2_048;

    private static readonly ContentData<Sky> s_weather = new(new Guid("0d0a8f8b-0af2-405c-acf2-377a49afcd92"), (JsonTypeInfo<Sky>)EffectCatalog.Standard.Info.Options.GetTypeInfo(typeof(Sky)));

    private static readonly ConcurrentLru<(Sky Sky, NodaTime.Duration Drift, int Height), Shine> s_drawn = new(capacity: 4);

    [Description("Lets a model keep its weather. A plug-in runs it once as it starts")]
    public static IO<Unit> Stored => s_weather.Register;

    // --- [LIGHTING]

    extension(Sky sky) {
        [Description("Lights the model by this weather, in one undo step. A white surface in the sun, or on level ground where the sky gives more, shows as white. The environment of the weather before goes unless something still shows it")]
        public IO<Unit> Light(RhinoDoc doc, string name, int height = Fine)
            => from moment in RenderSettingsSource.Read(doc, static settings => settings.Sun, sun => Standing(sky, sun))
               from root in IO.lift(static () => Session.SettingsFolder)
               from filed in Filed(doc, moment, NodaTime.Duration.Zero, height, Path.Join(root.To(), nameof(SkyLighting)), None)
               from lit in Commits.Commit(doc, name,
                   from earlier in Weathers(doc)
                   from made in Contents.Add(doc, Contents.Create(doc, new ContentSource.Panorama(filed.Around), Some(name)))
                   from kept in s_weather.Write(made, filed.Shown)
                   from applied in RenderSettingsSource.Edit(doc, Applied(made.Id, filed.Sun))
                   from gone in Contents.Purge(doc, RenderContentKind.Environment, Some(earlier))
                   select unit, new Redraw.AllViews())
               select lit;

        [Description("Lights one picture of a job by this weather, under the sun its other settings state, in the white of this sky so a dusk gets darker. The model is as it was once the picture is done. Drift is how long the clouds have moved on")]
        public Step<RenderSettings> Lighting(RhinoDoc doc, NodaTime.Duration drift = default, int height = Fine)
            => Step.Then<RenderSettings>(settings =>
                from moment in RenderSettingsSource.Read(settings, static held => held.Sun, sun => Standing(sky, sun))
                from folder in Scopes.Acquired(IO.lift(static () => Directory.CreateTempSubdirectory(nameof(SkyLighting))), static held => IO.lift(() => held.Delete(recursive: true)))
                from filed in Filed(doc, moment, drift, height, folder.FullName, Some(sky.White))
                from made in Scopes.Acquired(Unrecorded(doc, Contents.Add(doc, Contents.Create(doc, new ContentSource.Panorama(filed.Around)))), held => Unrecorded(doc, Contents.Remove(doc, held)))
                from applied in EditStage.InPlace<RenderSettings>().Apply(settings, Applied(made.Id, filed.Sun))
                select applied);
    }

    [Description("The weather a model is lit by. None for another environment")]
    public static IO<Option<Sky>> Of(RhinoDoc doc) => Shown(doc).Map(static held => held.Map(static row => row.Weather));

    [Description("""
        Draws the sky again whenever the sun of the model stands elsewhere, by place, day, hour or hand, also after an undo, and where a model comes without its picture. The environment keeps its place and takes a new picture, so nothing enters the undo list.
        A later move takes the place of a sky still being drawn. The strength a person gives the sun stays until then, and a job that moves the sun for a picture changes nothing here
        """)]
    public static IO<Unit> Follow(RhinoDoc doc, int height = Fine)
        => (RenderEvents.SettingsChanged.In(doc).Choose(static change => Conversions.Present(change.Setting is RenderSetting.Sun, unit)) + RenderJob.Changed
                + new HostEvent<Unit>(nameof(Follow), static deliver => IO.lift(() => deliver(unit)))).Within(_ =>
            from running in RenderJob.Running
            from held in running.Exists(row => row.Document.RuntimeSerialNumber == doc.RuntimeSerialNumber) ? IO.pure(Option<(RenderEnvironment Environment, Sky Weather)>.None) : Shown(doc)
            from drawn in held.Traverse(row => Renewed(doc, row.Environment, row.Weather, height)).As()
            select unit, Delivery.Latest);

    private static IO<Unit> Renewed(RhinoDoc doc, RenderEnvironment environment, Sky weather, int height)
        => from moment in RenderSettingsSource.Read(doc, static settings => settings.Sun, sun => Standing(weather, sun))
           from texture in IO.lift(() => Contents.ChildAt(environment, environment.TextureChildSlotName)).OnMainThread
           from held in IO.lift(() => File.Exists(Utilities.FindFile(doc, texture.Filename))).OnMainThread
           let stands = Stands(weather, moment.Sky)
           from drawn in unless(held && stands,
               from root in IO.lift(static () => Session.SettingsFolder)
               from filed in Filed(doc, moment, NodaTime.Duration.Zero, height, Path.Join(root.To(), nameof(SkyLighting)), None)
               from shown in Commits.Drawn(doc, new Redraw.AllViews(), Unrecorded(doc,
                   from pictured in Contents.Edit(texture, Step.Set<RenderContent, string>(static image => image.Filename, static (image, path) => image.Filename = path, filed.Around.To()))
                   from kept in s_weather.Write(environment, filed.Shown)
                   from sunned in unless(stands, RenderSettingsSource.Edit(doc, Sunned(filed.Sun))).As()
                   select unit))
               select shown).As()
           select unit;

    [Description("Frames of a study of the sun, each in the sky of its own hour where a weather lights the model. Clouds drift on through a day and stand as they are through a season")]
    public static IO<Seq<JobFrame>> Through(RhinoDoc doc, SunWindow window, Seq<JobFrame> frames)
        => Of(doc).Map(held => held.Map(sky => frames.Zip(window.Frames)
            .Map(row => row.First with { Staged = row.First.Staged.Add(sky.Lighting(doc, (row.Second.TimeOfDay - window.Start.TimeOfDay).ToDuration())) }).Strict()).IfNone(frames));

    private static IO<Option<(RenderEnvironment Environment, Sky Weather)>> Shown(RhinoDoc doc)
        => from uses in RenderEnvironments.Read(doc)
           from shown in IO.lift(() => uses.Find(static row => row.Usage is RenderSettings.EnvironmentUsage.Skylighting).Bind(static row => row.Content)
               .Bind(id => Optional(doc.RenderEnvironments.Find(id)))).OnMainThread
           from weather in shown.Traverse(static held => s_weather.Read(held).Map(read => read.Map(sky => (Environment: held, Weather: sky)))).As()
           select weather.Bind(identity);

    private static IO<Seq<Guid>> Weathers(RhinoDoc doc)
        => Contents.Rows<RenderEnvironment>(doc).Bind(static rows => rows.ChooseM(static row => s_weather.Read(row).Map(held => held.Map(_ => row.Id))));

    private static IO<T> Unrecorded<T>(RhinoDoc doc, IO<T> work)
        => (Scopes.Changed(() => doc.UndoRecordingEnabled, enabled => doc.UndoRecordingEnabled = enabled, value: false) >> work).Bracket().OnMainThread;

    private static Seq<Step<RenderSettings>> Applied(Guid around, double sun)
        => [
            RenderEnvironments.Throughout(around),
            RenderSettingsSource.Part(static settings => settings.Skylight, Step.Set(static (Skylight held) => held.Enabled, value: true)),
            RenderSettingsSource.Part(static settings => settings.Sun, Step.Set(static (Sun held) => held.Enabled, value: true)),
            Sunned(sun),
        ];

    private static Step<RenderSettings> Sunned(double intensity)
        => RenderSettingsSource.Part(static settings => settings.Sun, Step.Set(static (Sun held) => held.Intensity, intensity));

    // --- [MOMENT]

    private static Fin<Moment> Standing(Sky weather, Sun sun)
        => SunSite.Read(sun).Map(site => {
            Vector3d toward = -sun.Vector;
            Sky there = new SkyPlace(site.InstantOf(SunSite.Moment(sun)), site.Place.Latitude, site.Place.Longitude) {
                North = UnitsNet.Angle.FromDegrees(90) - site.North, Elevation = weather.Air.Elevation,
            }.Sky;
            return new Moment(weather with {
                Lights = sun.ManualControlOn ? [new SkyLight(new Vector3((float)toward.X, (float)toward.Y, (float)toward.Z))] : there.Lights,
                Night = (weather.Night || there.Night).Map(night => night with { Turn = there.Night.Map(static held => held.Turn).IfNone(night.Turn) }),
                White = there.White,
            }, Sun.ColorFromAltitude(sun.Altitude));
        });

    private static bool Stands(Sky held, Sky next)
        => held.Lights.Count == next.Lights.Count
            && held.Lights.Zip(next.Lights).ForAll(static pair => Vector3.Distance(Vector3.Normalize(pair.First.Direction), Vector3.Normalize(pair.Second.Direction)) < 1e-3f);

    // --- [PICTURE]

    private static IO<(FilePath Around, double Sun, Sky Shown)> Filed(RhinoDoc doc, Moment moment, NodaTime.Duration drift, int height, string folder, Option<UnitsNet.Luminance> white)
        => from gamma in Lights.PreProcessGamma(doc)
           from shine in Drawn(moment.Sky, drift, height)
           from lit in IO.lift(Fault.Unless(shine.Exposed > 0f, RhinoReason.OutOfRange, shine.Exposed))
           let own = (double)moment.Sky.White.CandelasPerSquareMeter
           let shown = moment.Sky with { White = white.IfNone(() => UnitsNet.Luminance.FromCandelasPerSquareMeter(own * shine.Exposed / double.Pi)) }
           let gain = (float)(own / (double)shown.White.CandelasPerSquareMeter)
           from file in (from around in IO.lift(() => Laid(shine, gain))
                         from path in IO.lift(FilePath.From(Path.Join(folder, $"{around.Digest.ToString("x32", CultureInfo.InvariantCulture)}{ImageFormat.Radiance.Extension}")))
                         from saved in unless(IO.lift(() => File.Exists(path.To())), new PictureFile.Raster(around, ImageFormat.Radiance, OutputDepth.Float16).Save(path.To(), FileMetadata.Empty)).As()
                         select path).OffMainThread
           select (file, Strength(gain * shine.Lamps.Head.Map(static lamp => Luminous(Falling(lamp))).IfNone(0f), moment.Sun, gamma), shown);

    [Description("Intensity at which Rhino's sun lights a card that faces it as much. Its color goes by its height, and at 1 it gives 3.2 times that color")]
    private static double Strength(float falling, Color color, float gamma) {
        const float Facing = 3.2f;
        Color4f light = Color4f.ApplyGamma(new Color4f(color), gamma);
        float whole = Facing * Luminous(new Vector3(light.R, light.G, light.B));
        return whole > 0f ? falling / whole : 0d;
    }

    private static IO<Shine> Drawn(Sky sky, NodaTime.Duration drift, int height)
        => s_drawn.TryGet((sky, drift, height), out Shine? held) ? IO.pure(held)
            : (from whole in IO.lift(PixelExtent.Validated(2 * height, height))
               from spot in IO.lift(PixelExtent.Validated(64, 64))
               from window in IO.lift(ViewWindow.Centered(1f, spot))
               let seen = sky with { Discs = false }
               from images in seen.Needs.Images.Distinct().MapM(static path => PictureFile.Read(path).Map(frame => (path, frame)))
               let context = new EffectContext(whole, Gamut.StandardRgb, DisplayDevice.Srgb) { Time = Some(drift), Images = toHashMap(images) }
               from renderer in use(MetalRenderer.Default)
               from picture in IO.lift(seen.Panorama(context))
               from around in renderer.Rendered(picture)
               from open in seen.Clouds.IsEmpty ? IO.pure(1f)
                   : IO.lift(seen.Sunlight(context with { Extent = spot, Camera = Some(new Camera(Matrix4x4.CreateTranslation(100f * Vector3.UnitZ), new LensProjection.Rectilinear(spot, window), None)) }))
                       .Bind(shade => renderer.Rendered(shade)).Map(static shade => shade.Mean.X)
               let lamps = seen.Lamps().Map(lamp => lamp with { Radiance = open * lamp.Radiance }).Strict()
               let level = lamps.Tail.Fold(Level(around), static (sum, lamp) => sum + float.Max(Vector3.Normalize(lamp.Direction).Z, 0f) * Luminous(Falling(lamp)))
               let shine = new Shine(around, lamps, float.Max(level, lamps.Head.Map(static lamp => Luminous(Falling(lamp))).IfNone(0f)))
               from kept in IO.lift(() => s_drawn.AddOrUpdate((sky, drift, height), shine))
               select shine).Bracket().OffMainThread;

    private static float Luminous(Vector3 color) => Vector3.Dot(Gamut.StandardRgb.Luminance, color);

    [Description("Light of a lamp on a card that faces it")]
    private static Vector3 Falling(EffectLamp.Distant lamp) => float.Pi * float.Pow(float.Sin((float)lamp.Radius.Radians), 2f) * lamp.Radiance;

    [Description("Light of the upper half of the surroundings on level ground")]
    private static float Level(PixelFrame around) {
        (int across, int down) = (around.Size.Width, around.Size.Height);
        double step = double.Pi / down;
        return (float)Enumerable.Range(0, down / 2).Sum(row => {
            (double sine, double cosine) = double.SinCos((down / 2d - row - 0.5d) * step);
            return sine * cosine * step * (double.Tau / across) * Enumerable.Range(row * across, across).Sum(at => (double)Luminous(around[at].AsVector3()));
        });
    }

    [Description("The surroundings turned to where Rhino looks each direction up, with the moon in them, as Rhino has no second sun. A disc below a pixel and a half gets that size and the same light")]
    private static PixelFrame Laid(Shine shine, float gain) {
        PixelFrame around = shine.Around;
        (int across, int down) = (around.Size.Width, around.Size.Height);
        float pixel = float.Pi / down;
        float start = Share(Vector3d.XAxis);
        float sense = float.CopySign(1f, float.Ieee754Remainder(Share(Vector3d.YAxis) - start, 1f));
        Seq<(Vector3 Toward, Vector3 Light, float Radius)> discs = shine.Lamps.Tail.Filter(static lamp => lamp.Radiance != Vector3.Zero).Map(lamp => {
            float radius = float.Max((float)lamp.Radius.Radians, 1.5f * pixel);
            return (Vector3.Normalize(lamp.Direction), Falling(lamp) / (float.Pi * float.Pow(float.Sin(radius), 2f)), radius);
        }).Strict();
        return around.Sampled(new PixelContent.Colors(AlphaConvention.Opaque, ColorEncoding.LinearSrgb), at => {
            (int row, int column) = int.DivRem(at, across);
            float turn = sense * ((column + 0.5f) / across - start);
            float share = 0.5f - turn;
            Vector3 light = around[row * across + int.Min((int)((share - float.Floor(share)) * across), across - 1)].AsVector3();
            return new Vector4(gain * (discs.IsEmpty ? light : light + Discs(turn, 0.5f - (row + 0.5f) / down)), 1f);
        });

        static float Share(Vector3d axis) => RenderTexture.GetEnvironmentMappingProjection(TextureEnvironmentMappingMode.Spherical, axis, out float share, out _) ? share : 0f;

        Vector3 Discs(float turn, float up) {
            (float height, float level) = float.SinCosPi(up);
            (float left, float ahead) = float.SinCosPi(2f * turn);
            Vector3 toward = new(level * ahead, level * left, height);
            return discs.Fold(Vector3.Zero, (sum, disc) => sum + float.Clamp((disc.Radius - Vector3.Distance(toward, disc.Toward)) / pixel + 0.5f, 0f, 1f) * disc.Light);
        }
    }
}
