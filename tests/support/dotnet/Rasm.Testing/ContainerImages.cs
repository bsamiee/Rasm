using System.Collections.Frozen;
using System.Security.Cryptography;
using System.Text.Json;

namespace Rasm.Testing;

public static class ContainerImages {
    private const string ManifestName = "package.json";
    private const string ImagePath = "nx.metadata.docker.images";
    private static readonly Lazy<FrozenDictionary<string, string>> s_images = new(() => {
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
            element.ValueKind == JsonValueKind.Object && element.TryGetProperty(property, out JsonElement child) && child.ValueKind == JsonValueKind.Object
                ? child
                : throw new InvalidDataException($"{ManifestName} must define the {ImagePath} object."));
        return images.EnumerateObject().ToFrozenDictionary(
            static image => image.Name,
            static image => image.Value.ValueKind == JsonValueKind.String && image.Value.GetString() is { } reference && HasDigest(reference)
                ? reference
                : throw new InvalidDataException($"{ManifestName} {ImagePath}.{image.Name} must specify an image with a SHA-256 digest."),
            StringComparer.Ordinal);

        static bool HasDigest(string reference) {
            const string algorithm = "@sha256:";
            int separator = reference.IndexOf('@');
            ReadOnlySpan<char> suffix = separator > 0 ? reference.AsSpan(separator) : [];
            return suffix.Length == algorithm.Length + SHA256.HashSizeInBytes * 2 &&
                suffix.StartsWith(algorithm, StringComparison.Ordinal) &&
                suffix[algorithm.Length..].IndexOfAnyExcept("0123456789abcdef") < 0;
        }
    }
}
