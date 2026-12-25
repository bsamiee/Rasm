using System.Numerics;
using System.Runtime.InteropServices;
using System.Text.Json;
using System.Text.Json.Serialization;
using CommunityToolkit.HighPerformance;
using Rasm.Imaging.Pixels;

namespace Rasm.Imaging.Media;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed class RowConverter<TRows, TRow> : JsonConverter<TRows> where TRows : unmanaged where TRow : unmanaged {
    public override TRows Read(ref Utf8JsonReader reader, Type typeToConvert, JsonSerializerOptions options)
        => MediaRecords.Held<TRows, TRow>(JsonSerializer.Deserialize<TRow[]>(ref reader, options) ?? []);

    public override void Write(Utf8JsonWriter writer, TRows value, JsonSerializerOptions options)
        => JsonSerializer.Serialize(writer, MemoryMarshal.Cast<byte, TRow>(MediaRecords.Bytes(in value)).ToArray(), options);
}

public partial struct Display_layout {
    [JsonConverter(typeof(RowConverter<_apertures_e__FixedBuffer, Display_aperture>))]
    public partial struct _apertures_e__FixedBuffer : IEquatable<_apertures_e__FixedBuffer> {
        public static implicit operator _apertures_e__FixedBuffer(ReadOnlySpan<Display_aperture> openings) => MediaRecords.Held<_apertures_e__FixedBuffer, Display_aperture>(openings);

        public static implicit operator _apertures_e__FixedBuffer(Display_aperture[] openings) => openings.AsSpan();

        public readonly bool Equals(_apertures_e__FixedBuffer other) => MediaRecords.Bytes(in this).SequenceEqual(MediaRecords.Bytes(in other));

        public readonly override bool Equals(object? obj) => obj is _apertures_e__FixedBuffer other && Equals(other);

        public readonly override int GetHashCode() => MediaRecords.Bytes(in this).GetDjb2HashCode();
    }
}

public partial struct Print_process {
    [JsonConverter(typeof(RowConverter<_plates_e__FixedBuffer, Print_plate>))]
    public partial struct _plates_e__FixedBuffer : IEquatable<_plates_e__FixedBuffer> {
        public static implicit operator _plates_e__FixedBuffer(ReadOnlySpan<Print_plate> plates) => MediaRecords.Held<_plates_e__FixedBuffer, Print_plate>(plates);

        public static implicit operator _plates_e__FixedBuffer(Print_plate[] plates) => plates.AsSpan();

        public readonly bool Equals(_plates_e__FixedBuffer other) => MediaRecords.Bytes(in this).SequenceEqual(MediaRecords.Bytes(in other));

        public readonly override bool Equals(object? obj) => obj is _plates_e__FixedBuffer other && Equals(other);

        public readonly override int GetHashCode() => MediaRecords.Bytes(in this).GetDjb2HashCode();
    }
}

public partial struct Paper_sheet {
    [JsonConverter(typeof(RowConverter<_folds_e__FixedBuffer, Paper_fold>))]
    public partial struct _folds_e__FixedBuffer : IEquatable<_folds_e__FixedBuffer> {
        public static implicit operator _folds_e__FixedBuffer(ReadOnlySpan<Paper_fold> folds) => MediaRecords.Held<_folds_e__FixedBuffer, Paper_fold>(folds);

        public static implicit operator _folds_e__FixedBuffer(Paper_fold[] folds) => folds.AsSpan();

        public readonly bool Equals(_folds_e__FixedBuffer other) => MediaRecords.Bytes(in this).SequenceEqual(MediaRecords.Bytes(in other));

        public readonly override bool Equals(object? obj) => obj is _folds_e__FixedBuffer other && Equals(other);

        public readonly override int GetHashCode() => MediaRecords.Bytes(in this).GetDjb2HashCode();
    }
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

    internal static TRows Held<TRows, TRow>(ReadOnlySpan<TRow> rows) where TRows : unmanaged where TRow : unmanaged {
        TRows held = default;
        MemoryMarshal.AsBytes(rows).CopyTo(MemoryMarshal.AsBytes(new Span<TRows>(ref held)));
        return held;
    }

    internal static ReadOnlySpan<byte> Bytes<TRows>(in TRows held) where TRows : unmanaged => MemoryMarshal.AsBytes(new ReadOnlySpan<TRows>(in held));

    // --- [VIDEO]

    extension(Video_raster raster) {
        public Fin<PixelExtent> Samples {
            get {
                const double perCycle = 4d;
                return PixelExtent.Validated(int.CreateSaturating(double.Ceiling(perCycle * raster.cycles / raster.cycle_lines * raster.picture / raster.line)), int.CreateSaturating(raster.active));
            }
        }

        public uint Frame(double seconds) => unchecked((uint)(long)double.Floor(seconds / ((double)raster.line * raster.lines)));
    }

    // --- [DISPLAYS]

    extension(Display_exposure exposure) {
        public Display_exposure After(NodaTime.Duration time) => exposure with { start = (float)((exposure.start + time.TotalSeconds) % exposure.refresh) };
    }

    extension(Display_face face) {
        public Display_face Fitted(PixelExtent picture) => face with { size = face.size with { X = face.size.Y * picture.Width / picture.Height } };

        public Fin<PixelExtent> Halo {
            get {
                const float perRadius = 8f;
                float radius = 2f * face.glass / float.Sqrt(face.index * face.index - 1f);
                int width = int.Clamp(int.CreateSaturating(float.Ceiling(perRadius * face.size.X / radius)), 16, 256);
                return PixelExtent.Validated(width, int.Max(1, int.CreateSaturating(float.Round(width * face.size.Y / face.size.X))));
            }
        }
    }

    // --- [PRINT]

    extension(Print_process process) {
        public Print_process Ruled(float linesPerInch) => process with {
            plates = System.Array.ConvertAll(((ReadOnlySpan<Print_plate>)process.plates).ToArray(), plate => plate with { screen = plate.screen with { ruling = linesPerInch } }),
        };
    }
}
