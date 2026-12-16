#nullable enable
namespace Taraz.Analyzers.Templates;

internal static class NumericsTemplates {
    [Rule("TRZ3124")]
    internal static Template[] DegreesToRadians() => [
        new((Half degrees) => Half.DegreesToRadians(degrees), (Half degrees) => degrees * Half.Pi / (Half)180),
        new((double degrees) => double.DegreesToRadians(degrees), (double degrees) => degrees * Math.PI / 180),
        new((float degrees) => float.DegreesToRadians(degrees), (float degrees) => degrees * MathF.PI / 180),
    ];

    [Rule("TRZ3125")]
    internal static Template[] RadiansToDegrees() => [
        new((Half radians) => Half.RadiansToDegrees(radians), (Half radians) => radians * (Half)180 / Half.Pi),
        new((double radians) => double.RadiansToDegrees(radians), (double radians) => radians * 180 / Math.PI),
        new((float radians) => float.RadiansToDegrees(radians), (float radians) => radians * 180 / MathF.PI),
    ];

    [Rule("TRZ3127")]
    internal static Template[] SaturatingConversion() => [
        new((long value) => int.CreateSaturating(value),
            (long value) => (int)Math.Clamp(value, int.MinValue, int.MaxValue),
            (long value) => (int)long.Clamp(value, int.MinValue, int.MaxValue)),
        new((long value) => uint.CreateSaturating(value),
            (long value) => (uint)Math.Clamp(value, uint.MinValue, uint.MaxValue),
            (long value) => (uint)long.Clamp(value, uint.MinValue, uint.MaxValue)),
        new((long value) => short.CreateSaturating(value),
            (long value) => (short)Math.Clamp(value, short.MinValue, short.MaxValue),
            (long value) => (short)long.Clamp(value, short.MinValue, short.MaxValue)),
        new((long value) => ushort.CreateSaturating(value),
            (long value) => (ushort)Math.Clamp(value, ushort.MinValue, ushort.MaxValue),
            (long value) => (ushort)long.Clamp(value, ushort.MinValue, ushort.MaxValue)),
        new((long value) => sbyte.CreateSaturating(value),
            (long value) => (sbyte)Math.Clamp(value, sbyte.MinValue, sbyte.MaxValue),
            (long value) => (sbyte)long.Clamp(value, sbyte.MinValue, sbyte.MaxValue)),
        new((long value) => byte.CreateSaturating(value),
            (long value) => (byte)Math.Clamp(value, byte.MinValue, byte.MaxValue),
            (long value) => (byte)long.Clamp(value, byte.MinValue, byte.MaxValue)),
        new((ulong value) => uint.CreateSaturating(value),
            (ulong value) => (uint)Math.Clamp(value, uint.MinValue, uint.MaxValue),
            (ulong value) => (uint)ulong.Clamp(value, uint.MinValue, uint.MaxValue)),
        new((ulong value) => ushort.CreateSaturating(value),
            (ulong value) => (ushort)Math.Clamp(value, ushort.MinValue, ushort.MaxValue),
            (ulong value) => (ushort)ulong.Clamp(value, ushort.MinValue, ushort.MaxValue)),
        new((ulong value) => byte.CreateSaturating(value),
            (ulong value) => (byte)Math.Clamp(value, byte.MinValue, byte.MaxValue),
            (ulong value) => (byte)ulong.Clamp(value, byte.MinValue, byte.MaxValue)),
        new((int value) => short.CreateSaturating(value),
            (int value) => (short)Math.Clamp(value, short.MinValue, short.MaxValue),
            (int value) => (short)int.Clamp(value, short.MinValue, short.MaxValue)),
        new((int value) => ushort.CreateSaturating(value),
            (int value) => (ushort)Math.Clamp(value, ushort.MinValue, ushort.MaxValue),
            (int value) => (ushort)int.Clamp(value, ushort.MinValue, ushort.MaxValue)),
        new((int value) => sbyte.CreateSaturating(value),
            (int value) => (sbyte)Math.Clamp(value, sbyte.MinValue, sbyte.MaxValue),
            (int value) => (sbyte)int.Clamp(value, sbyte.MinValue, sbyte.MaxValue)),
        new((int value) => byte.CreateSaturating(value),
            (int value) => (byte)Math.Clamp(value, byte.MinValue, byte.MaxValue),
            (int value) => (byte)int.Clamp(value, byte.MinValue, byte.MaxValue)),
        new((uint value) => ushort.CreateSaturating(value),
            (uint value) => (ushort)Math.Clamp(value, ushort.MinValue, ushort.MaxValue),
            (uint value) => (ushort)uint.Clamp(value, ushort.MinValue, ushort.MaxValue)),
        new((uint value) => byte.CreateSaturating(value),
            (uint value) => (byte)Math.Clamp(value, byte.MinValue, byte.MaxValue),
            (uint value) => (byte)uint.Clamp(value, byte.MinValue, byte.MaxValue)),
        new((short value) => sbyte.CreateSaturating(value),
            (short value) => (sbyte)Math.Clamp(value, sbyte.MinValue, sbyte.MaxValue),
            (short value) => (sbyte)short.Clamp(value, sbyte.MinValue, sbyte.MaxValue)),
        new((short value) => byte.CreateSaturating(value),
            (short value) => (byte)Math.Clamp(value, byte.MinValue, byte.MaxValue),
            (short value) => (byte)short.Clamp(value, byte.MinValue, byte.MaxValue)),
        new((ushort value) => byte.CreateSaturating(value),
            (ushort value) => (byte)Math.Clamp(value, byte.MinValue, byte.MaxValue),
            (ushort value) => (byte)ushort.Clamp(value, byte.MinValue, byte.MaxValue)),
    ];
}
