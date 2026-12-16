using System.Diagnostics;
using System.Globalization;
using System.Text.Json;
using BenchmarkDotNet.Attributes;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.Logging.Abstractions;
using Rasm.Benchmarking;
using Rasm.Testing;

namespace Rasm.Telemetry.Benchmarks;

// --- [TYPES] ---------------------------------------------------------------------------

public enum LogRecordKind {
    Information = 0,
    TracedInformation = 1,
    RecordedFailure = 2,
}

// --- [OPERATIONS] ----------------------------------------------------------------------

[BenchmarkCategory("Logging")]
public partial class JsonLinesBenchmarks : IDisposable {
    private const string Service = "RenderQueue";
    private const string Category = Service + ".Frames";
    private const int Frame = 144;
    private const long PeakBytes = 1_536L << 20;
    private const string Destination = "Renders/Tower-North-Facade-Section-A/Frame-0144.exr";
    private const string Template = "Saved frame {Frame} to {Destination} with peak footprint {PeakBytes} bytes";
    private const int FailureCode = 409;
    private const string FailureMessage = "Frame export rejected";
    private const string ExceptionMessage = "Frame buffer write failed";
    private TemporaryFolder? _folder;
    private ConfigurationManager? _settings;
    private ILoggerFactory? _factory;
    private Activity? _activity;
    private ILogger _logger = NullLogger.Instance;
    private Error _failure = Error.Empty;
    private string? _path;

    [ParamsAllValues]
    public LogRecordKind Kind { get; init; }

    [GlobalSetup]
    public void Prepare() {
        try {
            TemporaryFolder folder = new();
            _folder = folder;
            ConfigurationManager settings = new() {
                ["OUTPUT_DIR"] = folder.Directory.FullName,
                ["LOG_SIZE"] = long.MaxValue.ToString(CultureInfo.InvariantCulture),
                ["LOG_AGE"] = "None",
            };
            _settings = settings;
            ILoggerFactory factory = LoggerFactory.Create(builder => builder.AddJsonLines(settings, Service, [Category]));
            _factory = factory;
            _logger = factory.CreateLogger(Category);
            _path = Path.Join(UserFolder.Log.Of(settings, Service), $"{Service}.log");
            _failure = Error.Many(Error.New(FailureCode, FailureMessage), Error.New(Thrown()));
            _activity = Kind switch {
                LogRecordKind.Information => null,
                LogRecordKind.TracedInformation or LogRecordKind.RecordedFailure => Started(),
            };
            _ = AppendRecord();
        } catch {
            Dispose();
            throw;
        }

        static Activity Started() {
            Activity activity = new Activity(nameof(AppendRecord)).SetIdFormat(ActivityIdFormat.W3C).Start();
            activity.ActivityTraceFlags = ActivityTraceFlags.Recorded;
            activity.IsAllDataRequested = false;
            return activity;
        }
    }

    [Benchmark]
    public Unit AppendRecord()
        => Kind switch {
            LogRecordKind.Information or LogRecordKind.TracedInformation => LogInformation(),
            LogRecordKind.RecordedFailure => _logger.Failed(_failure),
        };

    [GlobalCleanup]
    public void Verify() {
        try {
            using StreamReader rows = new(File.Open(DigestValidator.Required(_path), FileMode.Open, FileAccess.Read, FileShare.ReadWrite));
            _ = rows.ReadLine();
            string row = rows.ReadLine() ?? throw new InvalidDataException("The render log contains no measured append.");
            JsonElement record = JsonElement.Parse(row);
            JsonElement attributes = record.GetProperty("attributes");
            bool traced = _activity is { } span
                && record.GetProperty("trace_id").ValueEquals(span.TraceId.ToHexString())
                && record.GetProperty("span_id").ValueEquals(span.SpanId.ToHexString())
                && record.GetProperty("trace_flags").ValueEquals("01");
            bool matched = record.GetProperty("scope").ValueEquals(Category)
                && record.GetProperty("resource").GetProperty("service.name").ValueEquals(Service)
                && Kind switch {
                    LogRecordKind.Information => !record.TryGetProperty("trace_id", out _)
                        && !record.TryGetProperty("span_id", out _)
                        && !record.TryGetProperty("trace_flags", out _)
                        && record.GetProperty("severity_number").GetInt32() is 9
                        && record.GetProperty("severity_text").ValueEquals("INFO")
                        && record.GetProperty("body").ValueEquals(Template)
                        && attributes.GetProperty(nameof(Frame)).GetInt32() == Frame
                        && attributes.GetProperty(nameof(Destination)).ValueEquals(Destination)
                        && attributes.GetProperty(nameof(PeakBytes)).GetInt64() == PeakBytes,
                    LogRecordKind.TracedInformation => traced
                        && record.GetProperty("severity_number").GetInt32() is 9
                        && record.GetProperty("severity_text").ValueEquals("INFO")
                        && record.GetProperty("body").ValueEquals(Template)
                        && attributes.GetProperty(nameof(Frame)).GetInt32() == Frame
                        && attributes.GetProperty(nameof(Destination)).ValueEquals(Destination)
                        && attributes.GetProperty(nameof(PeakBytes)).GetInt64() == PeakBytes,
                    LogRecordKind.RecordedFailure => traced
                        && record.GetProperty("severity_number").GetInt32() is 17
                        && record.GetProperty("severity_text").ValueEquals("ERROR")
                        && record.GetProperty("body").ValueEquals("{CodeFunctionName} failed with {ErrorType}: {ErrorMessage}")
                        && attributes.GetProperty("code.function.name").ValueEquals(nameof(AppendRecord))
                        && attributes.GetProperty("error.type").ValueEquals(FailureCode.ToString(CultureInfo.InvariantCulture))
                        && attributes.GetProperty("error.message").ValueEquals(FailureMessage)
                        && attributes.GetProperty("exception.type").ValueEquals(typeof(InvalidOperationException).FullName)
                        && attributes.GetProperty("exception.message").ValueEquals(ExceptionMessage)
                        && attributes.GetProperty("exception.stacktrace").GetString() is { } stack
                        && stack.Contains(ExceptionMessage, StringComparison.Ordinal)
                        && stack.Contains(nameof(Thrown), StringComparison.Ordinal)
                        && !attributes.TryGetProperty("CodeFunctionName", out _)
                        && !attributes.TryGetProperty("ErrorType", out _)
                        && !attributes.TryGetProperty("ErrorMessage", out _),
                };
            DigestValidator.Require(nameof(AppendRecord), matched);
        } finally {
            Dispose();
        }
    }

    public void Dispose() {
        Dispose(disposing: true);
        GC.SuppressFinalize(this);
    }

    protected virtual void Dispose(bool disposing) {
        using TemporaryFolder? folder = disposing ? Interlocked.Exchange(ref _folder, value: null) : null;
        using ConfigurationManager? settings = disposing ? Interlocked.Exchange(ref _settings, value: null) : null;
        using ILoggerFactory? factory = disposing ? Interlocked.Exchange(ref _factory, value: null) : null;
        using Activity? activity = disposing ? Interlocked.Exchange(ref _activity, value: null) : null;
    }

    private Unit LogInformation() {
        Saved(_logger, Frame, Destination, PeakBytes);
        return unit;
    }

    private static Exception Thrown() {
        try {
            throw new InvalidOperationException(ExceptionMessage);
        } catch (InvalidOperationException failure) {
            return failure;
        }
    }

    [LoggerMessage(Level = LogLevel.Information, Message = Template)]
    private static partial void Saved(ILogger logger, int frame, string destination, long peakBytes);
}
