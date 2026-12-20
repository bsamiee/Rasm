using System.Reflection;
using Grasshopper2.Doc;
using Grasshopper2.Doc.Migration;
using Grasshopper2.Framework;
using Grasshopper2.UI.Icon;
using Rasm.Grasshopper.Canvases;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Objects;
using Rasm.Grasshopper.Styling;
using Rasm.Grasshopper.Types;
using Rasm.Grasshopper.Widgets;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.Traversals;
using Rhino.FileIO;

namespace Rasm.Grasshopper;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record PluginMembers(Action OnLoaded, IIcon Icon, Func<Assembly[]> SatelliteAssemblies) {
    public string? LicenceDescription { get; init; }
    public string? LicenceAgreement { get; init; }
    public string? DocumentationFolder { get; init; }
}

public closed record Hosted {
    public sealed record Plugin(Type Marker, Func<GrasshopperDefinition> Definition) : Hosted;

    public sealed record Data(Type Marker, IO<(Type Host, Guid Id)> Registered) : Hosted;

    public sealed record Object(Type Marker, Func<Fin<ObjectFactory>> Host) : Hosted;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Hosting {
    public static Hosted Plugin<TMarker>() where TMarker : IDefined<GrasshopperDefinition> => new Hosted.Plugin(typeof(TMarker), static () => TMarker.Definition);

    public static Hosted Data<TMarker>() where TMarker : IDefined<TypeDefinition>
        => new Hosted.Data(typeof(TMarker), IO.lift(TypeDefinition.Binding<TMarker>.Register));

    public static Hosted Object<TMarker>() where TMarker : IDefined<ObjectDefinition> => new Hosted.Object(typeof(TMarker), ObjectDeclaration<TMarker>.Factory);

    public static Fin<TObject> Create<TMarker, TObject>() where TMarker : IDefined<ObjectDefinition> where TObject : IDocumentObject
        => Try.lift(static () => from factory in ObjectDeclaration<TMarker>.Factory()
                                 from registered in Conversions.Required(GrasshopperIO.IO.ResolveType(factory.Definition.Id), subject: factory.Definition.Id)
                                 from matched in Fault.Unless(registered == factory.Host && registered.IsAssignableTo(typeof(TObject)), RhinoReason.Mismatched, (registered, typeof(TObject)))
                                 select (TObject)factory.Create()).Run();
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public static class PluginShell {

    // --- [KINDS]

    public static PluginMembers Plugin<TDefinition>(Plugin host, Seq<Hosted> hosted) where TDefinition : IDefined<PlugInDefinition> => Members(host, typeof(TDefinition).Assembly, hosted);

    public static PluginMembers Import<TDefinition>(Plugin host, Seq<Hosted> hosted) where TDefinition : IDefined<FileDefinition<FileReadOptions>>
        => Members(host, typeof(TDefinition).Assembly, hosted);

    public static PluginMembers Export<TDefinition>(Plugin host, Seq<Hosted> hosted) where TDefinition : IDefined<FileDefinition<FileWriteOptions>>
        => Members(host, typeof(TDefinition).Assembly, hosted);

    public static PluginMembers Render<TDefinition>(Plugin host, Seq<Hosted> hosted) where TDefinition : IDefined<RendererDefinition> => Members(host, typeof(TDefinition).Assembly, hosted);

    public static PluginMembers Digitizer<TDefinition>(Plugin host, Seq<Hosted> hosted) where TDefinition : IDefined<DigitizerDefinition> => Members(host, typeof(TDefinition).Assembly, hosted);

    private static PluginMembers Members(Plugin host, Assembly body, Seq<Hosted> hosted)
        => Members(host, body, hosted, hosted.Choose(static item => Optional(item as Hosted.Plugin)), () => Session.Run(
            from id in IO.lift(Conversions.Identified(body))
            from loaded in InstalledPlugIns.Load(new PlugInReference.Keyed(id), new LoadOptions())
            select unit));

    internal static PluginMembers Members(Plugin host, Assembly body, Seq<Hosted> hosted, Seq<Hosted.Plugin> plugins, Func<Fin<Unit>> load) {
        Fin<GrasshopperDefinition> declared = plugins switch {
            [] => new GrasshopperDefinition(),
            [var plugin] => Claimed(plugin.Marker, () => Fin.Succ(plugin.Definition())),
            _ => Fault.Of(RhinoReason.Taken, plugins.Map(static plugin => plugin.Marker)),
        };
        GrasshopperDefinition definition = declared.IfFail(static _ => new GrasshopperDefinition());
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

    private static IO<Unit> Opened(GrasshopperDefinition definition)
        => from loaded in definition.Loaded
           from themes in definition.Themes.MapM(static theme => theme.Install).As()
           from attached in unless(definition.Editor.IsEmpty && definition.Canvas.IsEmpty, when(Readiness.Attainable(LoadState.Editor), EditorExtension.Opened(editor =>
               EditorExtension.Attach(editor, definition.Editor) >> CanvasExtension.Attach(editor.Canvas, definition.Canvas))).As()).As()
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

// --- [SERVICES] ------------------------------------------------------------------------

file sealed class HostedAssembly(Assembly body, Func<Fin<Seq<Fin<Type>>>> register) : Assembly {
    private readonly Lazy<(Seq<Error> Refused, Seq<Type> Hosts)> _harvest = new(() => {
        (Seq<Error> refused, Seq<Type> types) = register().IfFail(static error => Seq(Fin.Fail<Type>(error))).Partition();
        return (refused, types.Filter(static type => type.IsAssignableTo(typeof(IDocumentObject))).Distinct().Strict());
    });

    public override string? FullName => body.FullName;

    public override Type[] GetExportedTypes() => [.. _harvest.Value.Hosts];

    internal Fin<Unit> Admit(Plugin host, Admission admission, Fin<GrasshopperDefinition> declared) {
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
