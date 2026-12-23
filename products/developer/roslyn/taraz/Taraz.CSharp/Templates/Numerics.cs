#nullable enable
namespace Taraz.Templates;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class NumericsTemplates {
    [Rule("TNET0606")]
    internal static Template[] DegreesToRadians() => [
        new((Half degrees) => Half.DegreesToRadians(degrees),
            (Half degrees) => degrees * Half.Pi / (Half)180,
            (Half degrees) => Half.Pi * degrees / (Half)180,
            (Half degrees) => degrees / (Half)180 * Half.Pi,
            (Half degrees) => degrees * (Half.Pi / (Half)180),
            (Half degrees) => Half.Pi / (Half)180 * degrees,
            (Half degrees) => degrees / ((Half)180 / Half.Pi)),
        new((double degrees) => double.DegreesToRadians(degrees), (double degrees) => degrees * Math.PI / 180),
        new((float degrees) => float.DegreesToRadians(degrees),
            (float degrees) => degrees * MathF.PI / 180,
            (float degrees) => degrees / (180f / MathF.PI)),
    ];

    [Rule("TNET0607")]
    internal static Template[] RadiansToDegrees() => [
        new((Half radians) => Half.RadiansToDegrees(radians),
            (Half radians) => radians * (Half)180 / Half.Pi,
            (Half radians) => (Half)180 * radians / Half.Pi,
            (Half radians) => radians / Half.Pi * (Half)180,
            (Half radians) => radians * ((Half)180 / Half.Pi),
            (Half radians) => (Half)180 / Half.Pi * radians,
            (Half radians) => radians / (Half.Pi / (Half)180)),
        new((double radians) => double.RadiansToDegrees(radians), (double radians) => radians * 180 / Math.PI),
        new((float radians) => float.RadiansToDegrees(radians),
            (float radians) => radians * 180 / MathF.PI,
            (float radians) => radians / (MathF.PI / 180f)),
    ];
}
