using System.Buffers.Binary;
using System.Collections.Generic;
using System.ComponentModel;
using System.Text;
using Egami.Colors;
using Rasm.Imaging.Color;

namespace Rasm.Imaging.Files;

// --- [OPERATIONS] ----------------------------------------------------------------------

[Description("Light levels as HEIF and movies hold them, in the boxes clli and mdcv of ISO/IEC 14496-12")]
internal static class HeifFiles {
    private const double PointUnits = 50_000d;
    private const double LightUnits = 10_000d;

    private readonly record struct Box(int Start, int Body, int End);

    // --- [READING]

    internal static HdrMetadata Levels(ReadOnlySpan<byte> content, ReadOnlySpan<byte> display) {
        HdrMetadata levels = content.Length < 2 * sizeof(ushort) ? new() : new() {
            MaxContentLightLevel = BinaryPrimitives.ReadUInt16BigEndian(content), MaxFrameAverageLightLevel = BinaryPrimitives.ReadUInt16BigEndian(content[sizeof(ushort)..]),
        };
        return display.Length < (8 * sizeof(ushort)) + (2 * sizeof(uint)) ? levels : levels with {
            MasteringPrimaries = new(Point(display, 2), Point(display, 0), Point(display, 1), Point(display, 3)),
            MasteringMaxLuminance = BinaryPrimitives.ReadUInt32BigEndian(display[16..]) / LightUnits,
            MasteringMinLuminance = BinaryPrimitives.ReadUInt32BigEndian(display[20..]) / LightUnits,
        };

        static Chromaticity Point(ReadOnlySpan<byte> display, int at)
            => new(BinaryPrimitives.ReadUInt16BigEndian(display[(4 * at)..]) / PointUnits, BinaryPrimitives.ReadUInt16BigEndian(display[((4 * at) + 2)..]) / PointUnits);
    }

    // --- [WRITING]

    [Description("A HEIF file whose main picture states these levels, as ImageIO takes them from no caller. Boxes it already has for them are filled anew")]
    internal static Fin<byte[]> Levelled(byte[] file, HdrMetadata levels) => Try.lift(() => Stated(file, levels)).Run().MapFail(static error => Fault.Contextualize(error, ImagingReason.Malformed, nameof(ImageFormat.Heic)));

    private static byte[] Stated(byte[] file, HdrMetadata levels) {
        Box meta = Found(file, new(0, 0, file.Length), "meta"u8);
        Box inside = meta with { Body = meta.Body + sizeof(uint) };
        Box properties = Found(file, inside, "iprp"u8);
        Box container = Found(file, properties, "ipco"u8);
        Box associations = Found(file, properties, "ipma"u8);
        Seq<byte[]> added = Boxed(levels).Filter(box => !Filled(file, container, box)).Strict();
        if (added.IsEmpty) return file;

        int held = Children(file, container).Count();
        bool wide = (file[associations.Body + 3] & 1) is not 0;
        int count = Associated(file, associations, Primary(file, Found(file, inside, "pitm"u8)), wide);
        int end = count + 1 + (file[count] * (wide ? 2 : 1));
        byte[] boxes = [.. added.Bind(static box => toSeq(box))];
        byte[] indices = [.. added.Map((_, index) => checked((byte)(sbyte)(held + 1 + index))).Bind(index => wide ? Seq<byte>(0, index) : Seq(index))];
        file[count] = checked((byte)(file[count] + added.Count));
        Grown(container, boxes.Length);
        Grown(associations, indices.Length);
        Grown(properties, boxes.Length + indices.Length);
        Grown(meta, boxes.Length + indices.Length);
        Moved(file, Found(file, inside, "iloc"u8), meta.End, boxes.Length + indices.Length);
        return [.. file.AsSpan(0, container.End), .. boxes, .. file.AsSpan(container.End, end - container.End), .. indices, .. file.AsSpan(end)];

        void Grown(Box box, int by) => BinaryPrimitives.WriteInt32BigEndian(file.AsSpan(box.Start), checked(box.End - box.Start + by));
    }

    private static Seq<byte[]> Boxed(HdrMetadata levels)
        => (levels.MaxContentLightLevel is { } peak
                ? Seq<byte[]>(Boxed("clli"u8, [.. Word(peak), .. Word(levels.MaxFrameAverageLightLevel ?? 0d)])) : Seq<byte[]>())
            + (levels is { MasteringPrimaries: { } shown, MasteringMaxLuminance: { } most }
                ? Seq<byte[]>(Boxed("mdcv"u8, [
                    .. Seq(shown.Green, shown.Blue, shown.Red, shown.White).Bind(static point => Seq(point.X, point.Y)).Bind(static coordinate => toSeq(Word(coordinate * PointUnits))),
                    .. ColorEncoding.BigEndian([Units(most), Units(levels.MasteringMinLuminance ?? 0d)]),
                ])) : Seq<byte[]>());

    private static uint Units(double nits) => uint.CreateSaturating(double.Round(nits * LightUnits));

    private static byte[] Word(double value) {
        byte[] word = new byte[sizeof(ushort)];
        BinaryPrimitives.WriteUInt16BigEndian(word, ushort.CreateSaturating(double.Round(value)));
        return word;
    }

    private static byte[] Boxed(ReadOnlySpan<byte> type, ReadOnlySpan<byte> data) => [.. ColorEncoding.BigEndian([(uint)((2 * sizeof(uint)) + data.Length)]), .. type, .. data];

    // --- [BOXES]

    private static IEnumerable<Box> Children(byte[] file, Box parent) {
        for (int at = parent.Body; at < parent.End;) {
            uint size = BinaryPrimitives.ReadUInt32BigEndian(file.AsSpan(at));
            long length = size switch { 0 => parent.End - at, 1 => BinaryPrimitives.ReadInt64BigEndian(file.AsSpan(at + (2 * sizeof(uint)))), _ => size };
            Box child = new(at, at + ((size is 1 ? 4 : 2) * sizeof(uint)), checked((int)(at + long.Max(length, 2 * sizeof(uint)))));
            yield return child;
            at = child.End;
        }
    }

    private static Option<Box> Child(byte[] file, Box parent, ReadOnlySpan<byte> type) {
        foreach (Box child in Children(file, parent)) {
            if (file.AsSpan(child.Start + sizeof(uint), sizeof(uint)).SequenceEqual(type)) return child;
        }

        return None;
    }

    private static Box Found(byte[] file, Box parent, ReadOnlySpan<byte> type)
        => Child(file, parent, type).ToFin(Fault.Of(ImagingReason.Missing, Encoding.ASCII.GetString(type))).ThrowIfFail();

    private static bool Filled(byte[] file, Box container, ReadOnlySpan<byte> box) {
        Box same = Child(file, container, box.Slice(sizeof(uint), sizeof(uint))).IfNone(default(Box));
        bool fits = same.End - same.Start == box.Length;
        if (fits) box.CopyTo(file.AsSpan(same.Start));
        return fits;
    }

    private static uint Primary(byte[] file, Box box) => (uint)Number(file.AsSpan(box.Body + sizeof(uint)), file[box.Body] is 0 ? 2 : 4);

    [Description("Where the count of an item's properties stands")]
    private static int Associated(byte[] file, Box box, uint item, bool wide) {
        int name = file[box.Body] is 0 ? 2 : 4;
        int at = box.Body + (2 * sizeof(uint));
        while (at < box.End && (uint)Number(file.AsSpan(at), name) != item)
            at += name + 1 + (file[at + name] * (wide ? 2 : 1));
        return at < box.End ? at + name : throw Fault.Of(ImagingReason.Missing, item).ToErrorException();
    }

    [Description("Moves every place in the file past its metadata by as much as that grew")]
    private static void Moved(byte[] file, Box box, int past, int by) {
        int version = file[box.Body];
        (int offset, int length, int basis, int index) = (file[box.Body + 4] >> 4, file[box.Body + 4] & 15, file[box.Body + 5] >> 4, version is 0 ? 0 : file[box.Body + 5] & 15);
        int name = version is 2 ? 4 : 2;
        int at = box.Body + 6;
        ulong items = Number(file.AsSpan(at), name);
        at += name;
        for (ulong item = 0; item < items; item++) {
            bool placed = version is 0 || (file[at + name + 1] & 15) is 0;
            at += name + (version is 0 ? 0 : 2) + 2;
            ulong start = Number(file.AsSpan(at), basis);
            bool shifted = placed && start >= (ulong)past;
            if (shifted) Written(at, basis, start);
            at += basis;
            int extents = BinaryPrimitives.ReadUInt16BigEndian(file.AsSpan(at));
            at += sizeof(ushort);
            for (int extent = 0; extent < extents; extent++, at += index + offset + length) {
                ulong place = Number(file.AsSpan(at + index), offset);
                if (placed && !shifted && start + place >= (ulong)past) Written(at + index, offset, place);
            }
        }

        void Written(int place, int bytes, ulong value) {
            if (bytes is 8) BinaryPrimitives.WriteUInt64BigEndian(file.AsSpan(place), value + (ulong)by);
            else BinaryPrimitives.WriteUInt32BigEndian(file.AsSpan(place), checked((uint)(value + (ulong)by)));
        }
    }

    private static ulong Number(ReadOnlySpan<byte> bytes, int count)
        => count switch {
            0 => 0UL,
            2 => BinaryPrimitives.ReadUInt16BigEndian(bytes),
            4 => BinaryPrimitives.ReadUInt32BigEndian(bytes),
            8 => BinaryPrimitives.ReadUInt64BigEndian(bytes),
            _ => throw new ArgumentOutOfRangeException(nameof(count), count, message: null),
        };
}
