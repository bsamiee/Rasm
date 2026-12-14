using System.Globalization;
using BenchmarkDotNet.Attributes;
using Microsoft.Extensions.Configuration;
using Rasm.Benchmarking;

namespace Rasm.Telemetry.Benchmarks;

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Startup")]
public class LogSettingsBenchmarks {
    private readonly IConfiguration _settings = new ConfigurationBuilder().AddInMemoryCollection().Build();
    private Seq<string> _roots = [];

    [Params(4, 128)]
    public int Categories { get; init; }

    [GlobalSetup]
    public void Prepare() {
        _roots = toSeq(Range(0, Categories)).Map(static index => string.Create(CultureInfo.InvariantCulture, $"Render.Passes.Stage{index}")).Strict();
        _settings["LOG_FILTER"] = string.Join(',', _roots.Map(static root => $"{root}={nameof(LogLevel.Warning)}"));
        Verify();
    }

    [Benchmark]
    public LogSettings Read() => LogSettings.Read(_settings, nameof(LogSettingsBenchmarks), _roots);

    [GlobalCleanup]
    public void Verify() {
        LogSettings settings = Read();
        DigestValidator.Require(nameof(Read), settings.Rejected.IsEmpty && settings.Rules.Count == Categories * 2 &&
            settings.Rules.Skip(Categories).ForAll(static rule => rule.LogLevel is LogLevel.Warning));
    }
}
