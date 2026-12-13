using CsCheck;
using Rasm.RhinoCommon.Document.Files;
using Rasm.Testing;
using Xunit;
using static NodaTime.Duration;

namespace Rasm.RhinoCommon.Pure.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class NamingAndPublicationTests(Fixtures fixtures) {

    // --- [NAME_PART_AND_EXTENSION]

    [Theory]
    [InlineData("  Shot 01  ", "Shot 01")]
    [InlineData("a/b:c*d", "a_b_c_d")]
    [InlineData("..keep..", "..keep..")]
    public void NamePartSanitizesReservedCharactersAndPreservesValidText(string raw, string expected)
        => Assert.Equal(expected, (string)NamePart.Validated(raw).ThrowIfFail());

    [Theory]
    [InlineData("")]
    [InlineData("   ")]
    [InlineData(".")]
    [InlineData("...")]
    public void NamePartRejectsBlankAndAllDotsNames(string raw)
        => _ = Expect.FailedReason(NamePart.Validated(raw), RhinoReason.Unqualified);

    [Fact]
    public void FileExtensionAcceptsLeadingDotSingleExtension()
        => Assert.Equal(".png", (string)FileExtension.Validated(".png").ThrowIfFail());

    [Theory]
    [InlineData("")]
    [InlineData(".")]
    [InlineData("png")]
    [InlineData(".tar.gz")]
    [InlineData(".a/b")]
    public void FileExtensionRejectsMissingDotNestedDotsAndReservedChars(string raw)
        => _ = Expect.FailedReason(FileExtension.Validated(raw), RhinoReason.Unqualified);

    // --- [VERSIONS_AND_CONVENTIONS]

    [Fact]
    public void OutputVersionGuardsMinimumAndIntMaxNextOverflow() {
        _ = Expect.FailedReason(OutputVersion.Validated(0), RhinoReason.OutOfRange);
        _ = Expect.FailedReason(OutputVersion.Validated(-5), RhinoReason.OutOfRange);
        Assert.Equal(2, (int)OutputVersion.MinValue.Next().ThrowIfFail());
        _ = Expect.FailedReason(OutputVersion.MaxValue.Next(), RhinoReason.OutOfRange);
        _ = Expect.FailedReason(SequenceNumber.Validated(-1), RhinoReason.OutOfRange);
    }

    [Fact]
    public void OutputConventionComposeAndVersionOfRoundTripAcrossVersions() {
        OutputConvention convention = OutputConvention.Default;
        NamePart stem = NamePart.Validated("scene").ThrowIfFail();
        OutputName first = new(
            [NamePart.Validated("cam1").ThrowIfFail()], new OutputVersioning.Pinned(OutputVersion.MinValue),
            [NamePart.Validated("beauty").ThrowIfFail()], Some(SequenceNumber.MinValue), FileExtension.Validated(".exr").ThrowIfFail());

        Assert.Equal("scene_cam1_v001_beauty.0000.exr", convention.Compose(stem, first, Some(OutputVersion.MinValue)));
        Assert.Equal(None, convention.VersionOf(stem, first.Scope, "unrelated_v001.exr"));
        Gen.Int[1, 9999].Select(Gen.Int[0, 9999]).Sample((versionNumber, frameNumber) => {
            OutputVersion version = OutputVersion.Validated(versionNumber).ThrowIfFail();
            SequenceNumber sequence = SequenceNumber.Validated(frameNumber).ThrowIfFail();
            OutputName name = first with { Version = new OutputVersioning.Pinned(version), Number = Some(sequence) };
            Assert.Equal(Some(version), convention.VersionOf(stem, name.Scope, convention.Compose(stem, name, Some(version))));
        });
    }

    [Fact]
    public void OutputFolderAndStemResolveAbsoluteAndBesideDocumentPaths() {
        string qualified = Path.Join(Path.GetTempPath(), "renders");
        OutputFolder absolute = OutputFolder.Validated(qualified).ThrowIfFail();
        Assert.Equal(qualified, absolute.Of(None).ThrowIfFail());
        Assert.Equal(qualified, absolute.ToValue());

        _ = Expect.FailedReason(OutputFolder.Validated("relative/dir").ThrowIfFail().Of(None), RhinoReason.Unqualified);

        OutputFolder beside = OutputFolder.Validated("//renders/final").ThrowIfFail();
        Assert.Equal("//renders/final", beside.ToValue());
        _ = Expect.FailedReason(beside.Of(None), RhinoReason.Missing);
        string project = Path.Join(Path.GetTempPath(), "project");
        string docPath = Path.Join(project, "tower.3dm");
        Assert.Equal(Path.Join(project, "renders", "final"), beside.Of(Some(docPath)).ThrowIfFail());

        Stem docStem = Stem.Validated("").ThrowIfFail();
        Assert.IsType<Stem.DocumentName>(docStem);
        Assert.Equal("tower", (string)docStem.Of(Some(docPath)).ThrowIfFail());
        _ = Expect.FailedReason(docStem.Of(None), RhinoReason.Missing);
        _ = Expect.FailedReason(Stem.Validated("   "), RhinoReason.Unqualified);

        Stem literal = Stem.Validated("hero").ThrowIfFail();
        Assert.Equal("hero", (string)literal.Of(None).ThrowIfFail());
    }

    // --- [FILE_PUBLICATION]

    [Fact]
    public async Task FilePublicationPreservesExistingContentUntilOverwriteIsAllowed() {
        CancellationToken token = TestContext.Current.CancellationToken;
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        OutputPath target = OutputPath.Of(Path.Join(folder.FullName, "sub", "artifact.txt")).ThrowIfFail();
        Func<FileStream, IO<Unit>> replace = static stream => IO.liftVAsync(env => stream.WriteAsync("replaced"u8.ToArray(), env.Token).ToUnit());

        await FilePublication.Write(target, overwrite: false, static stream => IO.liftVAsync(env => stream.WriteAsync("first"u8.ToArray(), env.Token).ToUnit())).RunAsync(token);
        Assert.Equal("first", await File.ReadAllTextAsync(target, token));

        _ = await Expect.FailReasonAsync(FilePublication.Write(target, overwrite: false, replace), RhinoReason.Taken);
        Assert.Equal("first", await File.ReadAllTextAsync(target, token));
        Assert.Equal((string)target, Assert.Single(Directory.EnumerateFiles(target.Folder)));

        await FilePublication.Write(target, overwrite: true, replace).RunAsync(token);
        Assert.Equal("replaced", await File.ReadAllTextAsync(target, token));
        Assert.Equal((string)target, Assert.Single(Directory.EnumerateFiles(target.Folder)));
    }

    [Fact]
    public async Task FilePublicationCancelsEncodingAndKeepsTheExistingFile() {
        CancellationToken token = TestContext.Current.CancellationToken;
        using CancellationTokenSource cancellation = CancellationTokenSource.CreateLinkedTokenSource(token);
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        OutputPath target = OutputPath.Of(Path.Combine(folder.FullName, "artifact.txt")).ThrowIfFail();
        await File.WriteAllTextAsync(target, "original", token);

        IO<Unit> write = FilePublication.Write(target, overwrite: true, stream => IO.liftVAsync(async environment => {
            await stream.WriteAsync("partial"u8.ToArray(), environment.Token).ConfigureAwait(false);
            await cancellation.CancelAsync().ConfigureAwait(false);
            Assert.True(environment.Token.IsCancellationRequested);
            environment.Token.ThrowIfCancellationRequested();
            return unit;
        }));
        _ = await Assert.ThrowsAnyAsync<OperationCanceledException>(() => write.RunAsync(cancellation.Token).AsTask());

        Assert.Equal("original", await File.ReadAllTextAsync(target, token));
        Assert.Equal((string)target, Assert.Single(Directory.EnumerateFiles(folder.FullName)));
    }

    // --- [CONTENT_KEYS_AND_CONVERSIONS]

    [Fact]
    public void ContentKeysNormalizeNegativeZeroAndNanAndSeparateLengthPrefixedFields() {
        Assert.Equal(
            ContentKeys.Of<NamingAndPublicationTests>(static hash => hash.Number(0d)),
            ContentKeys.Of<NamingAndPublicationTests>(static hash => hash.Number(-0d)));
        Assert.Equal(
            ContentKeys.Of<NamingAndPublicationTests>(static hash => hash.Number(double.NaN)),
            ContentKeys.Of<NamingAndPublicationTests>(static hash => hash.Number(BitConverter.Int64BitsToDouble(0x7ff8_0000_0000_0001L))));
        Assert.NotEqual(
            ContentKeys.Of<NamingAndPublicationTests>(static hash => hash.Text("ab").Text("c")),
            ContentKeys.Of<NamingAndPublicationTests>(static hash => hash.Text("a").Text("bc")));
    }

    [Fact]
    public void WholeRequiresAnExactNonnegativeCountThatFitsInAnInteger() {
        Assert.Equal(4, Conversions.Whole(FromSeconds(2), FromMilliseconds(500)).ThrowIfFail());
        Assert.Equal(0, Conversions.Whole(Zero, FromSeconds(1)).ThrowIfFail());
        Assert.Equal(int.MaxValue, Conversions.Whole(FromNanoseconds(int.MaxValue), Epsilon).ThrowIfFail());
        _ = Expect.FailedReason(Conversions.Whole(FromNanoseconds(int.MaxValue) + Epsilon, Epsilon), RhinoReason.OutOfRange);
        _ = Expect.FailedReason(Conversions.Whole(FromSeconds(1), Zero), RhinoReason.OutOfRange);
        _ = Expect.FailedReason(Conversions.Whole(FromMilliseconds(10), FromMilliseconds(3)), RhinoReason.OutOfRange);
        _ = Expect.FailedReason(Conversions.Whole(FromSeconds(-1), FromSeconds(1)), RhinoReason.OutOfRange);
    }

    [Fact]
    public void UniquePreservesOrderAndRejectsRepeatedKeys() {
        Assert.Equal(Seq("b", "a"), Conversions.Unique(Seq("b", "a"), identity).ThrowIfFail());
        _ = Expect.FailedReason(Conversions.Unique(Seq("a", "b", "a"), identity), RhinoReason.Repeated);
    }

    [Fact]
    public void WithinAcceptsOnlyIndicesBelowTheCount() {
        Assert.Equal(unit, Conversions.Within(0, 3).ThrowIfFail());
        Assert.Equal(unit, Conversions.Within(2, 3).ThrowIfFail());
        _ = Expect.FailedReason(Conversions.Within(0, 0), RhinoReason.OutOfRange);
        _ = Expect.FailedReason(Conversions.Within(-1, 3), RhinoReason.OutOfRange);
        _ = Expect.FailedReason(Conversions.Within(3, 3), RhinoReason.OutOfRange);
    }
}
