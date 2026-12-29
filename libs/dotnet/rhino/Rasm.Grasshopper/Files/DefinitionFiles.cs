using Eto.Drawing;
using Grasshopper2;
using Grasshopper2.Doc;
using Grasshopper2.Extensions;
using Grasshopper2.Framework;
using Grasshopper2.Interop;
using Grasshopper2.SpecialObjects;
using Grasshopper2.UI;
using Grasshopper2.UI.Canvas;
using GrasshopperIO.DataBase;
using NodaTime;
using Rasm.Grasshopper.Documents;
using Rasm.Grasshopper.PlugIns;
using Rasm.RhinoCommon;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;

namespace Rasm.Grasshopper.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record DefinitionFragment(ReadOnlyMemory<byte> Content) {
    public Option<FilePath> Origin { get; init; }

    internal GrasshopperIO.IReader Root => GrasshopperIO.IO.ReadNodeFromByteArray(Content.ToArray(), Origin.Map(static path => path.To()).ValueUnsafe());

    internal Document Decoded() => new(Root);
}

public sealed record Grasshopper1Content(string Xml);

public enum RecentPeriod { Today, Yesterday, ThisWeek, ThisMonth, Older }

public readonly union DefinitionSource(FilePath, Stream, SessionEntry, ClipboardKind, DefinitionFragment, Grasshopper1Content, IO<Document>);

public enum MissingPlugins { Placeholders, Ask, Install, InstallFleeting }

public sealed record Opening {
    public Option<DocumentBag> Bag { get; init; }
    public Option<Document> Parent { get; init; }
    public Seq<Document> Blocking { get; init; }
    public MissingPlugins Missing { get; init; }
    public NodaTime.Duration TimestampTolerance { get; init; } = NodaTime.Duration.FromSeconds(1);
    public Option<IProgress<string>> Log { get; init; }
    public bool TrackFiles { get; init; }
    public bool ReportErrors { get; init; }
}

public sealed record Saving {
    public FileContents Contents { get; init; } = FileContents.All;
    public Option<GrasshopperIO.DataBase.Compression> Compression { get; init; }
    public BackupMethod Backup { get; init; } = BackupMethod.Default;
    public Option<string> Stamp { get; init; }
    public Option<Action<Archive>> Sidecars { get; init; }
    public bool TrackFiles { get; init; }
    public bool ReportErrors { get; init; }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DefinitionFiles {
    extension(Document) {
        public static IO<Document> Open(DefinitionSource source, Opening? opening = null) {
            Opening options = opening ?? new Opening();
            return from ready in InstalledPlugins.Reached(LoadState.Plugins)
                   from stored in IO.lift(() => Stored(source, options.TimestampTolerance))
                   from held in IO.lift(() => stored.Bind(file => Held(options, file))).OnMainThread
                   from document in held.Match(Some: static document => IO.pure(document), None: () => Fresh(source, options, stored))
                   select document;
        }
    }

    extension(DocumentBag bag) {
        public IO<Document> Open(FilePath path, OpenDocumentOptions options = OpenDocumentOptions.Default)
            => IO.lift(() => {
                HashSet<Guid> prior = toHashSet(toSeq(bag.All).Map(static stack => stack.Root.Identity));
                return from opened in Fault.Unless(bag.TryOpenDocument(path.To(), options), RhinoReason.Declined, path)
                       from stack in ((options.HasFlag(OpenDocumentOptions.Detach) ? Option<DocumentStack>.None
                               : Conversions.Present(bag.Index(path.To())).Map(index => bag[index]))
                           || toSeq(bag.All).Find(stack => !prior.Contains(stack.Root.Identity))).ToFin(Fault.Of(RhinoReason.Declined, path))
                       select stack.Head;
            }).OnMainThread;

        public IO<Unit> Return(Document child, bool accept)
            => child.Exclusively((
                from head in IO.lift(() => Fault.Unless(bag.All.Any(stack => stack.Head == child), RhinoReason.Missing, child.Identity))
                from hidden in Scopes.Changed(
                    () => child.Display.Enabled,
                    enabled => ignore((!enabled || child.State is not (DocumentState.Closing or DocumentState.Closed)) && (child.Display.Enabled = enabled)),
                    value: false)
                from popped in IO.lift(() => Fault.Unless(bag.Pop(child, accept), RhinoReason.Declined, child.Identity))
                select unit).Bracket().OnMainThread);
    }

    internal static IO<Unit> Close(Document document)
        => IO.lift(() => {
            document.Display.Enabled = false;
            document.Close();
        }).OnMainThread;

    // --- [SOURCES]

    private static Option<(string Path, Option<SessionEntry> Recovery)> Stored(DefinitionSource source, NodaTime.Duration tolerance)
        => source switch {
            FilePath path => Some((path.To(), Option<SessionEntry>.None)),
            SessionEntry entry => Conversions.Present(entry.AutoSavePath).Filter(path => entry switch {
                { Kind: SessionEntryKind.Unnamed } => true,
                _ when !File.Exists(path) => false,
                _ when !File.Exists(entry.OriginalPath) => true,
                _ => entry.WasModified && (entry.OriginalLastWriteUtc == default
                    || (File.GetLastWriteTimeUtc(entry.OriginalPath) - entry.OriginalLastWriteUtc).ToDuration() <= tolerance),
            }).Map(path => (Path: path, Recovery: Some(entry)))
                || Conversions.Present(entry.OriginalPath).Map(static path => (Path: path, Recovery: Option<SessionEntry>.None)),
            Stream or ClipboardKind or DefinitionFragment or Grasshopper1Content or IO<Document> => None,
        };

    private static Option<Document> Held(Opening opening, (string Path, Option<SessionEntry> Recovery) file)
        => (opening.Blocking + opening.Bag.ToSeq().Bind(static bag => toSeq(bag.All).Map(static stack => stack.Root)))
            .Find(document => document.State is not (DocumentState.Closing or DocumentState.Closed)
                && (string.Equals(document.File.Path, file.Path, StringComparison.OrdinalIgnoreCase)
                    || file.Recovery.Exists(entry => entry.Kind is SessionEntryKind.Named
                        && string.Equals(document.File.Path, entry.OriginalPath, StringComparison.OrdinalIgnoreCase))));

    // --- [DOCUMENTS]

    private static IO<Document> Fresh(DefinitionSource source, Opening opening, Option<(string Path, Option<SessionEntry> Recovery)> stored) {
        Option<bool> fleeting = opening.Missing switch {
            MissingPlugins.Placeholders or MissingPlugins.Ask => None,
            MissingPlugins.Install => Some(value: false),
            MissingPlugins.InstallFleeting => Some(value: true),
        };
        static IO<Unit> Complete(Seq<Fin<RestoreReport>> packages) => IO.lift(packages.Traverse(identity).As()).Map(unit);
        IO<Document> open = (
            from parent in IO.lift(() => Fault.Unless(opening.Parent.ForAll(ancestor =>
                opening.Bag.Exists(bag => bag.All.Any(stack => stack.Head == ancestor))), RhinoReason.Missing, opening.Parent)).OnMainThread
            from content in Content(source)
            from listed in fleeting.Traverse(temporary => IO.lift(() => Listed(stored, content)).Bind(plugins => plugins.Restore(temporary, opening.Log)).Bind(Complete)).As()
            from document in Scopes.Acquired(Read(source, opening, stored, content), Close)
            let recovery = stored.Bind(static file => file.Recovery)
            from named in recovery.Traverse(entry => Renamed(document, entry)).As()
            from migrated in source is Grasshopper1Content { Xml: var xml } ? Migrated(document, xml).OnMainThread : unitIO
            from found in fleeting.Traverse(temporary => document.RestorePlugins(temporary, opening.Log, Grasshopper2.Undo.ActionList.Empty)
                .Bind(static restored => Complete(restored.Packages))).As()
            from placed in Placed(opening, document, recovery)
            select document).BracketFail();
        return opening.Bag.IsSome ? open : Scopes.Acquired(open, Close);
    }

    private static IO<Option<DefinitionFragment>> Content(DefinitionSource source)
        => source switch {
            Stream stream => (
                from buffer in use(static () => new MemoryStream())
                from copied in IO.liftAsync(environment => stream.CopyToAsync(buffer, environment.Token).ToUnit())
                select Some(new DefinitionFragment(buffer.ToArray()))).Bracket(),
            DefinitionFragment fragment => IO.pure(Some(fragment)),
            FilePath or SessionEntry or ClipboardKind or Grasshopper1Content or IO<Document> => IO.pure(Option<DefinitionFragment>.None),
        };

    private static PluginRequirements Listed(Option<(string Path, Option<SessionEntry> Recovery)> stored, Option<DefinitionFragment> content)
        => (content.Map(static fragment => Try.lift(() => fragment.Root is Node node ? DefinitionSummary.Required(node) : PluginRequirements.Empty).Run())
                || stored.Map(static file => FilePath.From(file.Path).Bind(static path => DefinitionSummary.Summarised(path, FileContents.Plugins | FileContents.Objects))
                    .Map(static summary => summary.Requirements)))
            .Bind(static read => read.ToOption()).IfNone(static () => PluginRequirements.Empty);

    private static IO<Document> Read(DefinitionSource source, Opening opening, Option<(string Path, Option<SessionEntry> Recovery)> stored, Option<DefinitionFragment> content) {
        DocumentIO Reader(bool trackFiles)
            => new(document: null, trackFiles, opening.ReportErrors, retainRoot: false, opening.Missing is MissingPlugins.Ask);

        Fin<Document> Open((string Path, Option<SessionEntry> Recovery) file)
            => Try.lift(() => {
                DocumentIO io = Reader(opening.TrackFiles && file.Recovery.IsNone);
                return Fault.Unless(io.Open(file.Path), RhinoReason.Unreadable, file.Path).Bind(_ => Conversions.Required(io.Document, subject: file.Path));
            }).Run().MapFail(error => error switch {
                _ when error.HasException<FileNotFoundException>() || error.HasException<DirectoryNotFoundException>() => Fault.Of(RhinoReason.Missing, file.Path, inner: error),
                { IsExceptional: true } => Fault.Of(RhinoReason.Unreadable, file.Path, inner: error),
                _ => error,
            });

        return (source switch {
            FilePath or SessionEntry => IO.lift(() => stored.ToFin(Fault.Of(RhinoReason.Missing, typeof(SessionEntry))).Bind(Open)),
            ClipboardKind kind => IO.lift(() => Conversions.Known(kind).Bind(known => Fault.Unless(known is not ClipboardKind.Instance, RhinoReason.Unsupported, known)).Bind(_ => {
                DocumentIO io = Reader(trackFiles: false);
                return Fault.Unless(io.Paste(kind), RhinoReason.Missing, kind).Bind(_ => Conversions.Required(io.Document, subject: kind));
            })),
            Stream or DefinitionFragment => IO.lift(() => content.ToFin(Fault.Of(RhinoReason.Missing, typeof(DefinitionFragment))).Bind(static fragment => Try.lift(fragment.Decoded).Run()
                .MapFail(static error => Fault.Of(RhinoReason.Unreadable, typeof(DefinitionFragment), inner: error)))),
            Grasshopper1Content => IO.lift(Document.NewInactiveDocument),
            IO<Document> made => made,
        }).OnMainThread;
    }

    private static IO<Unit> Renamed(Document document, SessionEntry entry)
        => IO.lift(() => {
            document.File.Path = entry.Kind switch {
                SessionEntryKind.Named => entry.OriginalPath,
                SessionEntryKind.Unnamed => null,
            };
            document.File.FileOverwriteWarning = null;
            document.Modify();
        }).OnMainThread;

    private static IO<Unit> Migrated(Document document, string xml)
        => from host in IO.lift(() => Conversions.Required(Grasshopper1.Instance, subject: nameof(Grasshopper1)))
           from members in Calls.Many(() => host.CreateAndMigrate(xml, PointF.Empty))
           from added in members.IterM(member => IO.lift(() => Fault.Unless(document.Objects.Add(member), RhinoReason.Declined, member.InstanceId)))
           select unit;

    private static IO<Unit> Placed(Opening opening, Document document, Option<SessionEntry> recovered) {
        IO<Unit> Push(DocumentBag bag)
            => (Scopes.Released(IO.lift(() => Fault.Unless(
                    bag.Index(document) < 0 || bag.Pop(document, accept: false), RhinoReason.Declined, document.Identity)))
                >> IO.lift(() => Fault.Unless(bag.Push(document, opening.Parent.ValueUnsafe()) && bag.Current == document,
                    RhinoReason.Declined, document.Identity))).BracketFail().OnMainThread;

        IO<Unit> place = opening.Bag.Traverse(Push).As().Map(unit);
        return recovered.Filter(entry => opening.Bag.IsSome && entry.Kind is SessionEntryKind.Unnamed).Match(
            Some: entry => (
                from destination in IO.lift(() => Conversions.Required(document.File.AutoSaveFilePath, subject: entry.Identity))
                from moved in when(!string.Equals(destination, entry.AutoSavePath, StringComparison.Ordinal),
                    Scopes.Acquired(IO.lift(() => File.Move(entry.AutoSavePath, destination)),
                        _ => IO.lift(() => File.Move(destination, entry.AutoSavePath)))).As()
                from placed in place
                select unit).BracketFail().OnMainThread.Uninterrupted,
            None: () => place);
    }

    // --- [SAVING]

    extension(Document document) {
        public IO<Unit> Save(FilePath path, Saving? saving = null)
            => Published(document, path, saving ?? new Saving()).Bind(saved => IO.lift(() => {
                _ = document.File.HasPath || document.File.DeleteAutoSaveFile();
                document.File.Path = path.To();
            }).Bind(_ => when(document.Modifications == saved, IO.lift(document.Unmodify)).As()).OnMainThread);

        public IO<Unit> SaveCopy(FilePath path, Saving? saving = null) => Published(document, path, saving ?? new Saving()).Map(unit);

        public IO<Unit> Write(Stream stream, FileContents contents = FileContents.All)
            => document.Exclusively(IO.lift(() => {
                Node node = Node.Create(nameof(Document));
                document.Store(node, contents);
                return GrasshopperIO.IO.WriteNodeToByteArray(node, document.File.Path);
            }).OnMainThread).Bind(bytes => IO.liftAsync(environment => stream.WriteAsync(bytes.AsMemory(), environment.Token).AsTask().ToUnit()));

        public IO<DefinitionFragment> Capture(ObjectQuery objects)
            => document.Exclusively(IO.lift(Fin<DefinitionFragment> () => {
                Seq<IDocumentObject> roots = objects.Find(document).Map(static member => member.FoundingObject).Distinct().Strict();
                Seq<IDocumentObject> descendants = Reachability.From(roots,
                    static members => members.Bind(static member => member is GroupObject group ? toSeq(group.Content) : []));
                HashSet<Guid> selected = toHashSet((roots + descendants).Map(static member => member.InstanceId));
                return Fault.Unless(!selected.IsEmpty, RhinoReason.Missing, objects).Map(_ => {
                    Node root = Node.Create(nameof(Document));
                    GrasshopperIO.IWriter writer = root;
                    document.Objects.Store(writer.CreateWriter(nameof(Document.Objects)), member => selected.Contains(member.InstanceId));
                    return new DefinitionFragment(GrasshopperIO.IO.WriteNodeToByteArray(root, document.File.Path)) {
                        Origin = Conversions.Present(document.File.Path).Bind(static path => FilePath.From(path).ToOption()),
                    };
                });
            }).OnMainThread);

        public IO<Unit> CopyToClipboard(ObjectQuery objects, ClipboardKind kind = ClipboardKind.Global)
            => (from supported in IO.lift(() => Conversions.Known(kind)
                    .Bind(static known => Fault.Unless(known is ClipboardKind.Global or ClipboardKind.Local, RhinoReason.Unsupported, known)))
                from fragment in document.Capture(objects)
                from detached in Scopes.Acquired(IO.lift(fragment.Decoded), Close)
                from selected in ObjectQuery.Everything.Select(detached, SelectionMode.Include)
                from copied in IO.lift(() => Fault.Unless(new DocumentIO(detached, trackFiles: false, reportErrors: false).Copy(kind), RhinoReason.Declined, kind))
                select unit).Bracket().OnMainThread;
    }

    private static IO<int> Published(Document document, FilePath path, Saving saving) {
        Fin<Unit> Added(Archive archive, Action<Archive> add, FilePath staged)
            => Try.lift(() => {
                archive.Compression = saving.Compression.IfNone(archive.Compression);
                add(archive);
                archive.Write(staged.To());
            }).Run().MapFail(error => Fault.Of(RhinoReason.Unwritable, path, inner: error));

        return (from allowed in IO.lift(Fin<bool> () => (Settings.SandBox && File.Exists(path.To()), RhinoApp.IsRunningUnattended) switch {
            (false, _) => true,
            (true, true) => false,
            (true, false) => Private($"{nameof(DocumentIO)}.{nameof(DocumentIO.SandBoxAllowsSave)}", () => DocumentIO.SandBoxAllowsSave(path.To())),
        }).OnMainThread
                from permitted in IO.lift(Fault.Unless(allowed, RhinoReason.Declined, path))
                from staged in Scopes.Acquired(IO.lift(() => {
                    _ = Directory.CreateDirectory(path.Folder.To());
                    return path.Folder[NamePart.Create($".{Guid.NewGuid():N}"), path.Extension.IfNone(static () => FileExtension.Create(DocumentIO.G2ZipExtension))];
                }), static file => IO.lift(() => File.Delete(file.To())))
                from saved in document.Exclusively(IO.lift(() => Written(document, staged, path, saving)).OnMainThread)
                from added in saving.Sidecars.Traverse(add => Archive.Load(staged).Bind(archive => IO.lift(() => Added(archive, add, staged)))
                    >> IO.lift(() => Private($"{nameof(TrustedFiles)}.{nameof(TrustedFiles.Trust)}", fun(() => TrustedFiles.Trust(staged.To()))).IfFail(static error => Session.Failed(error)))).As()
                from kept in BackedUp(document, path, saving)
                from published in FilePublication.Publish(staged, path)
                from tracked in when(saving.TrackFiles, IO.lift(() => RecentFiles.AddFile(path.To(), RecentFiles.State.Modified))).As()
                select saved).Bracket();
    }

    private static Fin<int> Written(Document document, FilePath staged, FilePath path, Saving saving) {
        DocumentIO io = new(document, trackFiles: false, saving.ReportErrors);
        io.Compression = saving.Compression.IfNone(io.Compression);
        return Try.lift(() => StringComparer.OrdinalIgnoreCase.Equals(Path.GetExtension(path.To()), DocumentIO.G2SmlExtension)
                ? io.Export(staged.To(), saving.Contents)
                : io.SaveCopy(staged.To(), saving.Contents, BackupMethod.None)).Run()
            .MapFail(error => Fault.Of(RhinoReason.Unwritable, path, inner: error))
            .Bind(written => Fault.Unless(written, RhinoReason.Unwritable, path))
            .Map(_ => document.Modifications);
    }

    private static IO<Unit> BackedUp(Document document, FilePath path, Saving saving)
        => (from method in IO.lift(() => Conversions.Known(saving.Backup is BackupMethod.Default ? document.File.BackupMethod : saving.Backup))
            from copied in unless(method is BackupMethod.None or BackupMethod.Default || Settings.SandBox || !File.Exists(path.To()),
                IO.lift(() => Private($"{nameof(DocumentIO)}.{nameof(DocumentIO.ResolvePath)}", () => new DocumentIO(document).ResolvePath(path.To(),
                    method is BackupMethod.UserFolder && !Directory.Exists(document.File.BackupUserFolder) ? BackupMethod.SameFolder : method,
                    saving.Stamp.IfNone(document.File.BackupTimestampWithFallback)))
                    .Bind(backup => Try.lift(() => File.Copy(path.To(), backup)).Run().MapFail(error => Fault.Of(RhinoReason.Unwritable, (path, method), inner: error))))).As()
            select unit).OnMainThread;

    // --- [RECENT_FILES]

    public static IO<Seq<(RecentPeriod Period, Seq<RecentFiles.File> Files)>> Recent(TimeProvider time,
        Func<LocalDate, LocalDate>? weekStart = null, Func<LocalDate, LocalDate>? monthStart = null)
        => IO.lift(() => {
            LocalDate today = LocalDate.FromDateTime(time.GetLocalNow().Date);
            LocalDate yesterday = today.PlusDays(-1);
            LocalDate week = weekStart?.Invoke(today) ?? today.PlusWeeks(-1);
            LocalDate month = monthStart?.Invoke(today) ?? today.PlusDays(-31);
            return toSeq(RecentFiles.GetFiles().Where(static entry => File.Exists(entry.Path))
                .GroupBy(entry => LocalDate.FromDateTime(TimeZoneInfo.ConvertTimeFromUtc(entry.Time, time.LocalTimeZone)) switch {
                    var date when date >= today => RecentPeriod.Today,
                    var date when date == yesterday => RecentPeriod.Yesterday,
                    var date when date >= week => RecentPeriod.ThisWeek,
                    var date when date >= month => RecentPeriod.ThisMonth,
                    _ => RecentPeriod.Older,
                }).OrderBy(static group => group.Key))
                .Map(static group => (Period: group.Key, Files: toSeq(group).Strict())).Strict();
        });

    public static IO<Unit> Remember(FilePath path, RecentFiles.State state = RecentFiles.State.Unchanged)
        => IO.lift(() => Fault.Unless(path.To().AsSpan().IndexOfAny(',', '\r', '\n') < 0, RhinoReason.Invalid, path).Map(_ => fun(() => RecentFiles.AddFile(path.To(), state))()));

    public static IO<int> Forget(FilePath path)
        => IO.lift(() => RecentFiles.GetFiles().Count(entry => StringComparer.OrdinalIgnoreCase.Equals(entry.Path, path.To()) && RecentFiles.PurgeFile(entry.Path)));

    // --- [SESSIONS]

    public static IO<Seq<SessionEntry>> Recoverable
        => Entries(static entry => entry is { WasModified: true } and not { Kind: SessionEntryKind.Unnamed, ParentEntryIndex: >= 0 } && File.Exists(entry.AutoSavePath));

    extension(Editor editor) {
        public IO<Unit> SaveSession
            => IO.lift(() => Fault.Unless(Settings.SandBox || (fun(editor.Documents.FlushModifiedAutoSavesForShutdown)().Return(anything: true)
                && SessionFile.TrySave(SessionFile.CaptureCurrent(editor.Documents))), RhinoReason.Unwritable, SessionFile.Path)).OnMainThread;

        public IO<Seq<(SessionEntry Entry, Fin<Document> Document)>> RestoreSession(Opening? opening = null)
            => Entries(static entry => Settings.ReinstateSession.Value && entry.ParentEntryIndex < 0 && (File.Exists(entry.OriginalPath) || (entry.WasModified && File.Exists(entry.AutoSavePath))))
                .Bind(entries => entries.MapM(entry => Document.Open(entry, (opening ?? new Opening()) with { Bag = Some(editor.Documents) })
                    .Try().runFin.As().Map(document => (Entry: entry, Document: document)))).OnMainThread;
    }

    private static IO<Seq<SessionEntry>> Entries(Func<SessionEntry, bool> wanted)
        => IO.lift(() => Optional(SessionFile.TryLoad()).ToSeq().Bind(static record => toSeq(record.Entries)).Filter(wanted).Strict());

    // --- [HOST_INTERNALS]

    private static Fin<T> Private<T>(string member, Func<T> call)
        => Try.lift(call).Run().MapFail(error => error.HasException<MissingMemberException>() || error.HasException<TypeLoadException>()
            ? Fault.Of(RhinoReason.Unsupported, $"{member} of Grasshopper {typeof(DocumentIO).Assembly.GetName().Version}", inner: error) : error);
}
