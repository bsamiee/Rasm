using CsCheck;
using Rasm.RhinoCommon.Document.Files;
using Rasm.Testing;
using Xunit;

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
        Seq<NamePart> scope = [NamePart.Validated("cam1").ThrowIfFail()];
        Seq<NamePart> parts = [NamePart.Validated("beauty").ThrowIfFail()];
        FileExtension extension = FileExtension.Validated(".exr").ThrowIfFail();

        Assert.Equal(None, convention.VersionOf(stem, scope, "unrelated_v001.exr"));
        Gen.Int[1, 9999].Select(Gen.Int[0, 999]).Sample((versionNumber, frameNumber) => {
            OutputVersion version = OutputVersion.Validated(versionNumber).ThrowIfFail();
            SequenceNumber sequence = SequenceNumber.Validated(frameNumber).ThrowIfFail();
            OutputName name = new(scope, new OutputVersioning.Pinned(version), parts, Some(sequence), extension);

            string composed = convention.Compose(stem, name, Some(version));
            Assert.Equal(Some(version), convention.VersionOf(stem, scope, composed));
        });
    }

    [Fact]
    public void OutputFolderAndStemResolveAbsoluteAndBesideDocumentPaths() {
        string qualified = Path.Join(Path.GetTempPath(), "rasm-out");
        OutputFolder absolute = OutputFolder.Validated(qualified).ThrowIfFail();
        Assert.Equal(qualified, absolute.Of(None).ThrowIfFail());
        Assert.Equal(qualified, absolute.ToValue());

        _ = Expect.FailedReason(OutputFolder.Validated("relative/dir").ThrowIfFail().Of(None), RhinoReason.Unqualified);

        OutputFolder beside = OutputFolder.Validated("//renders/final").ThrowIfFail();
        Assert.Equal("//renders/final", beside.ToValue());
        _ = Expect.FailedReason(beside.Of(None), RhinoReason.Missing);
        string docPath = Path.Join(Path.GetTempPath(), "project", "tower.3dm");
        Assert.Equal(Path.Join(Path.GetTempPath(), "project", "renders", "final"), beside.Of(Some(docPath)).ThrowIfFail());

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
    public async Task FilePublicationEnforcesOverwriteFalseAsTakenAndCleansTempFile() {
        DirectoryInfo folder = await fixtures.TakeAsync(Fixtures.Folder);
        OutputPath target = OutputPath.Of(Path.Combine(folder.FullName, "sub", "artifact.txt")).ThrowIfFail();

        await FilePublication.Write(target, overwrite: false, static stream => IO.liftAsync(async env => {
            await stream.WriteAsync("first"u8.ToArray(), env.Token).ConfigureAwait(false);
            return unit;
        })).RunAsync(TestContext.Current.CancellationToken);

        Assert.Equal("first", await File.ReadAllTextAsync(target, TestContext.Current.CancellationToken));

        _ = await Expect.FailReasonAsync(
            FilePublication.Write(target, overwrite: false, static stream => IO.liftAsync(async env => {
                await stream.WriteAsync("second"u8.ToArray(), env.Token).ConfigureAwait(false);
                return unit;
            })),
            RhinoReason.Taken);

        Assert.Equal("first", await File.ReadAllTextAsync(target, TestContext.Current.CancellationToken));
        Assert.Empty(Directory.EnumerateFiles(target.Folder, "*.tmp"));

        await FilePublication.Write(target, overwrite: true, static stream => IO.liftAsync(async env => {
            await stream.WriteAsync("replaced"u8.ToArray(), env.Token).ConfigureAwait(false);
            return unit;
        })).RunAsync(TestContext.Current.CancellationToken);
        Assert.Equal("replaced", await File.ReadAllTextAsync(target, TestContext.Current.CancellationToken));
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
        UInt128 posZero = ContentKeys.Of<NamingAndPublicationTests>(static h => h.Number(0d));
        UInt128 negZero = ContentKeys.Of<NamingAndPublicationTests>(static h => h.Number(-0d));
        Assert.Equal(posZero, negZero);

        UInt128 nanA = ContentKeys.Of<NamingAndPublicationTests>(static h => h.Number(double.NaN));
        UInt128 nanB = ContentKeys.Of<NamingAndPublicationTests>(static h => h.Number(BitConverter.Int64BitsToDouble(unchecked((long)0x7ff8_0000_0000_0001UL))));
        Assert.Equal(nanA, nanB);

        UInt128 splitA = ContentKeys.Of<NamingAndPublicationTests>(static h => h.Text("ab").Text("c"));
        UInt128 splitB = ContentKeys.Of<NamingAndPublicationTests>(static h => h.Text("a").Text("bc"));
        Assert.NotEqual(splitA, splitB);
    }

    [Fact]
    public void ConversionsWholeUniqueAndWithinEnforceExactBoundaries() {
        Assert.Equal(4, Conversions.Whole(NodaTime.Duration.FromSeconds(2), NodaTime.Duration.FromMilliseconds(500)).ThrowIfFail());
        Assert.Equal(0, Conversions.Whole(NodaTime.Duration.Zero, NodaTime.Duration.FromSeconds(1)).ThrowIfFail());
        _ = Expect.FailedReason(Conversions.Whole(NodaTime.Duration.FromSeconds(1), NodaTime.Duration.Zero), RhinoReason.OutOfRange);
        _ = Expect.FailedReason(Conversions.Whole(NodaTime.Duration.FromMilliseconds(10), NodaTime.Duration.FromMilliseconds(3)), RhinoReason.OutOfRange);
        _ = Expect.FailedReason(Conversions.Whole(NodaTime.Duration.FromSeconds(-1), NodaTime.Duration.FromSeconds(1)), RhinoReason.OutOfRange);

        Assert.Equal(Seq("a", "b"), Conversions.Unique(Seq("a", "b"), identity).ThrowIfFail());
        _ = Expect.FailedReason(Conversions.Unique(Seq("a", "b", "a"), identity), RhinoReason.Repeated);

        Assert.True(Conversions.Within(0, 3).IsSucc);
        Assert.True(Conversions.Within(2, 3).IsSucc);
        _ = Expect.FailedReason(Conversions.Within(-1, 3), RhinoReason.OutOfRange);
        _ = Expect.FailedReason(Conversions.Within(3, 3), RhinoReason.OutOfRange);
    }
}
