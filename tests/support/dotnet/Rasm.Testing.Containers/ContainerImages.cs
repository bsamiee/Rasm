using System.Collections.Generic;
using System.Text.Json;

namespace Rasm.Testing.Containers;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class ContainerImages {
    private const string Manifest = "package.json";
    private const string ReaperVariable = "TESTCONTAINERS_RYUK_CONTAINER_IMAGE";

    private static readonly Lazy<JsonElement> s_images = new(static () => {
        using Stream stream = typeof(ContainerImages).Assembly.GetManifestResourceStream(Manifest) ?? throw new InvalidOperationException($"{Manifest} is not embedded.");
        using JsonDocument document = JsonDocument.Parse(stream);
        JsonElement images = document.RootElement.GetProperty("nx").GetProperty("metadata").GetProperty("docker").GetProperty("images").Clone();
        if (string.IsNullOrEmpty(Environment.GetEnvironmentVariable(ReaperVariable)) && images.TryGetProperty("ryuk", out JsonElement ryuk) && ryuk.GetString() is { } reference)
            Environment.SetEnvironmentVariable(ReaperVariable, reference);
        return images;
    });

    public static string Pinned(string name)
        => s_images.Value.TryGetProperty(name, out JsonElement image) && image.GetString() is { } reference
            ? reference
            : throw new KeyNotFoundException($"{Manifest} pins no container image named '{name}'.");
}
