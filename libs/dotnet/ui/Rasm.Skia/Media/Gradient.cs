using System.Numerics;
using Rasm.Editing.Values;
using SkiaSharp;
using Wacton.Unicolour;

namespace Rasm.Skia.Media;

// --- [OPERATIONS] ----------------------------------------------------------------------

internal static class Gradient {
    extension(ColorRamp ramp) {
        internal Option<Seq<(Fraction At, SKColorF Color)>> Dense(ColorBoundary boundary) {
            return ramp.Dense(new RampEncoding<SKColorF>(Encoded, Fits) {
                Between = Some<Func<SKColorF, SKColorF, Func<Unicolour, SKColorF>>>((low, high) =>
                    Contained(low) && Contained(high) ? mixed => Encoded(mixed.GamutMapped(boundary.Configuration)) : Encoded),
                Linear = (source, space) => boundary.Encoding.Exists(encoding => encoding == space) && source.Configuration == boundary.Configuration,
            });

            SKColorF Encoded(Unicolour color) {
                SKColorF encoded = boundary.ToWorking(color);
                return encoded.WithAlpha(Fraction.Clamped(encoded.Alpha));
            }

            static bool Contained(SKColorF color) => float.Min(color.Red, float.Min(color.Green, color.Blue)) >= -1f / byte.MaxValue;

            bool Fits(SKColorF low, SKColorF high, SKColorF actual, double amount) {
                Vector4 expected = Vector4.Lerp(Channels(low), Channels(high), (float)amount);
                Vector4 observed = Channels(actual);
                return Near(Vector4.Zero) && Near(Vector4.One);

                bool Near(Vector4 ground) {
                    Vector4 wanted = Composited(expected, ground);
                    Vector4 drawn = Composited(observed, ground);
                    return Vector4.LessThanOrEqualAll(Vector4.Abs(wanted - drawn), Vector4.Max(Vector4.One, Vector4.Max(Vector4.Abs(wanted), Vector4.Abs(drawn))) / byte.MaxValue);
                }

                Vector4 Composited(Vector4 color, Vector4 ground) {
                    Vector4 light = Vector4.Lerp(ground, color with { W = 1f }, color.W);
                    return boundary.IsLinear ? Vector4.CopySign(Vector4.SquareRoot(Vector4.Abs(light)), light) : light;
                }

                static Vector4 Channels(SKColorF color) => new(color.Red, color.Green, color.Blue, color.Alpha);
            }
        }
    }
}
