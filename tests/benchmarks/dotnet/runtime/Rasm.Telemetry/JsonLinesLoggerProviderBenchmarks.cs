using System.Collections.Generic;
using System.Text.Json;
using BenchmarkDotNet.Attributes;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Rasm.Benchmarking;

namespace Rasm.Telemetry.Benchmarks;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record JsonLinesLoggerProviderCase(string Name, LogLevel Level, int Values) {
    public override string ToString() => Name;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Logging")]
public partial class JsonLinesLoggerProviderBenchmarks {
    private const string Service = "rasm-benchmark";
    private const string Category = "Rasm.Telemetry.Benchmarks";
    private DirectoryInfo? _folder;
    private ServiceProvider? _services;
    private ILogger? _logger;
    private Action<ILogger, LogLevel> _write = static (_, _) => { };
    private string _path = "";
    private ulong _expected;

    [ParamsSource(nameof(Cases))]
    public JsonLinesLoggerProviderCase Case { get; init; } = Cases().First();

    public static IEnumerable<JsonLinesLoggerProviderCase> Cases() => [new("filtered", LogLevel.Debug, 1), new("written-1", LogLevel.Information, 1), new("written-8", LogLevel.Information, 8)];

    [GlobalSetup]
    public void Prepare() {
        DirectoryInfo folder = Directory.CreateTempSubdirectory("rasm-telemetry-benchmark-");
        IConfiguration settings = new ConfigurationBuilder().AddInMemoryCollection([new KeyValuePair<string, string?>("OUTPUT_DIR", folder.FullName)]).Build();
        ServiceProvider services = new ServiceCollection().AddLogging(builder => builder.AddJsonLines(settings, Service, None, [Category])).BuildServiceProvider();
        (_folder, _services, _path) = (folder, services, Path.Join(UserFolder.Log.Of(settings, Service), $"{Service}.log"));
        _logger = services.GetRequiredService<ILoggerFactory>().CreateLogger(Category);
        _write = Case.Values switch {
            1 => static (logger, level) => Placed(logger, level, "A-101"),
            _ => static (logger, level) => Placed(logger, level, "A-101", "A", "L01", "1:100", "C", "P1-RSM", 12, 0.75d),
        };
        _expected = Digest();
    }

    [Benchmark]
    public Unit Log() {
        _write(ProceduralFixtures.Required(_logger), Case.Level);
        return unit;
    }

    [GlobalCleanup]
    public void Verify() {
        DigestValidator.RequireEqual(Case.Name, _expected, Digest());
        ProceduralFixtures.Required(_services).Dispose();
        ProceduralFixtures.Required(_folder).Delete(recursive: true);
    }

    private ulong Digest() {
        _ = Log();
        Seq<string> lines = File.Exists(_path) ? Lines(_path) : [];
        DigestValidator.Require(Case.Name, (Case.Level, lines.IsEmpty) is (LogLevel.Debug, true) or (LogLevel.Information, false));
        return TelemetryFixtures.Digest(Case.Name, lines.Last.Map(Record).IfNone("filtered"));
    }

    private static Seq<string> Lines(string path) {
        using StreamReader reader = new(new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete));
        return toSeq(reader.ReadToEnd().Split('\n', StringSplitOptions.RemoveEmptyEntries));
    }

    private static string Record(string line) {
        using JsonDocument record = JsonDocument.Parse(line);
        JsonElement root = record.RootElement;
        return string.Join(' ', Seq(root.GetProperty("severity_text").GetString() ?? "", root.GetProperty("body").GetString() ?? "")
            + toSeq(root.TryGetProperty("attributes", out JsonElement attributes) ? attributes.EnumerateObject().Select(static attribute => attribute.Name).Order(StringComparer.Ordinal) : Enumerable.Empty<string>()));
    }

    [LoggerMessage(Message = "Placed sheet {Sheet}")]
    private static partial void Placed(ILogger logger, LogLevel level, string sheet);

    [LoggerMessage(Message = "Placed sheet {Sheet} of {Discipline} on {Storey} at {Scale} revision {Revision} in {Series} with {Count} sheets at {Coverage} coverage")]
    private static partial void Placed(ILogger logger, LogLevel level, string sheet, string discipline, string storey, string scale, string revision, string series, int count, double coverage);
}
