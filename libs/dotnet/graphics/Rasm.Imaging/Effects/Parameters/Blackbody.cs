using Rasm.Imaging.Color;
using Rasm.Imaging.Grade;
using UnitsNet;

namespace Rasm.Imaging.Effects.Parameters;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record Blackbody(Temperature Cool, Temperature Hot) {
    private static readonly Func<(Blackbody Body, Gamut Gamut), RampTable> s_glow = memo(static ((Blackbody Body, Gamut Gamut) key) =>
        RampTable.Glow(key.Body.Cool, key.Body.Hot, key.Gamut, RampSampling.Endpoint, 257).ThrowIfFail());

    public static Blackbody Default { get; } = new(Temperature.FromKelvins(800d), Temperature.FromKelvins(2000d));

    public RampTable Glow(Gamut gamut) => s_glow((this, gamut));
}
