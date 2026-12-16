using System.Reflection;
using Grasshopper2.Doc;
using Grasshopper2.Doc.Migration;
using Grasshopper2.Framework;
using Grasshopper2.UI.Icon;
using Rasm.Grasshopper.Canvases;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Objects;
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

    public sealed record Object(Type Marker, Func<Fin<(ObjectDefinition Definition, Type Host)>> Host) : Hosted;
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Hosting {
    public static Hosted Plugin<TMarker>() where TMarker : IDefined<GrasshopperDefinition> => new Hosted.Plugin(typeof(TMarker), static () => TMarker.Definition);

    public static Hosted Data<TMarker>() where TMarker : IDefined<TypeDefinition>
        => new Hosted.Data(typeof(TMarker), IO.lift(static () => TMarker.Definition).Bind(static definition => definition.Registered<TMarker>().Map(host => (host, definition.Id))));

    public static Hosted Object<TMarker>() where TMarker : IDefined<ObjectDefinition>
        => new Hosted.Object(typeof(TMarker), static () => Try.lift(static () => TMarker.Definition).Run().Bind(static definition => definition.Host<TMarker>().Map(host => (definition, host))));
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public static class PluginShell {

    // --- [KINDS]

    public static PluginMembers Plugin<TDefinition>(Plugin host, Seq<Hosted> hosted) where TDefinition : IDefined<PlugInDefinition>
        => Members(host, typeof(TDefinition).Assembly, hosted);

    public static PluginMembers Import<TDefinition>(Plugin host, Seq<Hosted> hosted) where TDefinition : IDefined<FileDefinition<FileReadOptions>>
        => Members(host, typeof(TDefinition).Assembly, hosted);

    public static PluginMembers Export<TDefinition>(Plugin host, Seq<Hosted> hosted) where TDefinition : IDefined<FileDefinition<FileWriteOptions>>
        => Members(host, typeof(TDefinition).Assembly, hosted);

    public static PluginMembers Render<TDefinition>(Plugin host, Seq<Hosted> hosted) where TDefinition : IDefined<RendererDefinition>
        => Members(host, typeof(TDefinition).Assembly, hosted);

    private static PluginMembers Members(Plugin host, Assembly body, Seq<Hosted> hosted) {
        Fin<GrasshopperDefinition> declared = hosted.Choose(static row => row switch {
                Hosted.Plugin plugin => Some(plugin),
                Hosted.Data or Hosted.Object => Option<Hosted.Plugin>.None,
            }) switch {
            [] => new GrasshopperDefinition(),
            [var plugin] => Try.lift(plugin.Definition).Run(),
            var plugins => Fault.Of(RhinoReason.Taken, plugins.Map(static plugin => plugin.Marker)),
        };
        GrasshopperDefinition definition = declared.IfFail(static _ => new GrasshopperDefinition());
        HostedAssembly harvested = new(body, () => Session.Run(Harvested(body, declared, hosted)).IfFail(static error => Session.Failed(error).Return(Seq<Type>())));
        return new(
            () => ignore(Session.StartAsync((Owned(host, harvested) >> Opened(definition)).Scoped())),
            definition.Icon.IfNone(() => Optional(AbstractIcon.FromResource(IconResource.Mark, body)).IfNone(() => StandardIcons.LetterDisc(host.Name))),
            () => [body, harvested]) {
            LicenceDescription = definition.Licence.Map(static licence => licence.Description).ValueUnsafe(),
            LicenceAgreement = definition.Licence.Map(static licence => licence.Agreement).ValueUnsafe(),
            DocumentationFolder = definition.Documentation.ValueUnsafe(),
        };
    }

    // --- [LOADING]

    private static IO<Seq<Type>> Harvested(Assembly body, Fin<GrasshopperDefinition> declared, Seq<Hosted> hosted)
        => from id in IO.lift(Conversions.Identified(body))
           from loaded in InstalledPlugIns.Load(new PlugInReference.Keyed(id), new LoadOptions())
           from reported in IO.lift(() => declared.Match(Succ: static _ => unit, Fail: static error => Session.Failed(error)))
           let rows = Registered(hosted)
           from refused in IO.lift(() => rows.Iter(static row => ignore(row.Match(Succ: static _ => unit, Fail: static error => Session.Failed(error)))))
           select rows.Choose(static row => row.ToOption()).Filter(static type => type.IsAssignableTo(typeof(IDocumentObject))).Distinct();

    private static IO<Unit> Owned(Plugin host, HostedAssembly harvested)
        => IO.lift(() => toSeq(harvested.GetExportedTypes()).Filter(type => !host.OwnsObject(type)).Iter(static type => Session.Failed(Fault.Of(RhinoReason.Declined, type))));

    private static IO<Unit> Opened(GrasshopperDefinition definition)
        => from loaded in definition.Loaded
           from themes in definition.Themes.MapM(static theme => theme.Install)
           from attached in EditorExtension.Opened(editor => EditorExtension.Attach(editor, definition.Editor).Bind(_ => CanvasExtension.Attach(editor.Canvas, definition.Canvas)))
           select unit;

    // --- [REGISTRATION]

    internal static Seq<Fin<Type>> Registered(Seq<Hosted> hosted) {
        Seq<Fin<Type>> data = hosted
            .Choose(static row => row switch {
                Hosted.Data held => Some(Refused(held.Marker, held.Registered.RunSafe().Bind(static made => Stored(made.Host, Some(made.Id))))),
                Hosted.Plugin or Hosted.Object => Option<Fin<Type>>.None,
            })
            .Strict();
        Seq<(Type Marker, Fin<(ObjectDefinition Definition, Type Host)> Hosted)> objects = hosted
            .Choose(static row => row switch {
                Hosted.Object held => Some((held.Marker, Hosted: held.Host().Bind(static made => Stored(made.Host, Some(made.Definition.Id)).Map(host => (made.Definition, host))))),
                Hosted.Plugin or Hosted.Data => None,
            })
            .Strict();
        return (Seq(Shared(typeof(WidgetPose)), Shared(typeof(GestureAction)))
                + data
                + objects.Map(static row => Refused(row.Marker, row.Hosted.Map(static made => made.Host)))
                + objects.Choose(static row => row.Hosted.ToOption().Map(made => Refused(row.Marker, Formed(made.Definition, made.Host)))))
            .Strict();
    }

    internal static Fin<Type> Shared(Type host)
        => from id in Identified(host, None)
           from restorable in Fault.Unless(
               GrasshopperIO.IO.RegisterRestorableType(host, id) || GrasshopperIO.IO.ResolveType(id) is { } held && GrasshopperIO.IO.TryGetIoId(held, out Guid kept) && kept == id,
               RhinoReason.Taken,
               (host, id))
           select host;

    private static Fin<Type> Stored(Type host, Option<Guid> declared)
        => from id in Identified(host, declared)
           from restorable in Fault.Unless(GrasshopperIO.IO.RegisterRestorableType(host, id) || GrasshopperIO.IO.ResolveType(id) == host, RhinoReason.Taken, (host, id))
           select host;

    private static Fin<Guid> Identified(Type host, Option<Guid> declared)
        => from storable in Fault.Unless(GrasshopperIO.IO.ValidateIStorable(host, out string reason), RhinoReason.Invalid, (host, reason))
           from id in GrasshopperIO.IO.TryGetIoId(host, out Guid stored) && declared.ForAll(wanted => wanted == stored) ? Fin.Succ(stored) : Fault.Of(RhinoReason.Mismatched, (host, declared))
           select id;

    private static Fin<Type> Formed(ObjectDefinition definition, Type host)
        => (from former in definition.Formerly
            let sides = definition.Sides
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
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class HostedAssembly(Assembly body, Func<Seq<Type>> harvest) : Assembly {
    private readonly Lazy<Type[]> _types = new(() => [.. harvest()]);

    public override string? FullName => body.FullName;

    public override Type[] GetExportedTypes() => _types.Value;
}
