using System.ComponentModel;
using System.Globalization;
using System.Numerics;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Serialization;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;

namespace Rasm.Imaging.Media;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class RowConverter : JsonConverterFactory {
    private sealed class Rows<TRows, TRow> : JsonConverter<TRows> where TRows : unmanaged where TRow : unmanaged {
        public override TRows Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options) {
            TRows held = default;
            JsonSerializer.Deserialize<TRow[]>(ref reader, options).AsSpan().CopyTo(MemoryMarshal.Cast<TRows, TRow>(new Span<TRows>(ref held)));
            return held;
        }

        public override void Write(Utf8JsonWriter writer, TRows value, JsonSerializerOptions options)
            => JsonSerializer.Serialize(writer, MemoryMarshal.Cast<TRows, TRow>(new ReadOnlySpan<TRows>(in value)).ToArray(), options);
    }

    public override bool CanConvert(Type typeToConvert) => typeToConvert.IsDefined(typeof(InlineArrayAttribute), inherit: false);

    public override JsonConverter? CreateConverter(Type typeToConvert, JsonSerializerOptions options)
        => (JsonConverter?)Activator.CreateInstance(typeof(Rows<,>).MakeGenericType(typeToConvert, typeToConvert.GetFields()[0].FieldType));
}

public closed record DisplayMachine {
    [Description("Cathode ray tube, its beam, mask, phosphor and glass")]
    public sealed record Tube(Display_tube Set) : DisplayMachine;

    [Description("Liquid crystal, light-emitting, segment, dot matrix or paper panel")]
    public sealed record Panel(Display_panel Set) : DisplayMachine;

    public Display_screen Screen => this switch { Tube { Set: var tube } => tube.screen, Panel { Set: var panel } => panel.screen };

    public DisplayMachine Fitted(PixelExtent picture)
        => this switch {
            Tube { Set: var tube } => new Tube(tube with { screen = tube.screen.Fitted(picture) }),
            Panel { Set: var panel } => new Panel(panel with { screen = panel.screen.Fitted(picture) }),
        };
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class MediaRecords {

    // --- [NATIVE_FIELDS]

    extension(ref Vector2 held) {
        internal float x { set => held.X = value; }
        internal float y { set => held.Y = value; }
    }

    extension(ref Vector3 held) {
        internal float x { set => held.X = value; }
        internal float y { set => held.Y = value; }
        internal float z { set => held.Z = value; }
    }

    extension(ref Vector4 held) {
        internal float x { set => held.X = value; }
        internal float y { set => held.Y = value; }
        internal float z { set => held.Z = value; }
        internal float w { set => held.W = value; }
    }

    // --- [LOOKS]

    internal static Seq<EffectLook<TEffect>> Looks<TEffect, TRecord>(Func<TRecord, TEffect> opened) where TEffect : class, IEffect<TEffect> where TRecord : unmanaged
        => toSeq(typeof(MediaTypes).GetFields(BindingFlags.Public | BindingFlags.Static))
            .Choose(static field => field.GetValue(null) is TRecord preset ? Some((Key: field.Name[(typeof(TRecord).Name.Length + 1)..], Preset: preset)) : None)
            .Map(row => new EffectLook<TEffect>(row.Key, opened(row.Preset)) { Caption = CultureInfo.InvariantCulture.TextInfo.ToTitleCase(row.Key.Replace('_', ' ')) })
            .Filter(static look => !look.State.Equals(TEffect.Default))
            .Strict();

    // --- [VIDEO]

    extension(Video_path path) {
        public Fin<PixelExtent> Samples(double perCycle = 4d)
            => PixelExtent.Validated(
                int.CreateSaturating(double.Ceiling(perCycle * path.standard.carrier.cycles / path.standard.carrier.run * path.standard.raster.picture / path.standard.raster.line)),
                int.CreateSaturating(path.standard.raster.active));

        public Video_path After(NodaTime.Duration time)
            => path with { frame = unchecked(path.frame + (uint)(long)double.Floor(time.TotalSeconds / ((double)path.standard.raster.line * path.standard.raster.lines))) };
    }

    // --- [DISPLAYS]

    extension(Display_screen screen) {
        public Display_screen Fitted(PixelExtent picture)
            => screen with { face = screen.face with { size = screen.face.size with { X = screen.face.size.Y * picture.Width / picture.Height } } };
    }

    extension(Display_face face) {
        public Fin<PixelExtent> Halo(float perRadius = 8f) {
            float radius = 2f * face.glass.thickness / float.Sqrt(face.glass.index * face.glass.index - 1f);
            int width = int.Clamp(int.CreateSaturating(float.Ceiling(perRadius * face.size.X / radius)), 16, 256);
            return PixelExtent.Validated(width, int.Max(1, int.CreateSaturating(float.Round(width * face.size.Y / face.size.X, MidpointRounding.ToEven))));
        }
    }

    extension(Display_panel panel) {
        public Display_view Lit
            => panel.emission > 0f || panel.reflector == Vector3.Zero ? MediaTypes.display_view_front
                : MediaTypes.display_view_front with { ambient = 1f / float.Max(panel.reflector.X, float.Max(panel.reflector.Y, panel.reflector.Z)) };
    }

    extension(Display_view view) {
        public Display_view After(NodaTime.Duration time, float rate) => view with { opening = (float)((view.opening + time.TotalSeconds) % (1d / rate)) };
    }

    // --- [PRINT]

    private static Vector3 Density(Vector3 light) => -Vector3.Log(Vector3.Max(light, new Vector3(1e-3f))) / float.Log(10f);

    extension(Print_process process) {
        public Print_process Screened(Func<Print_screen, Print_screen> change) => process with {
            plates = System.Array.ConvertAll(((ReadOnlySpan<Print_plate>)process.plates).ToArray(), plate => plate with { screen = change(plate.screen) }),
        };

        public Print_process Inked(Seq<Vector3> lights) => process with {
            plates = ((ReadOnlySpan<Print_plate>)process.plates).ToArray().Select((plate, index) => lights.Count > index
                ? plate with { ink = plate.ink with { printed = MediaTypes.reflectance_white_board, sheet = MediaTypes.reflectance_white_board, density = Density(lights[index]) } } : plate).ToArray(),
        };

        public Print_process On(Vector3 light) => process with { stock = process.stock with { reflectance = MediaTypes.reflectance_white_board, density = Density(light) } };
    }
}
