using Rasm.Imaging.Color;
using Rasm.Imaging.Files;

namespace Rasm.Imaging.Effects;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record EffectLut(int Size = 33, float Low = -10f, float Span = 20f) {
    public Gamut Gamut { get; init; } = Gamut.StandardRgb;
    public Transfer Transfer { get; init; } = new Transfer.Linear();
    public LutFormat Format { get; init; } = LutFormat.Cube;

    public ColorEncoding Target => new(Gamut, Transfer);

    public LutSpace Space(Gamut working) => LutSpace.Of(working, LogCurve.Allocation(Low, Low + Span, float.Exp2(Low)));
}
