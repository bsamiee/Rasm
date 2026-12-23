using System.Collections.Generic;
using System.Text;
using System.Text.Json;
using Xunit;

namespace Rasm.Testing.Containers.Tests;

// --- [TESTS] ---------------------------------------------------------------------------

public sealed class ContainerImagesTests {
    private const string Digest = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";

    private static FrozenDictionary<string, string> ReadPins(string entries) {
        using MemoryStream manifest = new(Encoding.UTF8.GetBytes($$"""{"nx":{"metadata":{"docker":{"images":{ {{entries}} } } } } }"""), writable: false);
        return ContainerImages.ReadManifest(manifest);
    }

    [Fact]
    public void ResolvesTheEmbeddedImageByItsExactAlias() {
        Assert.StartsWith("rustfs/rustfs:", ContainerImages.Pinned("rustfs"), StringComparison.Ordinal);
        Assert.Throws<KeyNotFoundException>(static () => ContainerImages.Pinned("RustFs"));
    }

    [Fact]
    public void PreservesBothTaggedAndDigestOnlyReferencesAfterTheStreamCloses() {
        string tagged = $"registry.example:5000/team/image:preview@sha256:{Digest}";
        string digestOnly = $"image@sha256:{Digest}";
        FrozenDictionary<string, string> pins = ReadPins($$""" "api":"{{tagged}}","Api":"{{digestOnly}}" """);
        Assert.Equal(tagged, pins["api"]);
        Assert.Equal(digestOnly, pins["Api"]);
    }

    public static TheoryData<string> InvalidPins => [
        "null",
        "123",
        "\"image:preview\"",
        $"\"image@sha512:{Digest}\"",
        $"\"image@sha256:{Digest[..^1]}\"",
        $"\"image@sha256:{Digest.ToUpperInvariant()}\"",
        $"\"image@nested@sha256:{Digest}\"",
        $"\"@sha256:{Digest}\"",
    ];

    [Theory]
    [MemberData(nameof(InvalidPins))]
    public void FailsDuringDecodeAndIdentifiesTheMalformedAlias(string pin) {
        InvalidDataException error = Assert.Throws<InvalidDataException>(() => ReadPins($$""" "valid":"image@sha256:{{Digest}}","broken":{{pin}} """));
        Assert.Contains("nx.metadata.docker.images.broken", error.Message, StringComparison.Ordinal);
    }

    [Fact]
    public void RejectsAnAliasDeclaredTwice()
        => Assert.ThrowsAny<JsonException>(static () => ReadPins($$""" "api":"first@sha256:{{Digest}}","api":"second@sha256:{{Digest}}" """));
}
