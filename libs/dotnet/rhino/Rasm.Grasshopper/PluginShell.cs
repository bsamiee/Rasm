using System.Reflection;
using Grasshopper2;
using Grasshopper2.Doc;
using Grasshopper2.Doc.Migration;
using Grasshopper2.Framework;
using Grasshopper2.UI;
using Grasshopper2.UI.Icon;
using Microsoft.Extensions.Logging.Abstractions;
using Rasm.Grasshopper.Canvases;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Parameters;
using Rasm.Grasshopper.PlugIns;
using Rasm.Grasshopper.Styling;
using Rasm.Grasshopper.Widgets;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;

namespace Rasm.Grasshopper;

// --- [TYPES] ---------------------------------------------------------------------------

public enum Admission { Whole, Partial }

public sealed record GrasshopperPluginDefinition {
    public Option<IIcon> Icon { get; init; }
    public Option<string> Licence { get; init; }
    public Option<string> Agreement { get; init; }
    public Option<FolderPath> Documentation { get; init; }
    public Admission Admission { get; init; }
    public Seq<GrasshopperTheme> Themes { get; init; }
    public Seq<CanvasCommand> Commands { get; init; }
    public Option<Func<Editor, IO<Unit>>> Editor { get; init; }
    public IO<Unit> Loaded { get; init; } = IO.pure(unit);
}

public sealed record PluginMembers(Action OnLoaded, IIcon Icon, Func<Assembly[]> SatelliteAssemblies) {
    public string? LicenceDescription { get; init; }
    public string? LicenceAgreement { get; init; }
    public string? DocumentationFolder { get; init; }
}

public closed record Hosted(Type Marker) {
    internal sealed record Plugin(Type Marker, Func<GrasshopperPluginDefinition> Definition) : Hosted(Marker);

    internal sealed record Data(Type Marker, IO<(Type Host, Guid Id)> Registered, Func<Fin<Unit>> Checked) : Hosted(Marker);

    internal sealed record Object(Type Marker, Func<Fin<ObjectFactory>> Host) : Hosted(Marker);

    public Fin<Unit> Check()
        => Try.lift(() => this switch {
            Plugin { Definition: var declared } => Fin.Succ(ignore(declared())),
            Data { Checked: var valid } => valid(),
            Object { Host: var host } => host().Map(static _ => unit),
        }).Run();
}

file sealed class HostedAssembly(Assembly body, Func<Fin<Seq<Fin<Type>>>> register) : Assembly {
    private readonly Lazy<(Seq<Error> Refused, Seq<Type> Hosts)> _harvest = new(() => {
        (Seq<Error> refused, Seq<Type> types) = register().IfFail(static error => Seq(Fin.Fail<Type>(error))).Partition();
        return (refused, types.Filter(static type => type.IsAssignableTo(typeof(IDocumentObject))).Distinct().Strict());
    });

    public override string? FullName => body.FullName;

    public override Type[] GetExportedTypes() => [.. _harvest.Value.Hosts];

    internal Fin<Unit> Admit(Plugin host, Admission admission, Fin<GrasshopperPluginDefinition> declared) {
        (Seq<Error> refused, Seq<Type> hosts) = _harvest.Value;
        Seq<Error> failures = declared.Match(Succ: static _ => Seq<Error>(), Fail: static error => Seq(error))
            + refused + hosts.Filter(type => !host.OwnsObject(type)).Map(static Error (type) => Fault.Of(RhinoReason.Declined, type));
        return (admission, failures) switch {
            (_, []) => unit,
            (Admission.Whole, _) => Fault.Of(RhinoReason.Declined, (host.Id, host.Name), inner: Error.Many(failures)),
            (Admission.Partial, _) => failures.Iter(static error => Session.Failed(error)),
        };
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class GrasshopperPreferences {
    extension<T>(Settings.Setting<T> setting) where T : notnull {
        public Preference<T> Preference
            => Preference.Of(
                IO.lift(() => setting.Value),
                value => IO.lift(() => ignore(setting.Value = value)),
                Some(HostEvent.Of<EventArgs>(handler => setting.Changed += handler, handler => setting.Changed -= handler).Signal()));
    }
}

public static class Hosting {
    public static Hosted Plugin<TMarker>() where TMarker : IDefined<GrasshopperPluginDefinition> => new Hosted.Plugin(typeof(TMarker), static () => TMarker.Definition);

    public static Hosted Data<TMarker>() where TMarker : IDefined<TypeDefinition>
        => new Hosted.Data(typeof(TMarker), IO.lift(TypeDefinition.Binding<TMarker>.Register), TypeDefinition.Binding<TMarker>.Check);

    public static Hosted Object<TMarker>() where TMarker : IDefined<ObjectDefinition> => new Hosted.Object(typeof(TMarker), ObjectDeclaration<TMarker>.Factory);

    public static Fin<TObject> Create<TMarker, TObject>() where TMarker : IDefined<ObjectDefinition> where TObject : IDocumentObject
        => Try.lift(static () => from factory in ObjectDeclaration<TMarker>.Factory()
                                 from registered in Conversions.Required(GrasshopperIO.IO.ResolveType(factory.Definition.Id), subject: factory.Definition.Id)
                                 from matched in Fault.Unless(registered == factory.Host && registered.IsAssignableTo(typeof(TObject)), RhinoReason.Mismatched, (registered, typeof(TObject)))
                                 select (TObject)factory.Create()).Run();
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public static class PluginShell {
    public static PluginMembers PlugIn<TDefinition>(Plugin host, Seq<Hosted> hosted) where TDefinition : IDefined<IPlugInDefinition> {
        Assembly body = typeof(TDefinition).Assembly;
        return Members(host, body, hosted, hosted.Choose(static item => Optional(item as Hosted.Plugin)), () => Session.Run(
            from id in IO.lift(Conversions.Identified(body))
            from loaded in InstalledPlugIns.Load(id)
            select unit));
    }

    internal static PluginMembers Members(Plugin host, Assembly body, Seq<Hosted> hosted, Seq<Hosted.Plugin> plugins, Func<Fin<Unit>> load) {
        Fin<GrasshopperPluginDefinition> declared = plugins switch {
            [] => new GrasshopperPluginDefinition(),
            [var plugin] => Claimed(plugin.Marker, () => Fin.Succ(plugin.Definition())),
            _ => Fault.Of(RhinoReason.Taken, plugins.Map(static plugin => plugin.Marker)),
        };
        GrasshopperPluginDefinition definition = declared.IfFail(static _ => new GrasshopperPluginDefinition());
        HostedAssembly harvested = new(body, () => load().Bind(_ => Session.For(body)).Bind(owner => owner.Run(IO.lift(() => Registered(hosted)))));
        return new(
            () => ignore(harvested.Admit(host, definition.Admission, declared).Bind(_ => Session.For(body)).Map(owner => owner.StartAsync(Opened(definition).Scoped())).ThrowIfFail()),
            definition.Icon.IfNone(() => ComponentIcons.Conventional(body, IconResource.Mark).IfNone(() => StandardIcons.LetterDisc(host.Name))),
            () => [body, harvested]) {
            LicenceDescription = definition.Licence.ValueUnsafe(),
            LicenceAgreement = definition.Agreement.ValueUnsafe(),
            DocumentationFolder = definition.Documentation.Map(static folder => folder.To()).ValueUnsafe(),
        };
    }

    private static IO<Unit> Opened(GrasshopperPluginDefinition definition)
        => from loaded in definition.Loaded
           from themes in definition.Themes.MapM(static theme => theme.Install)
           from attached in unless(definition.Commands.IsEmpty && definition.Editor.IsNone, when(InstalledPlugins.Attainable(LoadState.Editor), EditorOperations.Opened(editor =>
               editor.Add(definition.Commands) >> definition.Editor.Traverse(attach => attach(editor)).As().Map(unit))).As()).As()
           select unit;

    // --- [REGISTRATION]

    public static Seq<Fin<Type>> Registered(params Seq<Hosted> hosted)
        => Seq(typeof(WidgetPose), typeof(GestureAction)).Map(static shared => Claimed(shared, () => Restorable(shared, None, twins: true))).Strict()
            + hosted.Choose(static item => Optional(item as Hosted.Data)).Map(static held => Claimed(held.Marker,
                () => held.Registered.RunSafe().Bind(static made => Try.lift(() => Restorable(made.Host, Some(made.Id), twins: false)).Run()
                    .MapFail(error => Fault.Of(RhinoReason.Declined, (Installed: made.Host, Pending: made.Id), inner: error))))).Strict()
            + Formed(hosted.Choose(static item => Optional(item as Hosted.Object)).Map(static held => (held.Marker, Made: Claimed(held.Marker, () => held.Host().Bind(static made =>
                Restorable(made.Host, Some(made.Definition.Id), twins: false).Map(_ => made))))).Strict());

    private static Seq<Fin<Type>> Formed(Seq<(Type Marker, Fin<ObjectFactory> Made)> objects)
        => objects.Map(static row => row.Made.Map(static made => made.Host))
            + objects.Bind(static row => row.Made.ToOption().ToSeq().Bind(made => made.Definition.Formerly.Map(former => Claimed(row.Marker, () => Migrated(made, former))))).Strict();

    private static Fin<Type> Migrated(ObjectFactory made, Former former)
        => (former switch {
            Former.Identity { Id: var id } => Claim(made.Host, id, twins: false),
            Former.Grasshopper1 { ComponentId: var gh1, Rule: var rule } => Fault.Unless(
                ObjectProxies.RegisterMigrator(rule(Gh1MigrationRule.Identity(gh1.ToString("B"), made.Definition.Id.ToString("B"), made.Definition.Sides.Inputs, made.Definition.Sides.Outputs))),
                RhinoReason.Declined,
                (made.Host, gh1)),
            Former.Migrator { Migration: var migration } => Fault.Unless(ObjectProxies.RegisterMigrator(migration), RhinoReason.Declined, (made.Host, migration)),
        }).Map(_ => made.Host);

    private static Fin<Type> Restorable(Type host, Option<Guid> declared, bool twins)
        => Fault.Unless(GrasshopperIO.IO.ValidateIStorable(host, out string reason), RhinoReason.Invalid, (host, reason))
            .Bind<Guid>(_ => GrasshopperIO.IO.TryGetIoId(host, out Guid stored) && declared.ForAll(wanted => wanted == stored)
                ? stored
                : Fault.Of(RhinoReason.Mismatched, (host, declared)))
            .Bind(id => Claim(host, id, twins))
            .Map(_ => host);

    private static Fin<Unit> Claim(Type host, Guid id, bool twins)
        => Fault.Unless(
            GrasshopperIO.IO.RegisterRestorableType(host, id)
                || (GrasshopperIO.IO.ResolveType(id) is { } held && (held == host || (twins && GrasshopperIO.IO.TryGetIoId(held, out Guid kept) && kept == id))),
            RhinoReason.Taken,
            (host, id));

    private static Fin<T> Claimed<T>(Type marker, Func<Fin<T>> claim) => Try.lift(claim).Run().MapFail(error => Fault.Of(RhinoReason.Declined, marker, inner: error));
}

public static class StandaloneShell {
    public static PluginMembers Standalone<TDefinition>(Plugin host, Seq<Hosted> hosted) where TDefinition : IDefined<GrasshopperPluginDefinition> {
        Assembly body = typeof(TDefinition).Assembly;
        Seq<Hosted.Plugin> plugins = Seq(new Hosted.Plugin(typeof(TDefinition), static () => TDefinition.Definition))
            + hosted.Choose(static item => Optional(item as Hosted.Plugin).Filter(static plugin => plugin.Marker != typeof(TDefinition)));
        return PluginShell.Members(host, body, hosted, plugins, () => Session.For(body).Map(static _ => unit).BindFail(_ => Started(host, body)));
    }

    private static Fin<Unit> Started(Plugin host, Assembly body)
        => Conversions.Identified(body)
            .Bind(static id => Conversions.Present(id).ToFin(Fault.Of(RhinoReason.Invalid, id)))
            .BindFail(error => Conversions.Present(host.Id).ToFin(error))
            .Bind(id => {
                TaskCompletionSource<Fin<Unit>> ready = new(TaskCreationOptions.RunContinuationsAsynchronously);
                ignore(RunSessionAsync(id, body, ready));
                return RhinoApp.IsOnMainThread && !ready.Task.IsCompleted
                    ? Session.For(body).Map(static _ => unit)
                    : IO.liftAsync(environment => ready.Task.WaitAsync(environment.Token)).RunSafe().Flatten().BindFail(error => Session.For(body).Map(static _ => unit).MapFail(_ => error));
            });

    private static async Task RunSessionAsync(Guid id, Assembly body, TaskCompletionSource<Fin<Unit>> ready) {
        TaskCompletionSource closing = new(TaskCreationOptions.RunContinuationsAsynchronously);
        IO<Unit> awaitShutdown = (
            from watched in RhinoProcess.Ending.Subscribe(_ => ignore(closing.TrySetResult()))
            from signaled in IO.lift(() => ignore(ready.TrySetResult(unit)))
            from closed in IO.liftAsync(environment => closing.Task.WaitAsync(environment.Token).ToUnit())
            select unit).Bracket();
        Fin<Unit> outcome = await Session.Use(id, body, NullLogger.Instance, awaitShutdown).RunSafeAsync().ConfigureAwait(false);
        ignore(ready.TrySetResult(outcome));
    }
}
