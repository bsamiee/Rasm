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
public partial class JsonLinesLoggerProviderBenchmarks : IDisposable {
    private const string Service = "rasm-benchmark";
    private const string Category = "Rasm.Telemetry.Benchmarks";
    private DirectoryInfo? _folder;
    private ConfigurationManager? _settings;
    private ServiceProvider? _services;
    private ILogger? _logger;
    private Action<ILogger, LogLevel> _write = static (_, _) => { };
    private string? _path;

    [ParamsSource(nameof(Cases))]
    public JsonLinesLoggerProviderCase Case { get; init; } = Cases().First();

    public static IEnumerable<JsonLinesLoggerProviderCase> Cases()
        => [new("filtered", LogLevel.Debug, 1), new("written-1", LogLevel.Information, 1), new("written-8", LogLevel.Information, 8)];

    [GlobalSetup]
    public void Prepare() {
        try {
            _folder = Directory.CreateTempSubdirectory(nameof(JsonLinesLoggerProviderBenchmarks));
            _settings = new ConfigurationManager();
            _settings["OUTPUT_DIR"] = _folder.FullName;
            _services = new ServiceCollection().AddLogging(builder => builder.AddJsonLines(_settings, Service, None, [Category])).BuildServiceProvider();
            _logger = _services.GetRequiredService<ILoggerFactory>().CreateLogger(Category);
            _path = Path.Join(UserFolder.Log.Of(_settings, Service), $"{Service}.log");
            _write = Case.Values switch {
                1 => static (logger, level) => Placed(logger, level, "A-101"),
                _ => static (logger, level) => Placed(logger, level, "A-101", "A", "L01", "1:100", "C", "P1-RSM", 12, 0.75d),
            };
        } catch {
            Dispose();
            throw;
        }
    }

    [Benchmark]
    public Unit Log() {
        _write(ProceduralFixtures.Required(_logger), Case.Level);
        return unit;
    }

    [GlobalCleanup]
    public void Verify() {
        try {
            Interlocked.Exchange(ref _services, value: null)?.Dispose();
            string path = ProceduralFixtures.Required(_path);
            string? first = File.Exists(path) ? File.ReadLines(path).FirstOrDefault() : null;
            DigestValidator.Require(Case.Name, (Case.Level, first) switch {
                (LogLevel.Debug, null) => true,
                (LogLevel.Information, { } line) => Matches(JsonElement.Parse(line)),
                _ => false,
            });
        } finally {
            Dispose();
        }
    }

    private bool Matches(JsonElement record) {
        (string body, JsonElement attributes) = Case.Values switch {
            1 => ("Placed sheet {Sheet}", JsonSerializer.SerializeToElement(new { Sheet = "A-101" })),
            _ => ("Placed sheet {Sheet} of {Discipline} on {Storey} at {Scale} revision {Revision} in {Series} with {Count} sheets at {Coverage} coverage",
                JsonSerializer.SerializeToElement(new { Sheet = "A-101", Discipline = "A", Storey = "L01", Scale = "1:100", Revision = "C", Series = "P1-RSM", Count = 12, Coverage = 0.75d })),
        };
        return record.GetProperty("severity_number").GetInt32() is 9
            && record.GetProperty("severity_text").ValueEquals("INFO")
            && record.GetProperty("scope").ValueEquals(Category)
            && record.GetProperty("resource").GetProperty("service.name").ValueEquals(Service)
            && record.GetProperty("body").ValueEquals(body)
            && JsonElement.DeepEquals(record.GetProperty("attributes"), attributes);
    }

    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        try {
            using ConfigurationManager? settings = disposing ? Interlocked.Exchange(ref _settings, value: null) : null;
            using ServiceProvider? services = disposing ? Interlocked.Exchange(ref _services, value: null) : null;
        } finally {
            (disposing ? Interlocked.Exchange(ref _folder, value: null) : null)?.Delete(recursive: true);
        }
    }

    [LoggerMessage(Message = "Placed sheet {Sheet}")]
    private static partial void Placed(ILogger logger, LogLevel level, string sheet);

    [LoggerMessage(Message = "Placed sheet {Sheet} of {Discipline} on {Storey} at {Scale} revision {Revision} in {Series} with {Count} sheets at {Coverage} coverage")]
    private static partial void Placed(ILogger logger, LogLevel level, string sheet, string discipline, string storey, string scale, string revision, string series, int count, double coverage);
}
