namespace Rasm.Imaging.Color;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record Blackbody(UnitsNet.Temperature Cool, UnitsNet.Temperature Hot) {
    private static readonly Func<(Blackbody Body, float Warm, float Radiance, Gamut Gamut),
    Fin<RampTable>> s_glow = memo(static ((Blackbody Body, float Warm, float Radiance, Gamut Gamut) key) =>
        RampTable.Glow(key.Body.Cool, key.Body.Hot, key.Warm, key.Radiance, key.Gamut, RampSampling.Endpoint, 257));

    public static Blackbody Default { get; } = new(UnitsNet.Temperature.FromKelvins(800d), UnitsNet.Temperature.FromKelvins(2000d));

    public Fin<RampTable> Glow(Gamut gamut, float warm = 0.5f, float radiance = 0f) => s_glow((this, warm, radiance, gamut));
}
