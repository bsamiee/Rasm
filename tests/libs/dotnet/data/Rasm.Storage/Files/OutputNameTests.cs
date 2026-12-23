using CsCheck;
using Rasm.Storage.Files;
using Rasm.Testing;
using Xunit;

namespace Rasm.Storage.Tests.Files;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class OutputNameTests(Fixtures fixtures) {
    private static readonly NamePart s_stem = NamePart.From("scene").ThrowIfFail();
    private static readonly OutputName s_frame = new([NamePart.From("cam").ThrowIfFail()], new OutputVersioning.Next(),
        [NamePart.From("beauty").ThrowIfFail()], SequenceNumber.MinValue, FileExtension.Named("exr").ThrowIfFail());

    [Fact]
    public async Task TheWholeSequenceAdvancesOncePastTheHighestNumericVersionInItsOwnScope() {
        CancellationToken token = TestContext.Current.CancellationToken;
        DirectoryInfo root = await fixtures.TakeAsync(Fixtures.Folder);
        await Gen.Int[1000, 99999].Select(Gen.Int[1, 99999]).SampleAsync(async (latest, frame) => {
            DirectoryInfo folder = root.CreateSubdirectory(Guid.NewGuid().ToString("N"));
            await File.WriteAllTextAsync(Path.Join(folder.FullName, string.Create(System.Globalization.CultureInfo.InvariantCulture, $"SCENE_CAM_v{latest}_depth.0010.exr")), "", token);
            await File.WriteAllTextAsync(Path.Join(folder.FullName, "scene_cam_v999.exr"), "", token);
            await File.WriteAllTextAsync(Path.Join(folder.FullName, "scene_cam_far_v2147483647.exr"), "", token);
            FolderPath destination = FolderPath.From(folder.FullName).ThrowIfFail();
            SequenceNumber last = SequenceNumber.From(frame).ThrowIfFail();
            Seq<(OutputName Name, FilePath Path)> plan = await OutputName.Plan(destination, s_stem,
                [s_frame, s_frame with { Number = last }]).RunAsync(token);

            OutputVersioning.Pinned expected = new(OutputVersion.From(latest + 1).ThrowIfFail());
            Assert.Equal(Seq(Some(SequenceNumber.MinValue), Some(last)), plan.Map(static row => row.Name.Number));
            Assert.All(plan, row => Assert.Equal(expected, row.Name.Version));
            Assert.NotEqual(plan[0].Path, plan[1].Path);
        }, iter: 20, threads: 1);
    }

    [Fact]
    public async Task ACustomConventionCannotPlanOverAnExistingDirectoryWithDifferentCasing() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        _ = folder.CreateSubdirectory("SCENE-cam-rev000001-beauty.00.exr");
        OutputConvention convention = OutputConvention.From('-', "rev", 6, 2).ThrowIfFail();
        OutputName pinned = s_frame with { Version = new OutputVersioning.Pinned(OutputVersion.MinValue) };
        _ = await Expect.FailReasonAsync(OutputName.Plan(FolderPath.From(folder.FullName).ThrowIfFail(), s_stem, [pinned], convention), StorageReason.Taken);
    }

    [Fact]
    public async Task AnExhaustedVersionSpaceCannotWrapOntoAnEarlierOutput() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        await File.WriteAllTextAsync(Path.Join(folder.FullName, $"scene_cam_v{int.MaxValue}.exr"), "", TestContext.Current.CancellationToken);
        _ = await Expect.FailReasonAsync(OutputName.Plan(FolderPath.From(folder.FullName).ThrowIfFail(), s_stem, [s_frame]), StorageReason.Invalid);
    }

    [Fact]
    public async Task TwoSanitizedNamesCannotSilentlyOverwriteEachOtherEvenInOverwriteMode() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        Seq<OutputName> layers = Seq("a/b", "A:B").Map(static layer => s_frame with { Parts = [NamePart.From(layer).ThrowIfFail()] });
        _ = await Expect.FailReasonAsync(OutputName.Plan(FolderPath.From(folder.FullName).ThrowIfFail(), s_stem, layers, mode: FileWriteMode.Overwrite), StorageReason.Invalid);
    }
}
