using System.ComponentModel;

namespace Rasm.Imaging.Reconstruction;

// --- [TYPES] ---------------------------------------------------------------------------

public enum DenoiseQuality {
    Fast = 0,
    Balanced = 1,
    High = 2,
}

public enum DenoiseColorEncoding {
    HdrLinear,
    LdrLinear,
    LdrSrgb,
}

public enum GuidePrefilter {
    [Description("The guides hold no noise")]
    None,

    [Description("Cleaned together with the picture")]
    Fast,

    [Description("Cleaned on their own before the picture, which costs a filter each")]
    Accurate,
}

public closed record DenoiseFilter<T> {
    public sealed record Beauty(Option<DenoiseGuides<T>> Guides, float InputScale = 0f, DenoiseColorEncoding Encoding = DenoiseColorEncoding.HdrLinear) : DenoiseFilter<T>;
    public sealed record Lightmap(bool Directional, float InputScale = 0f) : DenoiseFilter<T>;
    public sealed record Albedo : DenoiseFilter<T>;
    public sealed record Normal : DenoiseFilter<T>;

    public IO<DenoiseFilter<U>> MapM<U>(Func<T, IO<U>> read)
        => this switch {
            Beauty beauty => beauty.Guides.TraverseM(guides => guides.MapM(read)).As()
                .Map(DenoiseFilter<U> (guides) => new DenoiseFilter<U>.Beauty(guides, beauty.InputScale, beauty.Encoding)),
            Lightmap map => IO.pure<DenoiseFilter<U>>(new DenoiseFilter<U>.Lightmap(map.Directional, map.InputScale)),
            Albedo => IO.pure<DenoiseFilter<U>>(new DenoiseFilter<U>.Albedo()),
            Normal => IO.pure<DenoiseFilter<U>>(new DenoiseFilter<U>.Normal()),
        };
}

public sealed record DenoiseGuides<T>(T Albedo, Option<T> Normal, GuidePrefilter Prefilter) {
    internal IO<DenoiseGuides<U>> MapM<U>(Func<T, IO<U>> read)
        => from albedo in read(Albedo)
           from normal in Normal.TraverseM(read).As()
           select new DenoiseGuides<U>(albedo, normal, Prefilter);
}
