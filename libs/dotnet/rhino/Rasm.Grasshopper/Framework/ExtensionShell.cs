using System.Reflection;
using Grasshopper2.Doc;
using Grasshopper2.Framework;
using Grasshopper2.UI.Icon;
using Rasm.Grasshopper.Canvases;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.Styling;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.UI.Styling;

namespace Rasm.Grasshopper.Framework;

// --- [COMPOSITION] ---------------------------------------------------------------------

public static class ExtensionShell {

    // --- [KINDS]

    public static PluginMembers Digitizer<TDefinition>(Plugin host, Seq<Hosted> hosted) where TDefinition : IDefined<DigitizerDefinition> {
        Assembly body = typeof(TDefinition).Assembly;
        Fin<GrasshopperDefinition> declared = hosted.Choose(static row => row switch {
            Hosted.Plugin plugin => Some(plugin),
            Hosted.Data or Hosted.Object => Option<Hosted.Plugin>.None,
        }) switch {
            [] => new GrasshopperDefinition(),
            [var plugin] => Declared(plugin.Marker, plugin.Definition),
            var plugins => Fault.Of(RhinoReason.Taken, plugins.Map(static plugin => plugin.Marker)),
        };
        return Build(host, body, declared, () => Collect(Session.Run(
            from id in IO.lift(Conversions.Identified(body))
            from loaded in InstalledPlugIns.Load(new PlugInReference.Keyed(id), new LoadOptions())
            select PluginShell.Registered(hosted))));
    }

    // --- [SHARED]

    internal static PluginMembers Build(Plugin host, Assembly body, Fin<GrasshopperDefinition> declared, Func<Harvest> harvest) {
        GrasshopperDefinition definition = declared.IfFail(static _ => new GrasshopperDefinition());
        HostedAssembly harvested = new(body, harvest);
        IO<Unit> admitted = IO.lift(() => declared.Match(Succ: static _ => Seq<Error>(), Fail: static error => Seq(error))
                + harvested.Harvest.Refused
                + harvested.Harvest.Hosts.Filter(type => !host.OwnsObject(type)).Map(static Error (type) => Fault.Of(RhinoReason.Declined, type)))
            .Bind(refused => (definition.Admission, refused) switch {
                (_, { IsEmpty: true }) => unitIO,
                (Admission.Whole, var vetoed) => IO.fail<Unit>(Fault.Of(RhinoReason.Declined, (host.Id, host.Name), inner: Error.Many(vetoed))),
                (Admission.Partial, var tolerated) => IO.lift(() => tolerated.Iter(static error => Session.Failed(error))),
            });
        IO<Unit> opened =
            from loaded in definition.Loaded
            from themes in definition.Themes.MapM(static theme => theme.Install).As()
            from attached in unless(definition.Editor.IsEmpty && definition.Canvas.IsEmpty, when(Readiness.Attainable(LoadState.Editor), EditorExtension.Opened(editor =>
                EditorExtension.Attach(editor, definition.Editor) >> CanvasExtension.Attach(editor.Canvas, definition.Canvas))).As()).As()
            select unit;
        return new(
            () => ignore(Session.Run(admitted).Map(_ => Session.StartAsync(opened.Scoped())).ThrowIfFail()),
            definition.Icon.IfNone(() => ComponentIcons.Conventional(body, IconResource.Mark).IfNone(() => StandardIcons.LetterDisc(host.Name))),
            () => [body, harvested]) {
            LicenceDescription = definition.Licence.ValueUnsafe(),
            LicenceAgreement = definition.Agreement.ValueUnsafe(),
            DocumentationFolder = definition.Documentation.Map(static folder => folder.To()).ValueUnsafe(),
        };
    }

    internal static Harvest Collect(Fin<Seq<Fin<Type>>> outcome)
        => outcome.Match(
            Succ: static rows => new Harvest(
                rows.Choose(static row => row.ToOption()).Filter(static type => type.IsAssignableTo(typeof(IDocumentObject))).Distinct(),
                rows.Choose(static row => row.Match(Succ: static _ => Option<Error>.None, Fail: static error => Some(error)))),
            Fail: static error => new Harvest([], [error]));

    internal static Fin<GrasshopperDefinition> Declared(Type marker, Func<GrasshopperDefinition> read)
        => Try.lift(read).Run().MapFail(error => Fault.Of(RhinoReason.Declined, marker, inner: error));
}
