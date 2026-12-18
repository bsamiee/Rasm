using System.Text.Json;
using System.Text.Json.Serialization;

namespace Rasm.Testing;

public sealed record ContainerImages(
    [property: JsonPropertyName("clickhouse")] string ClickHouse,
    [property: JsonPropertyName("rustfs")] string RustFs,
    string PgBouncer,
    string Valkey,
    string PostgresTextSearch) {
    public static ContainerImages Pinned { get; } = ReadManifest();

    private static ContainerImages ReadManifest() {
        using Stream manifest = typeof(ContainerImages).Assembly.GetManifestResourceStream(typeof(ContainerImages), "package.json")
            ?? throw new InvalidOperationException("Missing embedded package.json for container image pins.");
        using JsonDocument document = JsonDocument.Parse(manifest);
        return document.RootElement.GetProperty("nx").GetProperty("metadata").GetProperty("docker").GetProperty("images")
            .Deserialize(ImageManifestJson.Default.ContainerImages)
            ?? throw new JsonException("nx.metadata.docker.images must contain image pins.");
    }
}

[JsonSourceGenerationOptions(PropertyNamingPolicy = JsonKnownNamingPolicy.KebabCaseLower, RespectNullableAnnotations = true, RespectRequiredConstructorParameters = true)]
[JsonSerializable(typeof(ContainerImages))]
internal sealed partial class ImageManifestJson : JsonSerializerContext;
