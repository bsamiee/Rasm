using System.Reflection;
using System.Runtime.CompilerServices;
using Grasshopper2.Doc.Migration;
using Grasshopper2.Framework;
using Grasshopper2.UI.Icon;
using Rasm.Grasshopper.Canvases;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Objects;
using Rasm.Grasshopper.Ports;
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

public sealed record PluginMembers(Action HarvestCustomTypes, Action OnLoaded, IIcon Icon, Assembly[] SatelliteAssemblies) {
    public string? LicenceDescription { get; init; }
    public string? LicenceAgreement { get; init; }
    public string? DocumentationFolder { get; init; }
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public static class PluginShell {

    // --- [KINDS]

    public static PluginMembers Plugin<TDefinition>(Plugin host) where TDefinition : IDefined<PlugInDefinition> => Members(host, typeof(TDefinition).Assembly);

    public static PluginMembers Import<TDefinition>(Plugin host) where TDefinition : IDefined<FileDefinition<FileReadOptions>> => Members(host, typeof(TDefinition).Assembly);

    public static PluginMembers Export<TDefinition>(Plugin host) where TDefinition : IDefined<FileDefinition<FileWriteOptions>> => Members(host, typeof(TDefinition).Assembly);

    public static PluginMembers Render<TDefinition>(Plugin host) where TDefinition : IDefined<RendererDefinition> => Members(host, typeof(TDefinition).Assembly);

    private static PluginMembers Members(Plugin host, Assembly body) {
        Fin<GrasshopperDefinition> declared = Markers<GrasshopperDefinition>(Registrations.Types(body)) switch {
            [] => new GrasshopperDefinition(),
            [var marker] => Definition<GrasshopperDefinition>(marker),
            var markers => Fault.Of(RhinoReason.Taken, markers),
        };
        GrasshopperDefinition definition = declared.IfFail(static () => new GrasshopperDefinition());
        return new(
            () => ignore(Session.Run(Harvested(host, body, declared)).IfFail(error => Session.Failed(error))),
            () => ignore(Session.Start(Opened(definition).Scoped())),
            definition.Icon.IfNone(() => Optional(AbstractIcon.FromResource(IconResource.Mark, body)).IfNone(() => StandardIcons.LetterDisc(host.Name))),
            [body]) {
            LicenceDescription = definition.Licence.Map(static licence => licence.Description).ValueUnsafe(),
            LicenceAgreement = definition.Licence.Map(static licence => licence.Agreement).ValueUnsafe(),
            DocumentationFolder = definition.Documentation.ValueUnsafe(),
        };
    }

    // --- [LOADING]

    private static IO<Unit> Harvested(Plugin host, Assembly body, Fin<GrasshopperDefinition> declared)
        => from id in IO.lift(Conversions.Identified(body))
           from loaded in InstalledPlugIns.Load(new PlugInReference.Keyed(id), new LoadOptions())
           from definition in IO.lift(declared)
           from registered in IO.lift(() => Registered(body, Some(host)).Iter(static row => row.IfFail(static error => Session.Failed(error))))
           select unit;

    private static IO<Unit> Opened(GrasshopperDefinition definition)
        => from loaded in definition.Loaded
           from themes in definition.Themes.MapM(static theme => theme.Install)
           from ready in Readiness.Reached(LoadState.Editor)
           from attached in EditorExtension.Opened(editor => EditorExtension.Attach(editor, definition.Editor) >> CanvasExtension.Attach(editor.Canvas, definition.Canvas))
           select unit;

    // --- [REGISTRATION]

    internal static Seq<Fin<Type>> Registered(Assembly body, Option<Plugin> owner) {
        Seq<Type> types = Registrations.Types(body);
        Seq<Fin<Type>> declared = Markers<TypeDefinition>(types)
            .Map(marker => Refused(marker, Definition<TypeDefinition>(marker).Bind(definition => definition.Registered(marker).RunSafe().Bind(host => Stored(host, Some(definition.Id), owner)))))
            .Strict();
        Seq<(Type Marker, Fin<(ObjectDefinition Definition, Type Host)> Hosted)> objects = Markers<ObjectDefinition>(types)
            .Map(marker => (marker, Definition<ObjectDefinition>(marker).Bind(definition => definition.Host(marker).Bind(host => Stored(host, Some(definition.Id), owner)).Map(host => (definition, host)))))
            .Strict();
        Seq<Fin<Type>> rows = (Seq(Stored(typeof(WidgetPose), None, None))
                + declared
                + objects.Map(static row => Refused(row.Marker, row.Hosted.Map(static hosted => hosted.Host)))
                + objects.Choose(static row => row.Hosted.ToOption().Map(hosted => Refused(row.Marker, Formed(hosted.Definition, hosted.Host)))))
            .Strict();
        return owner.Map(plugin => Objects(plugin) = [.. Objects(plugin) ?? [], .. (declared + objects.Map(static row => row.Hosted.Map(static hosted => hosted.Host))).Somes()]).Map(_ => rows).IfNone(rows);
    }

    private static Fin<Type> Stored(Type host, Option<Guid> declared, Option<Plugin> owner)
        => from storable in Fault.Unless(GrasshopperIO.IO.ValidateIStorable(host, out string reason), RhinoReason.Invalid, (host, reason))
           from id in GrasshopperIO.IO.TryGetIoId(host, out Guid stored) && declared.ForAll(wanted => wanted == stored) ? Fin.Succ(stored) : Fault.Of(RhinoReason.Mismatched, (host, declared))
           from restorable in Fault.Unless(GrasshopperIO.IO.RegisterRestorableType(host, id) || GrasshopperIO.IO.ResolveType(id) == host, RhinoReason.Taken, (host, id))
           from proxied in Fault.Unless(owner.ForAll(plugin => ObjectProxies.RegisterObject(host, plugin)), RhinoReason.Declined, host)
           select host;

    private static Fin<Type> Formed(ObjectDefinition definition, Type host)
        => (from former in definition.Formerly
            let sides = Optional(definition as ComponentDefinition)
                .Map(static component => component.Ports(PortSet.Of(component.Solve)))
                .Map(static ports => (Inputs: ports.Inputs.Count, Outputs: ports.Outputs.Count))
                .IfNone((Inputs: 1, Outputs: 1))
            select former switch {
                Former.Identity { Id: var id } => Fault.Unless(GrasshopperIO.IO.RegisterRestorableType(host, id) || GrasshopperIO.IO.ResolveType(id) == host, RhinoReason.Taken, (host, id)),
                Former.Grasshopper1 { ComponentId: var gh1, Rule: var rule } => Fault.Unless(
                    ObjectProxies.RegisterMigrator(rule(Gh1MigrationRule.Identity(gh1.ToString("B"), definition.Id.ToString("B"), sides.Inputs, sides.Outputs))),
                    RhinoReason.Declined,
                    (host, gh1)),
                Former.Migrator { Migration: var migration } => Fault.Unless(ObjectProxies.RegisterMigrator(migration), RhinoReason.Declined, (host, migration)),
            })
            .MapM(static registered => registered)
            .Map(_ => host);

    private static Fin<Type> Refused(Type marker, Fin<Type> registered) => registered.MapFail(error => Fault.Of(RhinoReason.Declined, marker, inner: error));

    // --- [DEFINITIONS]

    private static Seq<Type> Markers<TDefinition>(Seq<Type> types) where TDefinition : notnull
        => types.Filter(static type => type is { IsAbstract: false, ContainsGenericParameters: false } && type.IsAssignableTo(typeof(IDefined<TDefinition>))).Strict();

    private static Fin<TDefinition> Definition<TDefinition>(Type marker) where TDefinition : notnull
        => from declared in Conversions.Required(typeof(PluginShell).GetMethod(nameof(Declared), BindingFlags.NonPublic | BindingFlags.Static), subject: marker)
           from held in Try.lift(() => declared.MakeGenericMethod(marker, typeof(TDefinition)).Invoke(obj: null, BindingFlags.DoNotWrapExceptions, binder: null, parameters: null, culture: null)).Run()
           from definition in Conversions.Cast<TDefinition>(held, marker)
           select definition;

    private static TDefinition Declared<TMarker, TDefinition>() where TMarker : IDefined<TDefinition> => TMarker.Definition;

    [UnsafeAccessor(UnsafeAccessorKind.Field, Name = "_objects")]
    private static extern ref Type[]? Objects(Plugin host);
}
