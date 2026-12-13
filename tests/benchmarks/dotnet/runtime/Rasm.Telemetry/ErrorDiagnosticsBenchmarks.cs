using System.Collections.Generic;
using BenchmarkDotNet.Attributes;
using Rasm.Benchmarking;

namespace Rasm.Telemetry.Benchmarks;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ErrorDiagnosticsCase(string Name, Func<Error> Failure) {
    public override string ToString() => Name;
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class FormattingLogger : ILogger {
    public string Record { get; private set; } = "";

    public IDisposable? BeginScope<TState>(TState state) where TState : notnull => null;

    public bool IsEnabled(LogLevel logLevel) => true;

    public void Log<TState>(LogLevel logLevel, EventId eventId, TState state, Exception? exception, Func<TState, Exception?, string> formatter) => Record = formatter(state, exception);
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("ErrorDiagnostics")]
public class ErrorDiagnosticsBenchmarks {
    private readonly FormattingLogger _logger = new();
    private Error _error = Errors.None;
    private ulong _expected;

    [ParamsSource(nameof(Cases))]
    public ErrorDiagnosticsCase Case { get; init; } = Cases().First();

    public static IEnumerable<ErrorDiagnosticsCase> Cases() => [
        new("fault", static () => Fault.Of(TelemetryFixtures.Reason, "station 7")),
        new("accumulated-16", static () => Accumulated(16)),
        new("accumulated-4096", static () => Accumulated(4_096)),
        new("thrown", static () => Fault.Of(TelemetryFixtures.Reason, typeof(FileStream), inner: Error.New(new IOException("disk full")))),
        new("cancelled", static () => Errors.Cancelled),
    ];

    [GlobalSetup]
    public void Prepare() {
        _error = Case.Failure();
        _expected = Digest();
    }

    [Benchmark]
    public Unit Failed() => _logger.Failed(_error);

    [GlobalCleanup]
    public void Verify() => DigestValidator.RequireEqual(Case.Name, _expected, Digest());

    private ulong Digest() {
        _ = Failed();
        string logged = _logger.Record;
        return _error is ManyErrors many &&
            (logged.AsSpan().Count('\n') + 1 != many.Errors.Count ||
             !logged.EndsWith(string.Join(Environment.NewLine, many.Errors.Map(static failure => failure.Message)), StringComparison.Ordinal))
            ? throw new InvalidDataException($"{Case.Name} did not record every accumulated error in order.")
            : TelemetryFixtures.Digest(Case.Name, logged);
    }

    private static Error Accumulated(int faults) => Error.Many(toSeq(Range(0, faults)).Map(static Error (index) => Fault.Of(TelemetryFixtures.Reason, "station", index)));
}
