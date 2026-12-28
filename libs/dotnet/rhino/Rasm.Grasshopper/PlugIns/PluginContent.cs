using Eto.Drawing;
using Grasshopper2;
using Grasshopper2.Documentation;
using Grasshopper2.Framework;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Storage.Files;
using Rasm.Traversals;

namespace Rasm.Grasshopper.PlugIns;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class PluginContent {

    // --- [FOLDERS]

    public static IO<Unit> AddDocumentation(FolderPath folder, bool enabled = true) {
        string path = folder.To();
        return Scopes.Changed(
            () => toSeq(Folders.DocumentationCustomFolderSet).Find(entry => StringComparer.InvariantCultureIgnoreCase.Equals(entry.folder, path)),
            selected => {
                selected.Match(Some: prior => Folders.AddCustomDocumentationFolder(prior.folder, prior.enabled), None: () => Folders.RemoveCustomDocumentationFolder(path));
                Docs.UpdateDatabase();
            }, Some((folder: path, enabled)));
    }

    public static IO<Unit> AddSnippets(FolderPath folder, bool isUser) {
        string path = folder.To();
        return IO.lift(() => SnippetServer.Folders.Contains(path, StringComparer.Ordinal)).Bind(known => unless(known,
            Scopes.Acquired(IO.lift(() => {
                SnippetServer.AddFolder(path, isUser);
                return Fault.Unless(SnippetServer.Folders.Contains(path, StringComparer.Ordinal), RhinoReason.Unavailable, path);
            }), _ => IO.lift(() => ignore(SnippetServer.RemoveFolder(path))).OnMainThread)).As()).OnMainThread;
    }

    public static HostEvent<(WatcherChangeTypes Kind, string Path)> Watched(FilePath path)
        => new(path.To(), deliver => Scopes.Acquired(IO.lift(() => Conversions.Required(Folders.WatchFile(path.To(),
            changed => deliver((WatcherChangeTypes.Changed, changed)),
            created => deliver((WatcherChangeTypes.Created, created)),
            deleted => deliver((WatcherChangeTypes.Deleted, deleted)),
            renamed => deliver((WatcherChangeTypes.Renamed, renamed))), subject: path))).Map(unit));

    // --- [DOCUMENTATION]

    public static IO<Unit> Illustrate(Func<string, Option<Bitmap>> render)
        => HostEvent.Of<ImageRequestEventArgs>(static handler => Docs.ImageRequest += handler, static handler => Docs.ImageRequest -= handler)
            .Subscribe(args => Optional(args.Name).Filter(static name => name.Length > 0).Bind(render).Iter(args.Fulfill)).OnMainThread;

    public static IO<int> ClearIllustrations(params Seq<string> fragments)
        => from files in IO.lift(() => Optional(Folders.DocumentationCacheFolder)
               .Filter(Directory.Exists).ToSeq()
               .Bind(static folder => toSeq(Directory.EnumerateFiles(folder, "*", SearchOption.AllDirectories)))
               .Filter(file => fragments.ForAll(fragment => Path.GetFileName(file.AsSpan()).Contains(fragment, StringComparison.OrdinalIgnoreCase))).Strict())
           from removed in files.IterM(static file => IO.lift(() => Try.lift(() => File.Delete(file)).Run()
               .MapFail(error => Fault.Of(RhinoReason.Unwritable, file, inner: error))))
           from updated in IO.lift(static () => { Docs.UpdateDatabase(); }).OnMainThread
           select files.Count;

    public static IO<Seq<ObjectProxy>> Undocumented
        => from roots in IO.lift(static () => Seq(Folders.DocumentationFolder, Folders.DocumentationAuthoringFolder)
               .Concat(Folders.DocumentationCustomFolders).Distinct(StringComparer.OrdinalIgnoreCase).ToArray()).OnMainThread
           from specified in IO.liftAsync(env => Task.Run(() => roots.Where(Directory.Exists)
               .SelectMany(static root => Directory.EnumerateFiles(root, "*", SearchOption.AllDirectories))
               .Select(static file => Guid.TryParse(Path.GetFileNameWithoutExtension(file), out Guid id) ? Some(id) : None)
               .Somes().ToFrozenSet(), env.Token))
           from objects in IO.lift(() => toSeq(ObjectProxies.Proxies).Filter(proxy => !proxy.Obsolete && !specified.Contains(proxy.Id)).Strict()).OnMainThread
           select objects;
}
