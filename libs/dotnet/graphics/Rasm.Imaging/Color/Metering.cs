namespace Rasm.Imaging.Color;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Metering {
    public const float MiddleGray = 0.18f;

    public static float Light(double stops) => (float)(MiddleGray * double.Exp2(stops));

    public static float Stops(float light) => float.Log2(float.MaxNumber(light, 0f) / MiddleGray);
}
