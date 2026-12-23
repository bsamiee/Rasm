using System.Drawing;
using System.Globalization;
using System.Numerics;
using System.Text.Json;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Quantization;

namespace Rasm.Imaging.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MaterialPlanes<T>(T BaseColor, T Properties, T Direction, T Features) {
    public Option<T> Coating { get; init; }
    public Option<T> CoatTransmission { get; init; }
    public float ClearCoat { get; init; } = 1f;
    public MaterialOptics Optics { get; init; } = new();
    public Point DisplayOrigin { get; init; }

    public Seq<T> Primary => [BaseColor, Properties, Direction, Features];
    public Seq<Option<T>> Additional => [Coating, CoatTransmission];
}

public enum MaterialFeatures { Pattern, ThinFilm }

public readonly record struct MaterialFilm(float ThicknessMicrometers, float RefractiveIndex, float SubstrateIndex, float Weight);

public sealed record MaterialOptics {
    public Option<float> DielectricF0 { get; init; }
    public Option<float> DiffuseRoughness { get; init; }
    public Option<float> CoatRoughness { get; init; }
    public Option<float> CoatIor { get; init; }
    public Option<float> CoatDarkening { get; init; }
    public Option<MaterialFilm> Film { get; init; }
    public MaterialFeatures Features { get; init; }
    public Option<(Vector3 Tint, float ExteriorIor)> Specular { get; init; }
    public Option<(Vector3 Tint, float Anisotropy, Vector2 Axis)> Coat { get; init; }
    public Option<(Vector3 Tint, float Roughness)> Fuzz { get; init; }
}

public readonly record struct MaterialCoatSample(float Weight, float Roughness, float HeightMeters, float ThicknessMeters, Vector3 Transmission, Vector3 Color) {
    public Option<float> Ior { get; init; }
    public Option<float> Darkening { get; init; }
    public Option<(float Anisotropy, Vector2 Axis)> Direction { get; init; }
}

public sealed record OpenPbrSample(
    Vector3 BaseColor, float Opacity, float ChartCoverage, float HeightMeters, float ExteriorHeightMeters, float Metalness,
    float SpecularRoughness, float SpecularAnisotropy, Option<Vector2> Tangent, Option<float> SpecularIor, float FuzzWeight,
    Option<MaterialFilm> Film, Option<MaterialCoatSample> Coat, MaterialOptics Optics) {
    public Option<(Vector3 Tint, float ThicknessMeters)> CoatTransmission { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MaterialMaster {
    private static readonly Seq<(string Name, ExrChannels Layout, bool Required)> s_layers = [
        (nameof(MaterialPlanes<>.BaseColor), ExrChannels.RgbOpacity, true),
        (nameof(MaterialPlanes<>.Properties), ExrChannels.Xyzw, true),
        (nameof(MaterialPlanes<>.Direction), ExrChannels.Xyzw, true),
        (nameof(MaterialPlanes<>.Features), ExrChannels.Xyzw, true),
        (nameof(MaterialPlanes<>.Coating), ExrChannels.Xyzw, false),
        (nameof(MaterialPlanes<>.CoatTransmission), ExrChannels.Xyzw, false),
    ];

    extension(MaterialPlanes<PixelFrame> maps) {
        public ImageFile.Exr Master(bool multipart = false)
            => new(s_layers.Zip(maps.Primary.Map(Some) + maps.Additional,
                    static (layer, frame) => frame.Map(pixels => new ExrLayer<PixelFrame>(layer.Name, pixels, layer.Layout))).Choose(identity),
                OutputDepth.Float32, ExrCompression.Zip, multipart) { DisplayOrigin = maps.DisplayOrigin, Fields = Fields(maps) };

        public Fin<OpenPbrSample> OpenPbr(Point texel)
            => from values in (from color in At(maps.BaseColor, texel)
                               from properties in At(maps.Properties, texel)
                               from direction in At(maps.Direction, texel)
                               from features in At(maps.Features, texel)
                               select (Base: color, Properties: properties, Direction: direction, Features: features)).ToFin(Fault.Of(ImagingReason.NoSamples, texel))
               let color = values.Base
               let properties = values.Properties
               let direction = values.Direction
               let optics = maps.Optics
               let coating = maps.Coating.Bind(frame => At(frame, texel))
               let transmission = maps.CoatTransmission.Bind(frame => At(frame, texel)).Map(static optical => (Tint: optical.AsVector3(), ThicknessMeters: optical.W))
               let transmittance = transmission.IfNone((Vector3.One, 0f))
               let coat = (coating | optics.CoatRoughness.Map(roughness => new Vector4(maps.ClearCoat, roughness, properties.X, 0f))).Map(value => new MaterialCoatSample(
                   float.Clamp(value.X, 0f, 1f), value.Y, value.Z, transmittance.ThicknessMeters, transmittance.Tint,
                   transmittance.Tint * optics.Coat.Map(static studio => studio.Tint).IfNone(Vector3.One)) {
                   Ior = optics.CoatIor, Darkening = optics.CoatDarkening, Direction = optics.Coat.Map(static studio => (studio.Anisotropy, studio.Axis)),
               })
               let index = (coating.Map(static top => top.W) | optics.DielectricF0).Map(DielectricIndex)
               let optical = optics.Features switch {
                   MaterialFeatures.Pattern => (optics.Film, Index: index),
                   MaterialFeatures.ThinFilm => FilmAt(values.Features).Match(
                       film => (Film: Some(film), Index: Some(film.SubstrateIndex)), () => (Film: Option<MaterialFilm>.None, Index: index)),
               }
               let lobe = Specular(properties.Y, direction)
               let alpha = maps.BaseColor.Content is PixelContent.Colors colors ? colors.Alpha : AlphaConvention.Straight
               let straight = alpha == AlphaConvention.Associated && color.W is not 0f ? color.AsVector3() / color.W : color.AsVector3()
               select new OpenPbrSample(straight, alpha == AlphaConvention.Opaque ? 1f : color.W, properties.W, properties.X,
                   float.Lerp(properties.X, coat.Map(static top => top.HeightMeters).IfNone(properties.X), float.Clamp(maps.ClearCoat, 0f, 1f)),
                   properties.Z, lobe.Roughness, lobe.Anisotropy, lobe.Tangent, optical.Index,
                   direction.W, optical.Film, coat, optics) { CoatTransmission = transmission };
    }

    // --- [ENCODING]

    private static Map<string, string> Fields(MaterialPlanes<PixelFrame> planes) {
        MaterialOptics optics = planes.Optics;
        return toMap(Seq<(string Name, Option<string> Value)>(
                (nameof(planes.ClearCoat), Some(Text(planes.ClearCoat))),
                (nameof(optics.DielectricF0), optics.DielectricF0.Map(static value => Text(value))),
                (nameof(optics.DiffuseRoughness), optics.DiffuseRoughness.Map(static value => Text(value))),
                (nameof(optics.CoatRoughness), optics.CoatRoughness.Map(static value => Text(value))),
                (nameof(optics.CoatIor), optics.CoatIor.Map(static value => Text(value))),
                (nameof(optics.CoatDarkening), optics.CoatDarkening.Map(static value => Text(value))),
                (nameof(optics.Film), optics.Film.Map(static film => Text(film.ThicknessMicrometers, film.RefractiveIndex, film.SubstrateIndex, film.Weight))),
                (nameof(optics.Features), Some(JsonNamingPolicy.SnakeCaseLower.ConvertName(optics.Features.ToString()))),
                (nameof(optics.Specular), optics.Specular.Map(static value => Text(value.Tint.X, value.Tint.Y, value.Tint.Z, value.ExteriorIor))),
                (nameof(optics.Coat), optics.Coat.Map(static value => Text(value.Tint.X, value.Tint.Y, value.Tint.Z, value.Anisotropy, value.Axis.X, value.Axis.Y))),
                (nameof(optics.Fuzz), optics.Fuzz.Map(static value => Text(value.Tint.X, value.Tint.Y, value.Tint.Z, value.Roughness))))
            .Choose(row => row.Value.Map(value => (Key(row.Name), value))));
    }

    private static string Key(string name) => $"material:{JsonNamingPolicy.SnakeCaseLower.ConvertName(name)}";

    private static string Text(params float[] values) => string.Join(' ', values.Select(static value => value.ToString("R", CultureInfo.InvariantCulture)));

    // --- [DECODING]

    public static IO<MaterialPlanes<PixelFrame>> Read(string path, MaterialFeatures? features = null)
        => ImageFile.Exr.Open(path, file =>
            from requests in IO.lift(() => Selected(file.Planes))
            from optical in IO.lift(Optics(file.Metadata.Fields))
            from frames in file.Read(requests.Map(static request => (request.Plane, request.Layout)))
            let matched = toMap(requests.Zip(frames, static (request, frame) => (request.Name, frame)))
            let display = file.Parts[0].DisplayWindow
            select new MaterialPlanes<PixelFrame>(frames[0], frames[1], frames[2], frames[3]) {
                Coating = matched.Find(nameof(MaterialPlanes<>.Coating)), CoatTransmission = matched.Find(nameof(MaterialPlanes<>.CoatTransmission)),
                ClearCoat = optical.ClearCoat,
                Optics = optical.Optics with { Features = features ?? optical.Optics.Features }, DisplayOrigin = new(display.MinX, display.MinY),
            });

    private static Fin<Seq<(string Name, ExrPlane Plane, ExrChannels Layout)>> Selected(Seq<ExrPlane> planes) {
        return s_layers.Traverse(Select)
            .As().Map(static selection => selection.Choose(identity).Strict());

        Fin<Option<(string Name, ExrPlane Plane, ExrChannels Layout)>> Select((string Name, ExrChannels Layout, bool Required) layer) {
            Seq<ExrPlane> named = planes.Filter(plane => plane.Name == Some(layer.Name)).Strict();
            Seq<ExrPlane> matches = named.IsEmpty && layer.Name is nameof(MaterialPlanes<>.BaseColor)
                ? planes.Filter(plane => plane.Layer.IsNone
                    && layer.Layout.Names.ForAll(name => plane.Channels.Exists(channel => string.Equals(channel, name, StringComparison.Ordinal)))).Strict()
                : named;
            return matches switch {
                [var plane] => Some((layer.Name, plane, layer.Layout)),
                [] when !layer.Required => Option<(string Name, ExrPlane Plane, ExrChannels Layout)>.None,
                [] => Fault.Of(ImagingReason.NoSamples, layer.Name),
                _ => Fault.Of(ImagingReason.Mismatch, layer.Name),
            };
        }
    }

    private static Fin<(float ClearCoat, MaterialOptics Optics)> Optics(Map<string, string> fields) {
        return from amount in Scalar(nameof(MaterialPlanes<>.ClearCoat))
               from reflectance in Scalar(nameof(MaterialOptics.DielectricF0))
               from diffuse in Scalar(nameof(MaterialOptics.DiffuseRoughness))
               from roughness in Scalar(nameof(MaterialOptics.CoatRoughness))
               from index in Scalar(nameof(MaterialOptics.CoatIor))
               from darkening in Scalar(nameof(MaterialOptics.CoatDarkening))
               from film in Field(nameof(MaterialOptics.Film), static values => values is [var thickness, var filmIndex, var substrateIndex, var weight]
                   ? Some(new MaterialFilm(thickness, filmIndex, substrateIndex, weight)) : None)
               from feature in fields.Find(Key(nameof(MaterialOptics.Features))).Traverse(text => toSeq(Enum.GetValues<MaterialFeatures>())
                   .Find(value => string.Equals(JsonNamingPolicy.SnakeCaseLower.ConvertName(value.ToString()), text, StringComparison.Ordinal))
                   .ToFin(Fault.Of(ImagingReason.Malformed, text))).As()
               from specular in Field(nameof(MaterialOptics.Specular), static values => values is [var r, var g, var b, var exterior]
                   ? Some((new Vector3(r, g, b), exterior)) : None)
               from coat in Field(nameof(MaterialOptics.Coat), static values => values is [var r, var g, var b, var anisotropy, var x, var y]
                   ? Some((new Vector3(r, g, b), anisotropy, new Vector2(x, y))) : None)
               from fuzz in Field(nameof(MaterialOptics.Fuzz), static values => values is [var r, var g, var b, var fuzzRoughness]
                   ? Some((new Vector3(r, g, b), fuzzRoughness)) : None)
               select (amount.IfNone(1f), new MaterialOptics {
                   DielectricF0 = reflectance, DiffuseRoughness = diffuse, CoatRoughness = roughness, CoatIor = index, CoatDarkening = darkening,
                   Film = film, Features = feature.IfNone(MaterialFeatures.Pattern), Specular = specular, Coat = coat, Fuzz = fuzz,
               });

        Fin<Option<float>> Scalar(string name) => Field(name, static values => values is [var value] ? Some(value) : None);

        Fin<Option<T>> Field<T>(string name, Func<Seq<float>, Option<T>> parse)
            => fields.Find(Key(name)).Traverse(text => toSeq(text.Split(' ', StringSplitOptions.RemoveEmptyEntries)).Traverse(value =>
                    float.TryParse(value, NumberStyles.Float, CultureInfo.InvariantCulture, out float parsed) && float.IsFinite(parsed)
                        ? Fin.Succ(parsed) : Fault.Of(ImagingReason.Malformed, (name, text))).As()
                .Bind(values => parse(values).ToFin(Fault.Of(ImagingReason.Malformed, (name, text))))).As();
    }

    // --- [SAMPLING]

    private static Option<Vector4> At(PixelFrame frame, Point texel) {
        long x = (long)texel.X - frame.Origin.X;
        long y = (long)texel.Y - frame.Origin.Y;
        return x >= 0 && x < frame.Size.Width && y >= 0 && y < frame.Size.Height ? Some(frame.View.Span[(int)y, (int)x]) : None;
    }

    private static Option<MaterialFilm> FilmAt(Vector4 value)
        => value is { Y: > 0f, Z: > 0f } ? Some(new MaterialFilm(value.X, value.Y, value.Z, value.W)) : None;

    private static float DielectricIndex(float f0) {
        float reflectance = float.Clamp(f0, 0f, float.BitDecrement(1f));
        float numerator = 1f + float.Sqrt(reflectance);
        return numerator * numerator / (1f - reflectance);
    }

    private static (float Roughness, float Anisotropy, Option<Vector2> Tangent) Specular(float roughness, Vector4 direction) {
        Vector2 moment = new Vector2(direction.X, direction.Y) * direction.Z;
        float magnitude = moment.Length();
        float aspect = 1f - 0.9f * float.Clamp(magnitude, 0f, 1f);
        float squared = roughness * roughness;
        float variance = squared * squared;
        float major = float.Min(variance / aspect, 1f);
        float minor = float.Min(variance * aspect, 1f);
        Vector2 axis = moment.X >= 0f ? new(magnitude + moment.X, moment.Y) : new(moment.Y, magnitude - moment.X);
        return (float.Sqrt(float.Sqrt(0.5f * (major + minor))), major > 0f ? 1f - float.Sqrt(minor / major) : 0f,
            magnitude > 0f ? Some(Vector2.Normalize(axis)) : None);
    }
}
