using System.Reflection;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Toolbars;
using Rasm.Skia.Editing;
using Rasm.Traversals;

namespace Rasm.RhinoCommon.PlugIns;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record SchemeDefinition {
    public Option<WindowLayout> Layout { get; init; }
    public Seq<RhinoTheme> Themes { get; init; }
    public Seq<IO<Unit>> FirstStart { get; init; }
    public Seq<IO<Unit>> Load { get; init; }

    internal IO<Unit> Applied(Scheme scheme, Assembly assembly)
        => from record in IO.lift(() => SettingsNode.Current.Map(node => Preference.Stored<string>(node.Child(nameof(Scheme)), new Key.Named(scheme.FolderName))))
           from version in IO.lift(() => Conversions.Required(assembly.GetName().Version, subject: assembly))
           let edition = Some(version.ToString())
           from held in record.Read
           from first in when(held != edition,
               from themes in unless(Themes.IsEmpty, RhinoTheme.Following(Themes)).As()
               from started in FirstStart.IterM(identity).Scoped()
               let recorded = record.Write(edition)
               from applied in Layout.Map(layout => Restored(layout, recorded)).IfNone(recorded)
               select unit).As()
           from loaded in Load.IterM(identity).Scoped()
           select unit;

    private static IO<Unit> Restored(WindowLayout layout, IO<Unit> recorded)
        => (from pending in IO.lift(static () => Ref(Option<Owned<Unit>>.None))
            let restore = CommandMenu.ActiveDocument
                .Bind(active => active.Traverse(doc => layout.Restore(doc) >> recorded >> Scopes.Clear(pending)).As().Map(unit))
            from watched in Scopes.Replace(pending, (HostLifecycle.Initialized + DocumentEvents.Activated.Signal()).PerTurn()
                .Within(_ => restore))
            from applied in restore
            select unit).Scoped().OnMainThread;
}
