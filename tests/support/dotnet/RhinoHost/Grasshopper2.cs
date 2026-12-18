using System.Globalization;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Framework;
using Grasshopper2.Parameters;
using Rasm.Grasshopper;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;

namespace Rasm.RhinoCommon.Host;

public static class GrasshopperHost {
    public static IO<Document> Inert
        => Scopes.Acquired(
            IO.lift(static () => Document.NewInertDocument()).OnMainThread,
            static document => IO.lift(document.Close).OnMainThread);

    internal static IO<Unit> Loaded { get; } =
        (from loaded in InstalledPlugIns.Load(new PlugInReference.Named("Grasshopper2"), new LoadOptions())
         from plugins in IO.lift(static () => PluginServer.LoadAllScopedPlugins())
         from checkedPlugins in when(plugins.failed > 0,
             IO.fail<Unit>(Error.New(string.Create(CultureInfo.InvariantCulture, $"Grasshopper failed to load {plugins.failed} scoped plug-ins.")))).As()
         from registered in IO.lift(static () => PluginShell.Registered(toSeq(Registered.Hosted)))
         select unit).OnMainThread;

    public static Fin<Tree<T>> Output<T>(IParameter output, CancellationToken token) where T : notnull
        => from tree in Conversions.Required(output.State.Data.Tree(), subject: output.InstanceId)
           from typed in toSeq(tree.NonNullItems).Traverse(item => Conversions.Cast<T>(item, output.InstanceId)).As()
           from converted in Conversions.Required(tree.TryConvert<T>(token, record: null), subject: output.InstanceId)
           select converted;
}
