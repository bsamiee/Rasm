using System.Diagnostics;
using System.Globalization;
using System.Text.Json;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Options;
using NLog.Config;
using NLog.Extensions.Logging;
using NLog.Layouts;
using NLog.Targets;
using OpenTelemetry.Resources;

namespace Rasm.Telemetry;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Logging {
    extension(ILoggingBuilder builder) {
        public ILoggingBuilder AddJsonLines(
            IConfiguration settings, string name, Seq<string> roots, Resource? resource = null, Option<LogLevel> mirror = default, Action<LoggingConfiguration>? configure = null)
            => builder.AddJsonLines(settings, name, configuration => LogSettings.Read(configuration, name, roots), resource, mirror, configure);

        public ILoggingBuilder AddJsonLines(
            IConfiguration settings, string name, Func<IConfiguration, LogSettings> read, Resource? resource = null, Option<LogLevel> mirror = default,
            Action<LoggingConfiguration>? configure = null, Func<Layout>? body = null) {
            string attributes = ResourceJson(resource ?? ResourceBuilder.CreateEmpty().AddService(name).AddProcessDetector().Build());
            builder.Services.AddRedaction();
            builder.Services.AddProcessLogEnricher()
                .AddOptions()
                .AddSingleton(static _ => new NLog.LogFactory { AutoShutdown = false })
                .AddSingleton<IOptionsChangeTokenSource<LoggerFilterOptions>>(new ConfigurationChangeTokenSource<LoggerFilterOptions>(settings))
                .AddSingleton<IConfigureOptions<LoggerFilterOptions>>(services => Reloaded(services.GetRequiredService<NLog.LogFactory>(),
                    toSeq(services.GetServices<SettingRejection>()).Strict(), () => read(settings), attributes, mirror, configure, body));
            ILoggingBuilder logging = builder.EnableEnrichment().EnableRedaction().AddNLog(
                new NLogProviderOptions { CaptureEventId = EventIdCaptureType.None, RemoveLoggerFactoryFilter = false },
                static services => services.GetRequiredService<NLog.LogFactory>());
            return settings.GetSection("RandomProbabilisticSampler").Exists() ? logging.AddRandomProbabilisticSampler(settings) : logging;
        }
    }

    // --- [RECORDS]

    public static JsonLayout JsonLines(Resource resource, Layout? body = null) => JsonLines(ResourceJson(resource), body);

    private static string ResourceJson(Resource resource)
        => JsonSerializer.Serialize(ImmutableDictionary<string, object>.Empty.WithComparers(StringComparer.Ordinal).SetItems(resource.Attributes));

    private static JsonLayout JsonLines(string resource, Layout? body) {
        JsonLayout attributes = new() {
            RenderEmptyObject = false,
            IncludeEventProperties = true,
            IncludeScopeProperties = true,
            Attributes = {
                ExceptionField("exception.type", static entry => entry.Exception?.GetType().FullName),
                ExceptionField("exception.message", static entry => entry.Exception?.Message),
                ExceptionField("exception.stacktrace", static entry => entry.Level >= NLog.LogLevel.Error ? entry.Exception?.ToString() : null),
            },
        };
        attributes.ExcludeProperties.UnionWith(attributes.Attributes.Select(static attribute => attribute.Name));
        return new() {
            Attributes = {
                new JsonAttribute("timestamp", "${date:universalTime=true:format=yyyy-MM-ddTHH\\:mm\\:ss.ffffffZ}"),
                new JsonAttribute("severity_text", "${level:uppercase=true}"),
                new JsonAttribute("severity_number", Layout<int>.FromMethod(static entry => entry.Level.Ordinal * 4 + 1, LayoutRenderOptions.ThreadAgnostic), encode: false),
                new JsonAttribute("body", body ?? "${message:raw=true}"),
                new JsonAttribute("scope", "${logger}"),
                Trace("trace_id", static activity => activity.TraceId.ToHexString()),
                Trace("span_id", static activity => activity.SpanId.ToHexString()),
                Trace("trace_flags", static activity => ((byte)activity.ActivityTraceFlags).ToString("x2", CultureInfo.InvariantCulture)),
                new JsonAttribute("attributes", attributes),
                new JsonAttribute("resource", Layout.FromLiteral(resource), encode: false),
            },
        };
    }

    private static JsonAttribute Trace(string key, Func<Activity, string> read)
        => new(key, Layout<string?>.FromMethod(_ => Activity.Current is { TraceId: var trace, SpanId: var span } activity && trace != default && span != default
            ? read(activity)
            : null));

    private static JsonAttribute ExceptionField(string key, Func<NLog.LogEventInfo, string?> read)
        => new(key, Layout<string?>.FromMethod(entry => read(entry)
            ?? (entry.HasProperties && entry.Properties.TryGetValue(key, out object? value) && value is string text ? text
                : NLog.ScopeContext.TryGetProperty(key, out object? scoped) && scoped is string detail ? detail : null)));

    // --- [RELOAD]

    private static ConfigureOptions<LoggerFilterOptions> Reloaded(NLog.LogFactory factory, Seq<SettingRejection> startup, Func<LogSettings> read,
        string resource, Option<LogLevel> mirror, Action<LoggingConfiguration>? configure, Func<Layout>? body) {
        Lock gate = new();
        ImmutableHashSet<SettingRejection> reported = [];
        (LogDestination Destination, LoggingConfiguration Configuration)? active = null;
        return new(filters => {
            lock (gate) {
                LogSettings current = read();
                Seq<SettingRejection> rejected = active is null ? current.Rejected + startup : current.Rejected;
                if (active is not { } previous || previous.Destination != current.Destination || !ReferenceEquals(factory.Configuration, previous.Configuration)
                    || current.Destination is LogDestination.Custom || configure is not null || body is not null) {
                    LoggingConfiguration next = new(factory);
                    next.AddRuleForAllLevels(current.Destination.Open(JsonLines(resource, body?.Invoke())));
                    _ = mirror.Filter(least => least is not LogLevel.None && current.Destination is not LogDestination.StandardError).Iter(least =>
                        next.AddRule(NLog.LogLevel.FromOrdinal((int)least), NLog.LogLevel.Fatal,
                            new ConsoleTarget { StdErr = true, Layout = "${message}${onexception:inner=\\: ${exception:format=Message}}" }));
                    configure?.Invoke(next);
                    factory.Configuration = next;
                    active = (current.Destination, next);
                }

                filters.MinLevel = current.MinimumLevel;
                _ = current.Rules.Iter(filters.Rules.Add);
                _ = rejected.Distinct().Where(rejection => !reported.Contains(rejection)).Iter(rejection =>
                    factory.GetLogger(nameof(LogSettings)).Warn(
                        "Setting {variable} ignored value {value}. Accepted values are {accepted}.", rejection.Setting, rejection.Value, rejection.Accepted));
                reported = reported.Union(rejected);
            }
        });
    }
}
