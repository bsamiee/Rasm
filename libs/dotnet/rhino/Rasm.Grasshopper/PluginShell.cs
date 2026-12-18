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

    public sealed record Object(Type Marker, Func<Fin<(ObjectDefinition Definition, Type Host)>> Host) : Hosted;
}

internal sealed record Harvest(Seq<Type> Hosts, Seq<Error> Refused);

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

    public static PluginMembers Plugin<TDefinition>(Plugin host, Seq<Hosted> hosted) where TDefinition : IDefined<PlugInDefinition> => Members(host, typeof(TDefinition).Assembly, hosted);

    public static PluginMembers Import<TDefinition>(Plugin host, Seq<Hosted> hosted) where TDefinition : IDefined<FileDefinition<FileReadOptions>>
        => Members(host, typeof(TDefinition).Assembly, hosted);

    public static PluginMembers Export<TDefinition>(Plugin host, Seq<Hosted> hosted) where TDefinition : IDefined<FileDefinition<FileWriteOptions>>
        => Members(host, typeof(TDefinition).Assembly, hosted);

    public static PluginMembers Render<TDefinition>(Plugin host, Seq<Hosted> hosted) where TDefinition : IDefined<RendererDefinition> => Members(host, typeof(TDefinition).Assembly, hosted);

    private static PluginMembers Members(Plugin host, Assembly body, Seq<Hosted> hosted) {
        Fin<GrasshopperDefinition> declared = Declared(hosted);
        GrasshopperDefinition definition = declared.IfFail(static _ => new GrasshopperDefinition());
        HostedAssembly harvested = new(body, () => Harvested(body, hosted));
        return new(
            () => ignore(Session.Run(Admitted(host, definition.Admission, declared, harvested.Harvest)).Map(_ => Session.StartAsync(Opened(definition).Scoped())).ThrowIfFail()),
            definition.Icon.IfNone(() => ComponentIcons.Conventional(body, IconResource.Mark).IfNone(() => StandardIcons.LetterDisc(host.Name))),
            () => [body, harvested]) {
            LicenceDescription = definition.Licence.ValueUnsafe(),
            LicenceAgreement = definition.Agreement.ValueUnsafe(),
            DocumentationFolder = definition.Documentation.Map(static folder => folder.To()).ValueUnsafe(),
        };
    }

    private static Fin<GrasshopperDefinition> Declared(Seq<Hosted> hosted)
        => hosted.Choose(static row => row switch {
            Hosted.Plugin plugin => Some(plugin),
            Hosted.Data or Hosted.Object => Option<Hosted.Plugin>.None,
        }) switch {
            [] => new GrasshopperDefinition(),
            [var plugin] => Claimed(plugin.Marker, () => Fin.Succ(plugin.Definition())),
            var plugins => Fault.Of(RhinoReason.Taken, plugins.Map(static plugin => plugin.Marker)),
        };

    // --- [LOADING]

    private static Harvest Harvested(Assembly body, Seq<Hosted> hosted)
        => Session.Run(
                from id in IO.lift(Conversions.Identified(body))
                from loaded in InstalledPlugIns.Load(new PlugInReference.Keyed(id), new LoadOptions())
                select Registered(hosted))
            .Match(
                Succ: static rows => new Harvest(
                    rows.Choose(static row => row.ToOption()).Filter(static type => type.IsAssignableTo(typeof(IDocumentObject))).Distinct(),
                    rows.Choose(static row => row.Match(Succ: static _ => Option<Error>.None, Fail: static error => Some(error)))),
                Fail: static error => new Harvest([], [error]));

    private static IO<Unit> Admitted(Plugin host, Admission admission, Fin<GrasshopperDefinition> declared, Harvest harvest)
        => IO.lift(() => declared.Match(Succ: static _ => Seq<Error>(), Fail: static error => Seq(error))
                + harvest.Refused
                + harvest.Hosts.Filter(type => !host.OwnsObject(type)).Map(static Error (type) => Fault.Of(RhinoReason.Declined, type)))
            .Bind(refused => (admission, refused) switch {
                (_, { IsEmpty: true }) => unitIO,
                (Admission.Whole, var vetoed) => IO.fail<Unit>(Fault.Of(RhinoReason.Declined, (host.Id, host.Name), inner: Error.Many(vetoed))),
                (Admission.Partial, var tolerated) => IO.lift(() => tolerated.Iter(static error => Session.Failed(error))),
            });

    private static IO<Unit> Opened(GrasshopperDefinition definition)
        => from loaded in definition.Loaded
           from themes in definition.Themes.MapM(static theme => theme.Install).As()
           from attached in unless(definition.Editor.IsEmpty && definition.Canvas.IsEmpty, when(Readiness.Attainable(LoadState.Editor), EditorExtension.Opened(editor =>
               EditorExtension.Attach(editor, definition.Editor) >> CanvasExtension.Attach(editor.Canvas, definition.Canvas))).As()).As()
           select unit;

    // --- [REGISTRATION]

    internal static Seq<Fin<Type>> Registered(Seq<Hosted> hosted)
        => Seq(typeof(WidgetPose), typeof(GestureAction)).Map(static shared => Claimed(shared, () => Restorable(shared, None, twins: true))).Strict()
            + hosted.Choose(static row => row switch {
                Hosted.Data held => Some(Claimed(held.Marker, () => held.Registered.RunSafe().Bind(static made => Restorable(made.Host, Some(made.Id), twins: false)))),
                Hosted.Plugin or Hosted.Object => Option<Fin<Type>>.None,
            }).Strict()
            + Formed(hosted.Choose(static row => row switch {
                Hosted.Object held => Some((held.Marker, Made: Claimed(held.Marker, () => held.Host().Bind(static made =>
                    Restorable(made.Host, Some(made.Definition.Id), twins: false).Map(host => (made.Definition, Host: host)))))),
                Hosted.Plugin or Hosted.Data => None,
            }).Strict());

    private static Seq<Fin<Type>> Formed(Seq<(Type Marker, Fin<(ObjectDefinition Definition, Type Host)> Made)> objects)
        => objects.Map(static row => row.Made.Map(static made => made.Host))
            + objects.Bind(static row => row.Made.ToOption().ToSeq().Bind(made => made.Definition.Formerly.Map(former => Claimed(row.Marker, () => Migrated(made, former))))).Strict();

    private static Fin<Type> Migrated((ObjectDefinition Definition, Type Host) made, Former former)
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

internal sealed class HostedAssembly(Assembly body, Func<Harvest> harvest) : Assembly {
    private readonly Lazy<Harvest> _harvest = new(harvest);

    internal Harvest Harvest => _harvest.Value;

    public override string? FullName => body.FullName;

    public override Type[] GetExportedTypes() => [.. _harvest.Value.Hosts];
}
