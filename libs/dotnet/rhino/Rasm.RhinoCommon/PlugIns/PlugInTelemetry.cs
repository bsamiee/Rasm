using System.Reflection;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.Configuration.EnvironmentVariables;
using Microsoft.Extensions.DependencyInjection;
using OpenTelemetry;
using OpenTelemetry.Metrics;
using OpenTelemetry.Resources;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.Telemetry;
using Rhino;
using Rhino.PlugIns;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.PlugIns;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class PlugInTelemetry {
    public static Func<Either<Skin, PlugIn>, Assembly, IO<ILogger>> Logger(params Seq<string> instrumentation)
        => (host, assembly) => Composed(host, assembly.GetName(), instrumentation);

    private static IO<ILogger> Composed(Either<Skin, PlugIn> host, AssemblyName assembly, Seq<string> instrumentation)
        => from name in IO.lift(() => Conversions.Required(assembly.Name))
           let sources = instrumentation.Prepend(name).Distinct(StringComparer.Ordinal).ToArray()
           from node in IO.lift(() => host.Match(
               Left: static Fin<SettingsNode> (skin) => new SettingsNode(new SettingsRoot.SkinNode(skin)),
               Right: static plugIn => Conversions.Identified(plugIn.GetType().Assembly).Map(static id => new SettingsNode(new SettingsRoot.PlugInNode(id)))))
           from provider in IO.lift(() => new SettingsConfigurationProvider(node))
           from seeded in provider.Refresh
           from settings in use(() => new ConfigurationRoot([
               provider,
               new EnvironmentVariablesConfigurationProvider(TraceEnvironment.Key(Some(name), "")),
           ]))
           from configuration in use(() => new ConfigurationRoot([
               new EnvironmentVariablesConfigurationProvider(),
               new ChainedConfigurationProvider(new ChainedConfigurationSource { Configuration = settings }),
           ]))
           from reloaded in node.Saved.Within(_ => provider.Refresh >> IO.lift(settings.Reload).OnMainThread)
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
