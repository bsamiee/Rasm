using System.Buffers;
using System.Collections.Generic;
using System.Security.Cryptography;
using System.Text.Json;

namespace Rasm.Testing.Containers;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ContainerImages {
    private const string ManifestName = "package.json";
    private const string ImagePath = "nx.metadata.docker.images";
    private static readonly SearchValues<char> s_hex = SearchValues.Create("0123456789abcdef");
    private static readonly Lazy<FrozenDictionary<string, string>> s_images = new(static () => {
        using Stream stream = typeof(ContainerImages).Assembly.GetManifestResourceStream(ManifestName)
            ?? throw new InvalidOperationException($"Missing embedded {ManifestName} for container image pins.");
        return ReadManifest(stream);
    });

    public static string Pinned(string name) => s_images.Value.TryGetValue(name, out string? reference)
        ? reference
        : throw new KeyNotFoundException($"{ManifestName} {ImagePath} has no image named '{name}'.");

    internal static FrozenDictionary<string, string> ReadManifest(Stream manifest) {
        using JsonDocument document = JsonDocument.Parse(manifest, new JsonDocumentOptions { AllowDuplicateProperties = false });
        JsonElement images = ImagePath.Split('.').Aggregate(document.RootElement, static (element, property) =>
            element.ValueKind is JsonValueKind.Object && element.TryGetProperty(property, out JsonElement child) && child.ValueKind is JsonValueKind.Object
                ? child
                : throw new InvalidDataException($"{ManifestName} must define the {ImagePath} object."));
        return images.EnumerateObject().ToFrozenDictionary(
            static image => image.Name,
            static image => image.Value.ValueKind is JsonValueKind.String && image.Value.GetString() is { } reference && HasDigest(reference)
                ? reference
                : throw new InvalidDataException($"{ManifestName} {ImagePath}.{image.Name} must specify an image with a SHA-256 digest."),
            StringComparer.Ordinal);

        static bool HasDigest(ReadOnlySpan<char> reference) {
            const string Algorithm = "@sha256:";
            int separator = reference.IndexOf('@');
            int digest = separator + Algorithm.Length;
            return separator > 0 && reference.Length - digest == SHA256.HashSizeInBytes * 2
                && reference[separator..].StartsWith(Algorithm, StringComparison.Ordinal)
                && !reference[digest..].ContainsAnyExcept(s_hex);
        }
    }
}
