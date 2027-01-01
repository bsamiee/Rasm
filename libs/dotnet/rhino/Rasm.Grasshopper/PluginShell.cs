using System.Reflection;
using Grasshopper2.Doc;
using Grasshopper2.Doc.Migration;
using Grasshopper2.Framework;
using Grasshopper2.UI;
using Grasshopper2.UI.Icon;
using Rasm.Grasshopper.Canvases;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Parameters;
using Rasm.Grasshopper.PlugIns;
using Rasm.Grasshopper.Styling;
using Rasm.Grasshopper.Widgets;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.PlugIns;
using Rasm.Storage.Files;
using Rasm.Traversals;

namespace Rasm.Grasshopper;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record GrasshopperPluginDefinition {
    public Seq<Hosted> Registered { get; init; }
    public Option<IIcon> Icon { get; init; }
    public Option<string> Licence { get; init; }
    public Option<string> Agreement { get; init; }
    public Option<FolderPath> Documentation { get; init; }
    public bool SkipsRefused { get; init; }
    public Seq<GrasshopperTheme> Themes { get; init; }
    public Seq<CanvasCommand> Commands { get; init; }
    public Option<Func<Editor, IO<Unit>>> Editor { get; init; }
    public IO<Unit> Loaded { get; init; } = IO.pure(unit);
}

public closed record Hosted(Type Marker) {
    internal sealed record Data(Type Marker, Func<Fin<(Type Host, Guid Id)>> Registered, Func<Fin<Unit>> Checked) : Hosted(Marker);
    internal sealed record Object(Type Marker, Func<Fin<ObjectFactory>> Host) : Hosted(Marker);

    public Fin<Unit> Check()
        => Try.lift(() => this switch {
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

    internal Fin<Unit> Admit(Plugin host, bool skipsRefused, Fin<GrasshopperPluginDefinition> declared) {
        (Seq<Error> refused, Seq<Type> hosts) = _harvest.Value;
        Seq<Error> failures = [.. declared.FailSpan(), .. refused, .. hosts.Filter(type => !host.OwnsObject(type)).Map(static type => Fault.Of(RhinoReason.Declined, type))];
        return failures.IsEmpty || skipsRefused
            ? failures.Iter(static error => Session.Failed(error))
            : Fault.Of(RhinoReason.Declined, (host.Id, host.Name), inner: Error.Many(failures));
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Hosting {
    public static Hosted Data<TMarker>() where TMarker : IDefined<TypeDefinition>
        => new Hosted.Data(typeof(TMarker), TypeDefinition.Binding<TMarker>.Register, TypeDefinition.Binding<TMarker>.Check);

    public static Hosted Object<TMarker>() where TMarker : IDefined<ObjectDefinition> => new Hosted.Object(typeof(TMarker), ObjectDeclaration<TMarker>.Factory);

    public static Fin<TObject> Create<TMarker, TObject>() where TMarker : IDefined<ObjectDefinition> where TObject : IDocumentObject
        => Try.lift(static () => from factory in ObjectDeclaration<TMarker>.Factory()
                                 from registered in Conversions.Required(GrasshopperIO.IO.ResolveType(factory.Definition.Id), subject: factory.Definition.Id)
                                 from matched in Fault.Unless(registered == factory.Host && registered.IsAssignableTo(typeof(TObject)), RhinoReason.Mismatched, (registered, typeof(TObject)))
                                 select (TObject)factory.Create()).Run();
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public static class PluginShell {
    public static (Action Loaded, IIcon Icon, Func<Assembly[]> Satellites, string? Licence, string? Agreement, string? Documentation) Attach<TDefinition>(
        Plugin host, bool standalone) where TDefinition : IDefined<GrasshopperPluginDefinition> {
        Assembly body = typeof(TDefinition).Assembly;
        Fin<GrasshopperPluginDefinition> declared = Claimed(typeof(TDefinition), static () => Fin.Succ(TDefinition.Definition));
        GrasshopperPluginDefinition definition = declared.IfFail(static _ => new GrasshopperPluginDefinition());
        HostedAssembly harvested = new(body, () => Load().Bind(owner => owner.Run(IO.lift(() => Registered(definition.Registered)))));
        Fin<HostSession> Load() => standalone
            ? Session.For(body).BindFail(_ => Started(host, body))
            : Session.Run(InstalledPlugIns.Load(body).Bind(_ => IO.lift(() => Session.For(body))));
        return (
            () => ignore(harvested.Admit(host, definition.SkipsRefused, declared).Bind(_ => Session.For(body)).Map(owner => owner.StartAsync(Opened(host, definition).Scoped())).ThrowIfFail()),
            definition.Icon.IfNone(() => ComponentIcons.Conventional(body, IconResource.Mark).IfNone(() => StandardIcons.LetterDisc(host.Name))),
            () => [body, harvested],
            definition.Licence.ValueUnsafe(),
            definition.Agreement.ValueUnsafe(),
            definition.Documentation.Map(static folder => folder.To()).ValueUnsafe());
    }

    private static IO<Unit> Opened(Plugin host, GrasshopperPluginDefinition definition)
        => from loaded in definition.Loaded
           from themes in definition.Themes.IterM(theme => theme.Install(host))
           from attached in unless(definition.Commands.IsEmpty && definition.Editor.IsNone, when(InstalledPlugins.Attainable(LoadState.Editor), EditorOperations.Opened(editor =>
               editor.Add(definition.Commands) >> definition.Editor.Traverse(attach => attach(editor)).As().Map(unit))).As()).As()
           select unit;

    // --- [REGISTRATION]

    public static Seq<Fin<Type>> Registered(params Seq<Hosted> hosted) {
        Seq<Fin<Type>> shared = Seq(typeof(WidgetPose), typeof(GestureAction)).Map(static type => Claimed(type, () => Restorable(type))).Strict();
        Seq<Fin<Type>> data = toSeq(hosted.OfType<Hosted.Data>()).Map(static item => Claimed(item.Marker, () => item.Registered().Bind(static made =>
            Claimed((Installed: made.Host, Pending: made.Id), () => Restorable(made.Host, Some(made.Id)))))).Strict();
        Seq<(Type Marker, Fin<ObjectFactory> Made)> objects = toSeq(hosted.OfType<Hosted.Object>()).Map(static item => (item.Marker,
            Claimed(item.Marker, () => item.Host().Bind(static made => Restorable(made.Host, Some(made.Definition.Id)).Map(_ => made))))).Strict();
        return shared + data + objects.Map(static row => row.Made.Map(static made => made.Host))
            + objects.Bind(static row => row.Made.ToOption().ToSeq().Bind(made => made.Definition.Formerly.Map(former => Claimed(row.Marker, () => Migrated(made, former))))).Strict();
    }

    private static Fin<Type> Migrated(ObjectFactory made, Former former)
        => (former switch {
            Former.Identity { Id: var id } => Claim(made.Host, id),
            Former.Grasshopper1 { ComponentId: var gh1, Rule: var rule } => Fault.Unless(
                ObjectProxies.RegisterMigrator(rule(Gh1MigrationRule.Identity(gh1.ToString("B"), made.Definition.Id.ToString("B"), made.Definition.Sides.Inputs, made.Definition.Sides.Outputs))),
                RhinoReason.Declined,
                (made.Host, gh1)),
            Former.Migrator { Migration: var migration } => Fault.Unless(ObjectProxies.RegisterMigrator(migration), RhinoReason.Declined, (made.Host, migration)),
        }).Map(_ => made.Host);

    private static Fin<Type> Restorable(Type host, Option<Guid> declared = default)
        => Fault.Unless(GrasshopperIO.IO.ValidateIStorable(host, out string reason), RhinoReason.Invalid, (host, reason))
            .Bind<Guid>(_ => GrasshopperIO.IO.TryGetIoId(host, out Guid stored) && declared.ForAll(wanted => wanted == stored)
                ? stored
                : Fault.Of(RhinoReason.Mismatched, (host, declared)))
            .Bind(id => Claim(host, id, declared.IsNone))
            .Map(_ => host);

    private static Fin<Unit> Claim(Type host, Guid id, bool twins = false)
        => Fault.Unless(
            GrasshopperIO.IO.RegisterRestorableType(host, id)
                || (GrasshopperIO.IO.ResolveType(id) is { } held && (held == host || (twins && GrasshopperIO.IO.TryGetIoId(held, out Guid kept) && kept == id))),
            RhinoReason.Taken,
            (host, id));

    private static Fin<T> Claimed<T>(object subject, Func<Fin<T>> claim) => Try.lift(claim).Run().MapFail(error => Fault.Of(RhinoReason.Declined, subject, inner: error));

    // --- [SESSION]

    private static Fin<HostSession> Started(Plugin host, Assembly body)
        => Conversions.Identified(body)
            .Bind(static id => Conversions.Present(id).ToFin(Fault.Of(RhinoReason.Invalid, id)))
            .BindFail(error => Conversions.Present(host.Id).ToFin(error))
            .Bind(id => Session.Open(Session.Open(id, body, new GrasshopperLogger(host.Name)), owner =>
                (RhinoProcess.Ending + InstalledPlugins.Changed.Choose(change => Conversions.Present(
                    change.Event is PluginEvent.Failed or PluginEvent.Removed && change.Location.Exists(path =>
                        StringComparer.OrdinalIgnoreCase.Equals(path, host.Location)) && !host.Loaded(), unit)))
                .Subscribe(_ => ignore(owner.Shutdown()))))
            .BindFail(error => Session.For(body).MapFail(_ => error));
}
