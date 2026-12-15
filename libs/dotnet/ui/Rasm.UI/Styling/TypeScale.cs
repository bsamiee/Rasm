using Rasm.UI.Typography;
using SkiaSharp;

namespace Rasm.UI.Styling;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record TypeScale(TextFace Face, float Size, double Ratio = 1.125d) {
    private static readonly HashMap<TypeRole, TypeStyle> s_standard = [
        (TypeRole.Title, new TypeStyle(0, (int)SKFontStyleWeight.SemiBold, Ink.Strong)),
        (TypeRole.Heading, new TypeStyle(1, (int)SKFontStyleWeight.SemiBold, Ink.Strong)),
        (TypeRole.Label, new TypeStyle(0, (int)SKFontStyleWeight.Normal, Ink.Soft)),
        (TypeRole.Body, new TypeStyle(0, (int)SKFontStyleWeight.Normal, Ink.Strong)),
        (TypeRole.Value, new TypeStyle(0, (int)SKFontStyleWeight.Normal, Ink.Strong) { Tabular = true }),
        (TypeRole.Note, new TypeStyle(-1, (int)SKFontStyleWeight.Normal, Ink.Soft) { Tabular = true }),
        (TypeRole.Reading, new TypeStyle(1, (int)SKFontStyleWeight.SemiBold, Ink.Strong) { Tabular = true }),
        (TypeRole.Figure, new TypeStyle(5, (int)SKFontStyleWeight.Normal, Ink.Strong) { Tabular = true }),
        (TypeRole.Code, new TypeStyle(0, (int)SKFontStyleWeight.Normal, Ink.Strong) { Face = TextFace.Tabular }),
    ];

    public HashMap<TypeRole, TypeStyle> Stated { get; init; }

    public TypeStyle this[TypeRole role] => Stated.Find(role).IfNone(() => s_standard[role]);

    internal SolvedType Solved(TypeStyle style)
        => new(
            Face.Combine(new TextFace { Weight = (SKFontStyleWeight)style.Weight }).Combine(style.Face),
            (float)(double.Round(Size * double.Pow(Ratio, style.Step) * 2d) / 2d),
            style.Ink,
            style.Tracking,
            style.Case,
            style.Tabular);
}

public sealed record TypeStyle(int Step, int Weight, Ink Ink) {
    public float Tracking { get; init; }
    public TextCase Case { get; init; } = TextCase.Written;
    public bool Tabular { get; init; }
    public TextFace Face { get; init; } = TextFace.Empty;
}

[SmartEnum]
public sealed partial class TypeRole {
    public static readonly TypeRole Title = new(), Heading = new(), Label = new(), Body = new(), Value = new(), Note = new(), Reading = new(), Figure = new(), Code = new();
}

[SmartEnum]
public sealed partial class TextCase {
    public static readonly TextCase Written = new(), Upper = new(), Lower = new();
}
