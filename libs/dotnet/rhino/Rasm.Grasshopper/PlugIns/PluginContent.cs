using Eto.Drawing;
using Grasshopper2;
using Grasshopper2.Documentation;
using Grasshopper2.Framework;
using Grasshopper2.UI;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Events;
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
            selected => selected.Match(Some: prior => Folders.AddCustomDocumentationFolder(prior.folder, prior.enabled), None: () => Folders.RemoveCustomDocumentationFolder(path)),
            Some((folder: path, enabled)));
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
            .Subscribe(args => Conversions.Present(args.Name).Bind(render).Iter(args.Fulfill));

    public static IO<int> ClearIllustrations(params Seq<string> fragments)
        => from files in IO.lift(() => Optional(Folders.DocumentationCacheFolder)
               .Filter(Directory.Exists).ToSeq()
               .Bind(static folder => toSeq(Directory.EnumerateFiles(folder, "*", SearchOption.AllDirectories)))
               .Filter(file => fragments.ForAll(fragment => Path.GetFileName(file.AsSpan()).Contains(fragment, StringComparison.OrdinalIgnoreCase))).Strict())
           from removed in files.IterM(static file => IO.lift(() => Try.lift(() => File.Delete(file)).Run()
               .MapFail(error => Fault.Of(RhinoReason.Unwritable, file, inner: error))))
           from updated in IO.lift(static () => { Docs.UpdateDatabase(); }).OnMainThread
           select files.Count;

    public static IO<Seq<ObjectProxy>> Undocumented(Rank minimum = Rank.Obscure)
        => IO.lift(() => {
            FrozenSet<Guid> missing = Docs.UnspecifiedObjects().Select(static item => item.Tag).OfType<Guid>().ToFrozenSet();
            FrozenSet<Guid>? specified = minimum is Rank.Hidden
                ? Exporter.CreateRoots().SelectMany(static root => root.AllItems).OfType<SpecItem>().Select(static item => item.Proxy.Id).ToFrozenSet()
                : null;
            return toSeq(ObjectProxies.Proxies).Filter(proxy => proxy.Nomen.Rank >= minimum && (proxy.Nomen.Rank is Rank.Hidden
                ? !proxy.Obsolete && specified?.Contains(proxy.Id) is false
                : missing.Contains(proxy.Id))).Strict();
        }).OnMainThread;
}
