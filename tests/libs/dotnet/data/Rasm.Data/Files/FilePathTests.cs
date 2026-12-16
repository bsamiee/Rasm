using Rasm.Data.Files;
using Rasm.Testing;
using Xunit;

namespace Rasm.Data.Tests.Files;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class FilePathTests {

    // --- [NAME_PART]

    [Theory]
    [InlineData("  Shot 01  ", "Shot 01")]
    [InlineData("a/b:c*d", "a_b_c_d")]
    [InlineData("..keep..", "..keep..")]
    public void NamePartSanitizesReservedCharactersAndPreservesValidText(string raw, string expected) => Assert.Equal(expected, NamePart.From(raw).ThrowIfFail().To());

    [Theory]
    [InlineData("")]
    [InlineData("   ")]
    [InlineData(".")]
    [InlineData("...")]
    public void NamePartRejectsBlankAndAllDotsNames(string raw) => _ = Expect.FailedReason(NamePart.From(raw), DataReason.Invalid);

    // --- [FILE_EXTENSION]

    [Fact]
    public void FileExtensionAcceptsLeadingDotSingleExtension() => Assert.Equal(".png", FileExtension.From(".png").ThrowIfFail().To());

    [Theory]
    [InlineData("")]
    [InlineData(".")]
    [InlineData("png")]
    [InlineData(".tar.gz")]
    [InlineData(".a/b")]
    public void FileExtensionRejectsMissingDotNestedDotsAndReservedChars(string raw) => _ = Expect.FailedReason(FileExtension.From(raw), DataReason.Invalid);
}
