#nullable enable
namespace Taraz.Analyzers.Templates;

internal static class NumericsTemplates {
    [Rule("TRZ3124", "`DegreesToRadians` states the conversion and its direction, where a factor written by hand states neither.")]
    internal static Template[] DegreesToRadians() => [
        new((double degrees) => double.DegreesToRadians(degrees), (double degrees) => degrees * Math.PI / 180),
        new((float degrees) => float.DegreesToRadians(degrees), (float degrees) => degrees * MathF.PI / 180),
    ];

    [Rule("TRZ3125", "`RadiansToDegrees` states the conversion and its direction, where a factor written by hand states neither.")]
    internal static Template[] RadiansToDegrees() => [
        new((double radians) => double.RadiansToDegrees(radians), (double radians) => radians * 180 / Math.PI),
        new((float radians) => float.RadiansToDegrees(radians), (float radians) => radians * 180 / MathF.PI),
    ];

    [Rule("TRZ3127", "`CreateSaturating` clamps to the target range and converts in one call, where a clamp ahead of a cast restates the target's bounds.")]
    internal static Template[] SaturatingConversion() => [
        new((long value) => int.CreateSaturating(value),
            (long value) => (int)Math.Clamp(value, int.MinValue, int.MaxValue),
            (long value) => (int)long.Clamp(value, int.MinValue, int.MaxValue)),
        new((long value) => uint.CreateSaturating(value),
            (long value) => (uint)Math.Clamp(value, uint.MinValue, uint.MaxValue),
            (long value) => (uint)long.Clamp(value, uint.MinValue, uint.MaxValue)),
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
    ];
}
