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
}
