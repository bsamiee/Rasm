using System.Reflection;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.Configuration.EnvironmentVariables;
using Microsoft.Extensions.DependencyInjection;
using OpenTelemetry;
using OpenTelemetry.Metrics;
using OpenTelemetry.Resources;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.RhinoCommon.PlugIns;
using Rasm.Telemetry;
using Rhino;
using Rhino.PlugIns;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.Telemetry;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class PlugInTelemetry {
    public static Func<Either<Skin, PlugIn>, Assembly, IO<ILogger>> Logger(params Seq<string> instrumentation)
        => (host, assembly) => Composed(host, assembly.GetName(), instrumentation);

    private static IO<ILogger> Composed(Either<Skin, PlugIn> host, AssemblyName assembly, Seq<string> instrumentation)
        => from name in IO.lift(() => Conversions.Required(assembly.Name))
           let sources = instrumentation.Prepend(name).Distinct(StringComparer.Ordinal).ToArray()
           from node in IO.lift(() => host.Match(
               Left: static Fin<SettingsNode> (skin) => SettingsNode.Of(skin),
               Right: static plugIn => Conversions.Identified(plugIn.GetType().Assembly).Map(SettingsNode.Of)))
           from settings in use(() => new ConfigurationRoot([
               node.Build(new ConfigurationBuilder()),
               new EnvironmentVariablesConfigurationProvider(TraceEnvironment.Key(Some(name), "")),
           ]))
           from configuration in use(() => new ConfigurationRoot([
               new EnvironmentVariablesConfigurationProvider(),
               new ChainedConfigurationProvider(new ChainedConfigurationSource { Configuration = settings }),
           ]))
           from resource in IO.lift(() => ResourceBuilder.CreateEmpty().AddService(name, serviceVersion: assembly.Version?.ToString())
               .AddOperatingSystemDetector().AddProcessDetector().AddProcessRuntimeDetector().Build())
           from sdk in use(() => OpenTelemetrySdk.Create(sdk => sdk
               .ConfigureResource(target => target.AddAttributes(resource.Attributes))
               .WithTracing(tracing => tracing.AddSource(sources))
               .UseExporters(configuration, RhinoApp.IsInternetAccessAllowed ? [Exporters.OtlpExporter] : [])
               .Services
               .ConfigureOpenTelemetryMeterProvider(metrics => metrics.AddMeter(sources))
               .AddSingleton<IConfiguration>(configuration)
               .AddSingleton<ILoggerProvider, CommandWindowLoggerProvider>()
               .AddLogging(builder => builder.AddJsonLines(settings, name, [name], resource))))
           select sdk.GetLoggerFactory().CreateLogger(name);
}
