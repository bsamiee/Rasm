using System.Numerics;
using Rasm.Imaging.Color;
using Rasm.Imaging.Color.Views;
using Rasm.Imaging.Effects;
using Rasm.Imaging.Files;
using Rasm.Imaging.Pixels;
using Rasm.Testing;
using Xunit;

namespace Rasm.Imaging.Tests.Files;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ClipTests(Fixtures fixtures) {
    private static readonly PixelExtent s_extent = PixelExtent.Validated(1, 1).ThrowIfFail();
    private static readonly PictureSequence s_thirty = new(s_extent, 30d, static _ => new Picture.Frame()) { Count = 6 };

    private static EffectContext At(int frame) => new(s_extent, Gamut.StandardRgb, DisplayDevice.Srgb) { Time = NodaTime.Duration.FromSeconds(frame / 24d) };

    // --- [TIMES]

    public static TheoryData<WrapMode, double, float, int[]> Shown => new() {
        { WrapMode.Clamp, 0d, 1f, [0, 1, 2, 3, 5, 5, 5, 5] },
        { WrapMode.Black, 0d, 1f, [0, 1, 2, 3, 5, -1, -1, -1] },
        { WrapMode.Periodic, 0d, 1f, [0, 1, 2, 3, 5, 0, 1, 2] },
        { WrapMode.Mirror, 0d, 1f, [0, 1, 2, 3, 5, 5, 4, 3] },
        { WrapMode.Clamp, 0.1d, -1f, [3, 1, 0, 0, 0, 0, 0, 0] },
    };

    [Theory]
    [MemberData(nameof(Shown), DisableDiscoveryEnumeration = true)]
    public void AClipOfThirtyPicturesASecondKeepsItsOwnTimeInAShotOfTwentyFour(WrapMode ending, double starts, float pace, int[] expected) {
        Clip clip = new("dancer.mov") { Ending = ending, Clock = new EffectClock(NodaTime.Duration.FromSeconds(starts), pace) };

        Assert.Equal(expected, Enumerable.Range(0, expected.Length).Select(frame => clip.At(At(frame), s_thirty).Map(static shown => shown.Index).IfNone(-1)));
    }

    [Fact]
    public void AClipHeldPastItsEndStandsStill()
        => Assert.Equal([1d, 0d], new[] { 1, 8 }.Select(static frame => new Clip("dancer.mov").At(At(frame), s_thirty).Map(static shown => shown.Pace).IfNone(double.NaN)));

    // --- [FILES]

    [Fact]
    public async Task NumberedPicturesOpenFromAnyOfThemAndAMissingNumberShowsThePictureBeforeIt() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        CancellationToken cancellation = TestContext.Current.CancellationToken;
        string Named(string file) => Path.Join(folder.FullName, file);
        foreach ((string file, float red) in new[] { ("dancer.9.exr", 9f), ("dancer.10.exr", 10f), ("dancer.12.exr", 12f), ("facade.11.exr", 11f) })
            await PixelFrame.Row([new Vector4(red, 0f, 0f, 1f)], new PixelContent.Colors(AlphaConvention.Associated, ColorEncoding.Linear(Gamut.StandardRgb))).ThrowIfFail()
                .Save(Named(file), OutputDepth.Float32).RunAsync(cancellation);

        PictureSequence opened = await Clip.Open(Named("dancer.12.exr")).RunAsync(cancellation);
        float[] red = new float[4];
        foreach (int index in Enumerable.Range(0, red.Length))
            red[index] = (await Assert.IsType<ImageSource.Deferred>(Assert.IsType<Picture.Image>(opened.Picture(index)).Source).Opened.Bind(static pixels => pixels.Cut()).Bracket().RunAsync(cancellation))[0].X;

        Assert.Equal(Some(4), opened.Count);
        Assert.Equal([9f, 10f, 10f, 12f], red);
    }
}
