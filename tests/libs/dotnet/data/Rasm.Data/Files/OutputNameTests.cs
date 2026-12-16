using System.Globalization;
using CsCheck;
using Rasm.Data.Files;
using Rasm.Testing;
using Xunit;

namespace Rasm.Data.Tests.Files;

public sealed class OutputNameTests(Fixtures fixtures) {
    private static readonly NamePart s_stem = NamePart.From("scene").ThrowIfFail();
    private static readonly OutputName s_frame = new([NamePart.From("cam").ThrowIfFail()], new OutputVersioning.Next(),
        [NamePart.From("beauty").ThrowIfFail()], SequenceNumber.MinValue, FileExtension.Named("exr").ThrowIfFail());

    [Fact]
    public Task TheWholeSequenceAdvancesOncePastTheHighestNumericVersionInItsOwnScope()
        => Gen.Select(Gen.Int[1000, 99999], Gen.Int[1, 99999]).SampleAsync(async (latest, frame) => {
            CancellationToken token = TestContext.Current.CancellationToken;
            DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
            await File.WriteAllTextAsync(Path.Join(folder.FullName, $"SCENE_CAM_v{latest}_depth.0010.exr"), "", token);
            await File.WriteAllTextAsync(Path.Join(folder.FullName, "scene_cam_v999.exr"), "", token);
            await File.WriteAllTextAsync(Path.Join(folder.FullName, "scene_cam_far_v2147483647.exr"), "", token);
            Seq<(OutputName Name, FilePath Path)> plan = await OutputName.Plan(FolderPath.From(folder.FullName).ThrowIfFail(), s_stem,
                [s_frame, s_frame with { Number = SequenceNumber.From(frame).ThrowIfFail() }]).RunAsync(token);

            Assert.Equal(new[] { 0, frame }.Select(index => string.Create(CultureInfo.InvariantCulture, $"scene_cam_v{latest + 1}_beauty.{index:D4}.exr")),
                plan.Map(static row => Path.GetFileName(row.Path.To())));
        }, iter: 20, threads: 1);

    [Fact]
    public async Task AnExhaustedVersionSpaceCannotWrapOntoAnEarlierOutput() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        await File.WriteAllTextAsync(Path.Join(folder.FullName, $"scene_cam_v{int.MaxValue}.exr"), "", TestContext.Current.CancellationToken);
        _ = await Expect.FailReasonAsync(OutputName.Plan(FolderPath.From(folder.FullName).ThrowIfFail(), s_stem, [s_frame]), DataReason.Invalid);
    }

    [Fact]
    public async Task TwoSanitizedNamesCannotSilentlyOverwriteEachOtherEvenInOverwriteMode() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        OutputName[] layers = new[] { "a/b", "A:B" }.Select(static layer => s_frame with { Parts = [NamePart.From(layer).ThrowIfFail()] }).ToArray();
        _ = await Expect.FailReasonAsync(OutputName.Plan(FolderPath.From(folder.FullName).ThrowIfFail(), s_stem, toSeq(layers), mode: FileWriteMode.Overwrite), DataReason.Invalid);
    }
}
