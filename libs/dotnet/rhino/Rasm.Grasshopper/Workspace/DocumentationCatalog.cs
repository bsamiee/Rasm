using System.Globalization;
using Eto.Drawing;
using Grasshopper2;
using Grasshopper2.Documentation;
using Grasshopper2.Framework;
using Grasshopper2.Localisation;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.UI;
using Rasm.Traversals;

namespace Rasm.Grasshopper.Workspace;

// --- [TYPES] ---------------------------------------------------------------------------

public enum FileChangeKind {
    Changed,
    Created,
    Deleted,
    Renamed,
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record FileWatchEvent(FileChangeKind Kind, string Path);

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DocumentationCatalog {

    // --- [FOLDERS]

    public static IO<FolderPath> DocumentationFolder()
        => IO.lift(static () => FolderPath.From(Folders.DocumentationFolder)).OnMainThread;

    public static IO<FolderPath> CacheFolder()
        => IO.lift(static () => FolderPath.From(Folders.DocumentationCacheFolder)).OnMainThread;

    public static IO<Seq<string>> CustomFolders()
        => IO.lift(static () => toSeq(Folders.DocumentationCustomFolders).Strict()).OnMainThread;

    public static IO<Unit> RegisterCustomFolder(FolderPath folder, bool enabled = true) {
        string path = folder.To();
        return Scopes.Acquired(
                IO.lift(() => {
                    Folders.AddCustomDocumentationFolder(path, enabled);
                    return path;
                }).OnMainThread,
                static registered => IO.lift(() => { Folders.RemoveCustomDocumentationFolder(registered); }).OnMainThread >> UpdateDatabase())
            .Bind(_ => UpdateDatabase());
    }

    public static HostEvent<FileWatchEvent> WatchedFile(FilePath path)
        => new(
            path.To(),
            deliver => Scopes.Acquired(IO.lift(() => Folders.WatchFile(
                    path.To(),
                    changed => deliver(new FileWatchEvent(FileChangeKind.Changed, changed)),
                    created => deliver(new FileWatchEvent(FileChangeKind.Created, created)),
                    deleted => deliver(new FileWatchEvent(FileChangeKind.Deleted, deleted)),
                    renamed => deliver(new FileWatchEvent(FileChangeKind.Renamed, renamed)))))
                .Map(unit));

    public static IO<Unit> WatchForSoftReload(FilePath path, SoftReloadStep step)
        => PlugInReload.RegisterSoft(step) >> WatchedFile(path).Within(_ => step.Refresh, Delivery.Posted);

    // --- [DOCUMENTATION]

    public static IO<Unit> UpdateDatabase() => IO.lift(static () => { Docs.UpdateDatabase(); }).OnMainThread;

    public static IO<Unit> RegisterSoftReload(string name = "gh2.documentation")
        => PlugInReload.RegisterSoft(new SoftReloadStep(name, UpdateDatabase()));

    public static IO<int> WipeImageCaches(Seq<string> fragments = default)
        => from files in IO.lift(() => Optional(Folders.DocumentationCacheFolder)
               .Filter(Directory.Exists).ToSeq()
               .Bind(static folder => toSeq(Directory.EnumerateFiles(folder, "*", SearchOption.AllDirectories)))
               .Filter(file => {
                   string leaf = Path.GetFileName(file);
                   return fragments.ForAll(fragment => leaf.Contains(fragment, StringComparison.OrdinalIgnoreCase));
               }).Strict())
           from removed in files.IterM(static file => IO.lift(() => Try.lift(() => File.Delete(file)).Run()
               .MapFail(error => Fault.Of(RhinoReason.Unwritable, file, inner: error))))
           from updated in UpdateDatabase()
           select files.Count;

    public static IO<bool> BrowserVisible() => IO.lift(static () => Docs.BrowserVisible).OnMainThread;

    public static IO<Unit> ShowSpec(Guid objectId)
        => IO.lift(() => { Docs.ShowSpecInNewWindow(objectId); }).OnMainThread;

    public static IO<Unit> ShowTopic(string title)
        => IO.lift(() => Fault.Unless(!string.IsNullOrWhiteSpace(title), RhinoReason.Invalid, title)
            .Map(_ => fun(() => { Docs.ShowTopicInNewWindow(title); })())).OnMainThread;

    public static IO<Unit> ShowTerm(string word)
        => IO.lift(() => Fault.Unless(!string.IsNullOrWhiteSpace(word), RhinoReason.Invalid, word)
            .Map(_ => fun(() => { Docs.ShowTermInNewWindow(word); })())).OnMainThread;

    public static IO<Unit> ShowWindow(string title = "")
        => IO.lift(() => { Docs.ShowNewWindow(title); }).OnMainThread;

    public static IO<Unit> ShowExportWindow()
        => IO.lift(static () => { Docs.ShowExportWindow(); }).OnMainThread;

    public static IO<Unit> OnImageRequest(Func<string, Option<Bitmap>> render)
        => Scopes.Acquired(
                IO.lift(() => {
                    EventHandler<ImageRequestEventArgs> handler = (_, args)
                        => Optional(args.Name).Filter(static name => name.Length > 0).Bind(render).Iter(args.Fulfill);
                    Docs.ImageRequest += handler;
                    return handler;
                }).OnMainThread,
                static handler => IO.lift(() => { Docs.ImageRequest -= handler; }).OnMainThread)
            .Map(unit);

    public static IO<Seq<ObjectProxy>> UnspecifiedObjects()
        => IO.lift(static () => {
            FrozenSet<Guid> specified = Seq(Folders.DocumentationFolder, Folders.DocumentationAuthoringFolder)
                .Concat(Folders.DocumentationCustomFolders)
                .Where(Directory.Exists)
                .Distinct(StringComparer.OrdinalIgnoreCase)
                .SelectMany(static root => Directory.EnumerateFiles(root, "*", SearchOption.AllDirectories))
                .Select(static file => Guid.TryParse(Path.GetFileNameWithoutExtension(file), out Guid id) ? Some(id) : None)
                .Somes()
                .ToFrozenSet();
            return toSeq(ObjectProxies.Proxies)
                .Filter(proxy => !proxy.Obsolete && !specified.Contains(proxy.Id))
                .Strict();
        }).OnMainThread;

    // --- [LOCALISATION]

    public static CultureInfo LanguageToCulture(Language language)
        => CultureInfo.GetCultureInfo(Translation.LanguageCode(language));

    public static Option<Language> CultureToLanguage(CultureInfo culture)
        => toSeq(Translation.SupportedLanguages).Find(language =>
            string.Equals(Translation.LanguageCode(language), culture.TwoLetterISOLanguageName, StringComparison.OrdinalIgnoreCase));

    public static IO<Language> CurrentLanguage()
        => IO.lift(static () => Settings.PrimaryUiLanguage).OnMainThread;

    public static IO<CultureInfo> CurrentCulture()
        => CurrentLanguage().Map(LanguageToCulture);

    public static IO<Unit> SetLanguage(Language language)
        => IO.lift(() => { Settings.PrimaryUiLang.Value = (int)language; }).OnMainThread;

    public static IO<Language> SyncLanguageFromHost()
        => (from target in IO.lift(static () => CultureToLanguage(LocalText.Culture).IfNone(Language.English))
            from changed in when(Settings.PrimaryUiLanguage != target, SetLanguage(target)).As()
            select target).OnMainThread;

    public static HostEvent<Language> LanguageChanged { get; } = HostEvent.Of<EventArgs>(
            static handler => Settings.PrimaryUiLang.Changed += handler,
            static handler => Settings.PrimaryUiLang.Changed -= handler)
        .Choose(static _ => Some(Settings.PrimaryUiLanguage));
}
