using System.Diagnostics;
using System.Reflection;
using System.Runtime.CompilerServices;
using System.Threading.Channels;
using Eto.Forms;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.Configuration.EnvironmentVariables;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.VisualStudio.Threading;
using OpenTelemetry;
using OpenTelemetry.Metrics;
using OpenTelemetry.Resources;
using Rasm.RhinoCommon.Persistence;
using Rasm.Telemetry;
using Rhino;
using Rhino.PlugIns;
using Rhino.Runtime;

namespace Rasm.RhinoCommon;

// --- [SERVICES] ------------------------------------------------------------------------

public static class Session {

    // --- [STATE]

    private sealed record Bound(Either<Skin, PlugIn> Host, Assembly Assembly, ActivitySource Activities, Lazy<Fin<ILogger>> Logger, EnvIO Scope, EnvIO Logging, JoinableTaskCollection Pending, Fin<NativeSession> Native) {
        public JoinableTaskFactory Starting { get; } = Pending.Context.CreateFactory(Pending);
    }

    private static readonly Lazy<Fin<JoinableTaskContext>> s_threading = new(static () => new JoinableTaskContext());
    private static readonly Atom<(Option<Bound> Current, Option<Bound> Closing)> s_state = Atom((Current: Option<Bound>.None, Closing: Option<Bound>.None));

    private static IO<JoinableTaskContext> Threading
        => IO.liftVAsync(static async environment => (s_threading.IsValueCreated || RhinoApp.IsOnMainThread
            ? s_threading.Value
            : await Application.Instance.InvokeAsync(static () => s_threading.Value).WaitAsync(environment.Token).ConfigureAwait(false)).ThrowIfFail());

    public static Option<PlugIn> BoundPlugIn => s_state.Value.Current.Bind(static bound => bound.Host.ToOption());

    public static PlugIn PlugIn => Read(static bound => bound.Host.IfLeft(static skin => throw new InvalidOperationException($"{skin.GetType().FullName} binds a skin session, not a plug-in")));

    public static Assembly Assembly => Read(static bound => bound.Assembly);

    public static ActivitySource Activities => Read(static bound => bound.Activities);

    public static ILogger Logger => Read(static bound => bound.Logger.Value.ThrowIfFail());

    private static EnvIO Scope => Read(static bound => bound.Scope);

    internal static Fin<NativeSession> Native
        => s_state.Value.Current.Match(Some: static bound => bound.Native, None: static () => Fault.Of(RhinoReason.Missing, typeof(NativeSession)));

    private static T Read<T>(Func<Bound, T> read)
        => s_state.Value.Current.Match(Some: read, None: static () => throw new InvalidOperationException($"{typeof(Session).Assembly.GetName().Name} holds no bound session"));

    // --- [LIFECYCLE]

    public static IO<Unit> Bind(PlugIn plugIn, Type definition, Seq<string> instrumentation = default) => Open(plugIn, definition, instrumentation);

    public static IO<Unit> Bind(Skin skin, Type definition, Seq<string> instrumentation = default) => Open(skin, definition, instrumentation);

    public static IO<Unit> Close
        => (from state in s_state.SwapIO(static state => (None, state.Current))
            from closed in state.Closing.Traverse(Release).As()
            select unit).Uninterruptible();

    private static IO<Unit> Open(Either<Skin, PlugIn> host, Type category, Seq<string> instrumentation)
        => from threading in Threading
           from name in IO.lift(Conversions.Required(category.Assembly.GetName().Name))
           from native in IO.lift<Fin<NativeSession>>(() => NativeSession.Open(host)).OnUiThread()
           from fresh in IO.lift(() => {
               (ActivitySource Activities, EnvIO Scope, EnvIO Logging) held = (Activities: new ActivitySource(name, category.Assembly.GetName().Version?.ToString()), Scope: EnvIO.New(token: CancellationToken.None), Logging: EnvIO.New(token: CancellationToken.None));
               return new Bound(
                   host, category.Assembly, held.Activities,
                   new(() => RunSafe(Composed(threading, host, category, held.Activities, instrumentation).Scoped(held.Logging), CancellationToken.None)),
                   held.Scope, held.Logging, threading.CreateCollection(), native);
           })
           from state in s_state.SwapIO(state => state.Current.IsSome ? state : (fresh, None))
           from taken in unless(state.Current.Exists(bound => ReferenceEquals(bound, fresh)), Release(fresh) >> IO.fail<Unit>(Fault.Of(RhinoReason.Taken, category))).As()
           select unit;

    private static IO<Unit> Release(Bound bound)
        => (Products.Each(Seq(
                IO.liftAsync(() => bound.Scope.Source.CancelAsync().ToUnit()),
                IO.liftAsync(() => bound.Pending.JoinTillEmptyAsync(CancellationToken.None).ToUnit()),
                IO.lift(bound.Scope.DisposeResources),
                bound.Native.Traverse(static native => IO.lift(native.Dispose).OnUiThread()).As().Map(unit),
                IO.lift(bound.Scope.DisposeNonResources),
                IO.lift(bound.Activities.Dispose))).Map(unit)
            | @catch(error => IO.lift(() => bound.Logger.Value.IfSucc(logger => logger.Failed(error, nameof(Close)))) >> IO.fail<Unit>(error)))
        .Finally(IO.lift(bound.Logging.Dispose));

    private static IO<ILogger> Composed(JoinableTaskContext threading, Either<Skin, PlugIn> host, Type category, ActivitySource activities, Seq<string> instrumentation)
        => from settings in use(() => new ConfigurationRoot([
            new PersistentSettingsConfigurationProvider(() => host.Match(Left: static skin => skin.Settings, Right: static plugIn => plugIn.Settings)),
            new EnvironmentVariablesConfigurationProvider(ProcessEnvironment.Key(Some(activities.Name), "")),
        ]))
           from configuration in use(() => new ConfigurationRoot([
               new EnvironmentVariablesConfigurationProvider(),
            new ChainedConfigurationProvider(new ChainedConfigurationSource { Configuration = settings }),
        ]))
           from reloaded in host.Match(Left: static _ => SettingsNode.Application, Right: static plugIn => new SettingsNode(new SettingsRoot.PlugInNode(plugIn.Id))).Saved
               .Attach(_ => IO.lift(settings.Reload).OnUiThread())
           from sdk in use(() => OpenTelemetrySdk.Create(sdk => sdk
               .WithTracing(tracing => tracing.AddSource([activities.Name, .. instrumentation]))
               .UseConfiguredExporters(configuration, RhinoApp.IsInternetAccessAllowed ? SignalExporter.Known : [], resource => resource
                   .AddService(activities.Name, serviceVersion: activities.Version)
                   .AddOperatingSystemDetector().AddProcessDetector().AddProcessRuntimeDetector())
               .Services
               .ConfigureOpenTelemetryMeterProvider(metrics => metrics.AddMeter([activities.Name, .. instrumentation]))
               .AddSingleton<IConfiguration>(configuration)
               .AddLogging(builder => builder.AddProvider(new CommandWindowLoggerProvider(threading)).AddJsonLines(settings, activities.Name, Optional(activities.Version), [activities.Name]))))
           select sdk.GetLoggerFactory().CreateLogger(category);

    // --- [EXECUTION]

    public static Fin<T> RunSafe<T>(IO<T> effect, CancellationToken token)
        => Joined(() => RunSafeAsync(effect, token));

    public static Task<Fin<T>> RunSafeAsync<T>(IO<T> effect, CancellationToken token, IDisposable? owned = null)
        => IO.liftVAsync(() => effect.RunAsync(token))
            .Finally(IO.lift(() => owned?.Dispose()))
            .RunSafeAsync().AsTask();

    private static Fin<T> Joined<T>(Func<Task<Fin<T>>> work)
        => (s_threading.IsValueCreated ? s_threading.Value : Threading.RunSafe()).Bind(threading => threading.Factory.Run(work));

    public static T Run<T>(IO<T> effect, T failed, [CallerMemberName] string member = "") => Run(() => Joined(() => effect.RunSafeAsync().AsTask()), failed, member);

    public static T Run<T>(Func<Fin<T>> work, T failed, [CallerMemberName] string member = "")
        => Try.lift(work).Run().IfFail(error => {
            Failed(error, member);
            return failed;
        });

    public static Unit Run<T>(IO<T> effect, [CallerMemberName] string member = "") => Run(effect.Map(unit), unit, member);

    public static T Operation<T>(string name, IO<T> effect, T failed)
        => Read(bound => {
            using Activity? activity = bound.Activities.StartActivity(name);
            return Run(effect, failed, name);
        });

    public static Unit Start<T>(IO<T> effect, [CallerMemberName] string member = "", IDisposable? owned = null) => ignore(StartAsync(effect, member, owned));

    public static Task<Fin<T>> StartAsync<T>(IO<T> effect, [CallerMemberName] string member = "", IDisposable? owned = null) => StartAsync(effect, member, owned, None);

    public static Task<Fin<T>> StartOperationAsync<T>(string name, IO<T> effect, IDisposable? owned = null, ActivityKind kind = ActivityKind.Internal, ActivityContext parent = default)
        => StartAsync(effect, name, owned, Some((kind, parent)));

    private static Task<Fin<T>> StartAsync<T>(IO<T> effect, string member, IDisposable? owned, Option<(ActivityKind Kind, ActivityContext Parent)> trace)
        => Read(bound => bound.Starting.RunAsync(async () => {
            CancellationToken token = bound.Scope.Token;
            bool closing = token.IsCancellationRequested;
            IO<T> work = trace.Fold(effect, (body, tracked) => IO.liftVAsync(async environment => {
                using Activity? activity = bound.Activities.StartActivity(member, tracked.Kind, tracked.Parent);
                return await body.RunAsync(environment).ConfigureAwait(false);
            }));
            Fin<T> answer = await RunSafeAsync(work, token, owned).ConfigureAwait(false);
            Conversions.Present(!closing, answer).Iter(held => held.IfFail(error => bound.Logger.Value.IfSucc(logger => logger.Failed(error, member))));
            return answer;
        }).Task);

    public static Unit Failed(Error error, [CallerMemberName] string member = "") => s_state.Value.Current.Iter(bound => bound.Logger.Value.IfSucc(held => held.Failed(error, member)));

    // --- [THREADS]

    extension<T>(IO<T> effect) {
        public IO<T> OnUiThread()
            => IO.liftVAsync(environment => s_threading.IsValueCreated && s_threading.Value.Exists(static held => held.IsOnMainThread) ? effect.RunAsync(environment) : SwitchedAsync(effect, environment));

        public IO<T> Scoped(EnvIO scope) => IO.liftVAsync(_ => effect.RunAsync(scope));

        public IO<T> Scoped(Resources resources) => IO.liftVAsync(async environment => {
            using EnvIO scope = EnvIO.New(resources, environment.Token, environment.Source, environment.SyncContext);
            return await effect.RunAsync(scope).ConfigureAwait(false);
        });

        public IO<T> Scoped() => IO.liftVAsync(_ => effect.RunAsync(Scope));
    }

    internal static IO<T> Waited<T>(Func<CancellationToken, Task<T>> wait, [CallerMemberName] string member = "")
        => from threading in Threading
           from free in IO.lift(() => Fault.Unless(!threading.IsMainThreadBlocked(), RhinoReason.Unavailable, member))
           from value in IO.liftAsync(environment => wait(environment.Token))
           select value;

    internal static IO<Unit> Waited(AsyncAutoResetEvent signal, [CallerMemberName] string member = "")
        => Waited(token => signal.WaitAsync(token).ToUnit(), member);

    internal static IO<Task<Fin<T>>> Detached<T>(IO<T> effect, CancellationToken token)
        => Threading.Map(threading => Task.Run(async () => {
            using JoinableTaskContext.RevertRelevance relevance = threading.SuppressRelevance();
            return await RunSafeAsync(effect, token).ConfigureAwait(false);
        }, token));

    private static async ValueTask<T> SwitchedAsync<T>(IO<T> effect, EnvIO environment) {
        JoinableTaskContext threading = await Threading.RunAsync(environment).ConfigureAwait(false);
        await threading.Factory.SwitchToMainThreadAsync(environment.Token);
        return await effect.RunAsync(environment).ConfigureAwait(false);
    }
}

[ProviderAlias("CommandWindow")]
internal sealed class CommandWindowLoggerProvider : ILoggerProvider {

    // --- [STATE]

    private const int Pending = 256;

    private readonly Channel<string> _lines = Channel.CreateBounded<string>(new BoundedChannelOptions(Pending) { SingleReader = true, FullMode = BoundedChannelFullMode.DropOldest });
    private readonly JoinableTask _drain;

    public CommandWindowLoggerProvider(JoinableTaskContext threading)
        => _drain = threading.Factory.RunAsync(() => Source.lift(_lines)
            .ReduceIO(unit, static (_, line) => IO.lift(() => RhinoApp.WriteLine(line)).OnUiThread().Map(static _ => Reduced.Continue(unit)))
            .RunAsync(CancellationToken.None)
            .AsTask());

    // --- [LOGGERS]

    public ILogger CreateLogger(string categoryName) => new CommandWindowLogger(categoryName, _lines.Writer);

    // --- [RELEASE]

    public void Dispose() {
        _lines.Writer.TryComplete();
        _drain.Join();
    }
}

internal sealed class CommandWindowLogger(string category, ChannelWriter<string> lines) : ILogger {
    public IDisposable? BeginScope<TState>(TState state) where TState : notnull => null;

    public bool IsEnabled(LogLevel logLevel) => logLevel is >= LogLevel.Warning and not LogLevel.None;

    public void Log<TState>(LogLevel logLevel, EventId eventId, TState state, Exception? exception, Func<TState, Exception?, string> formatter)
        => ignore(IsEnabled(logLevel)
            && lines.TryWrite(exception is null ? $"{category}: {formatter(state, exception)}" : $"{category}: {formatter(state, exception)}: {exception.Message}"));
}
