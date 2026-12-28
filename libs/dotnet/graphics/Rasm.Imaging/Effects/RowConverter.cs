using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Rasm.Imaging.Effects;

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
