using System.Globalization;
using Eto.Drawing;
using Grasshopper2;
using Grasshopper2.Documentation;
using Grasshopper2.Framework;
using Grasshopper2.Localisation;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.UI;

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
                    Docs.UpdateDatabase();
                    return path;
                }).OnMainThread,
                static registered => IO.lift(() => {
                    Folders.RemoveCustomDocumentationFolder(registered);
                    Docs.UpdateDatabase();
                }).OnMainThread)
            .Map(unit);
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
        => IO.lift(() => {
            string cacheFolder = Folders.DocumentationCacheFolder;
            if (string.IsNullOrWhiteSpace(cacheFolder) || !Directory.Exists(cacheFolder))
                return Fin.Succ(0);

            Seq<string> targets = toSeq(Directory.EnumerateFiles(cacheFolder, "*", SearchOption.AllDirectories))
                .Filter(file => {
                    string leaf = Path.GetFileName(file);
                    return fragments.ForAll(fragment => leaf.Contains(fragment, StringComparison.OrdinalIgnoreCase));
                })
                .Strict();
            return targets.FoldM(
                0,
                static (deleted, file) => Try.lift(() => {
                    File.Delete(file);
                    return deleted + 1;
                }).Run().MapFail(error => Fault.Of(RhinoReason.Unwritable, file, inner: error))).As();
        }).Bind(deleted => UpdateDatabase().Map(_ => deleted));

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
                    EventHandler<ImageRequestEventArgs> handler = (_, args) => {
                        if (args.Name is { Length: > 0 } imageName)
                            render(imageName).Iter(args.Fulfill);
                    };
                    Docs.ImageRequest += handler;
                    return handler;
                }).OnMainThread,
                static handler => IO.lift(() => { Docs.ImageRequest -= handler; }).OnMainThread)
            .Map(unit);

    public static IO<Seq<ObjectProxy>> UnspecifiedObjects()
        => IO.lift(static () => {
            Seq<string> roots = (Seq(Folders.DocumentationFolder, Folders.DocumentationAuthoringFolder) + toSeq(Folders.DocumentationCustomFolders))
                .Filter(static folder => !string.IsNullOrWhiteSpace(folder) && Directory.Exists(folder))
                .Distinct(StringComparer.OrdinalIgnoreCase)
                .Strict();
            HashSet<Guid> specified = toHashSet(roots.Bind(static root =>
                toSeq(Directory.EnumerateFiles(root, "*", SearchOption.AllDirectories))
                    .Choose(static file => Guid.TryParse(Path.GetFileNameWithoutExtension(file), out Guid id) ? Some(id) : None)));
            return toSeq(ObjectProxies.Proxies)
                .Filter(proxy => !proxy.Obsolete && !specified.Contains(proxy.Id))
                .Strict();
        }).OnMainThread;

    // --- [LOCALISATION]

    public static CultureInfo LanguageToCulture(Language language)
        => CultureInfo.GetCultureInfo(language switch {
            Language.English => "en",
            Language.Dutch => "nl",
            Language.Czech => "cs",
            Language.Hungarian => "hu",
            Language.French => "fr",
            Language.German => "de",
            Language.Spanish => "es",
            Language.Italian => "it",
            Language.Greek => "el",
            Language.Japanese => "ja",
            Language.Korean => "ko",
        });

    public static Option<Language> CultureToLanguage(CultureInfo culture)
        => culture.TwoLetterISOLanguageName.ToUpperInvariant() switch {
            "EN" => Some(Language.English),
            "NL" => Some(Language.Dutch),
            "CS" => Some(Language.Czech),
            "HU" => Some(Language.Hungarian),
            "FR" => Some(Language.French),
            "DE" => Some(Language.German),
            "ES" => Some(Language.Spanish),
            "IT" => Some(Language.Italian),
            "EL" => Some(Language.Greek),
            "JA" => Some(Language.Japanese),
            "KO" => Some(Language.Korean),
            _ => None,
        };

    public static IO<Language> CurrentLanguage()
        => IO.lift(static () => Settings.PrimaryUiLanguage).OnMainThread;

    public static IO<CultureInfo> CurrentCulture()
        => CurrentLanguage().Map(LanguageToCulture);

    public static IO<Unit> SetLanguage(Language language)
        => IO.lift(() => { Settings.PrimaryUiLang.Value = (int)language; }).OnMainThread;

    public static IO<Language> SyncLanguageFromHost()
        => IO.lift(static () => {
            Language target = CultureToLanguage(LocalText.Culture).IfNone(Language.English);
            if (Settings.PrimaryUiLanguage != target)
                Settings.PrimaryUiLang.Value = (int)target;

            return target;
        }).OnMainThread;

    public static HostEvent<Language> LanguageChanged { get; } = HostEvent.Of<EventArgs>(
            static handler => Settings.PrimaryUiLang.Changed += handler,
            static handler => Settings.PrimaryUiLang.Changed -= handler)
        .Choose(static _ => Some(Settings.PrimaryUiLanguage));
}
