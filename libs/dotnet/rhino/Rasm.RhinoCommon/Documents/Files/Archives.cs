using System.Drawing;
using System.Runtime.InteropServices;
using Microsoft.VisualStudio.Threading;
using NodaTime;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Documents.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union ArchiveSource(FilePath, ReadOnlyMemory<byte>);

public sealed record ArchiveHeader(FilePath Path) {
    public IO<int> Version => Read<int>(static path => File3dm.ReadArchiveVersion(path) is > 0 and var version ? version : Fault.Of(RhinoReason.Unreadable, path));
    public IO<Option<string>> Notes => Read<Option<string>>(static path => Conversions.Present(File3dm.ReadNotes(path)));

    public IO<(string Name, string Url, string Details)> Application
        => Read<(string Name, string Url, string Details)>(static path => {
            File3dm.ReadApplicationData(path, out string name, out string url, out string details);
            return (name, url, details);
        });

    public IO<(string CreatedBy, string EditedBy, int Revision, LocalDateTime Created, LocalDateTime Edited)> Revisions
        => Read<(string CreatedBy, string EditedBy, int Revision, LocalDateTime Created, LocalDateTime Edited)>(static path =>
            File3dm.ReadRevisionHistory(path, out string createdBy, out string editedBy, out int revision, out DateTime created, out DateTime edited)
                ? (createdBy, editedBy, revision, LocalDateTime.FromDateTime(created), LocalDateTime.FromDateTime(edited))
                : Fault.Of(RhinoReason.Declined, path));

    public IO<Option<EarthAnchor>> EarthAnchor
        => use(Read(static path => Optional(File3dm.ReadEarthAnchorPoint(path)).ToFin(Fault.Of(RhinoReason.Unreadable, path))))
            .Bind(static anchor => IO.lift(() => Units.EarthAnchor.Of(anchor))).Bracket();

    public IO<Seq<File3dmPlugInDetails>> LoadedPlugIns => Settings(static settings => IO.lift(() => Conversions.Rows(settings.LoadedPlugIns())));

    public IO<T> PageViews<T>(Func<Seq<ViewInfo>, IO<T>> read) => Rows(File3dm.ReadPageViews, read);
    public IO<T> DimensionStyles<T>(Func<Seq<DimensionStyle>, IO<T>> read) => Rows(File3dm.ReadDimensionStyles, read);

    public IO<T> Preview<T>(Func<Option<Bitmap>, IO<T>> read)
        => Scopes.Acquired(Read<Option<Bitmap>>(static path => Optional(File3dm.ReadPreviewImage(path)))).Bind(read).Bracket();

    public IO<T> Settings<T>(Func<File3dmSettings, IO<T>> read)
        => Read(static path => Optional(File3dm.ReadSettings(path)).ToFin(Fault.Of(RhinoReason.Unreadable, path)))
            .Using(model => read(model.Settings), static model => IO.lift(model.Dispose));

    private IO<T> Rows<TRow, T>(Func<string, TRow[]?> load, Func<Seq<TRow>, IO<T>> read) where TRow : class, IDisposable
        => Scopes.Acquired(Read(path => Optional(load(path)).ToFin(Fault.Of(RhinoReason.Unreadable, path)).Map(static rows => Conversions.Rows(rows)))).Bind(read).Bracket();

    private IO<T> Read<T>(Func<string, Fin<T>> read) => Path.Existing.Bind(path => IO.lift(() => read(path))).OffMainThread;
}

public sealed record ArchiveAddress(FilePath Path, bool ReadOnly = false) : StoreAddress {
    protected override IO<StoreInterpreter> Connect(IO<Instant> now)
        => FilePublication.Identity(Path, follow: true).OffMainThread.Bind(existing => Scopes.Transfer(
            ReadOnly ? Archives.Opened(Path, Some((File3dm.TableTypeFilter.UserTable, File3dm.ObjectTypeFilter.None)))
                : existing.IsSome ? Archives.Opened(Path) : IO.lift(static () => new File3dm()),
            model => IO.pure<StoreInterpreter>(new ArchiveInterpreter(now, this, model, existing.IsSome ? FileWriteMode.Overwrite : FileWriteMode.CreateNew))));
}

file sealed class ArchiveInterpreter(IO<Instant> now, ArchiveAddress address, File3dm model, FileWriteMode mode) : UserTextInterpreter(now, model, None) {
    private readonly AsyncSemaphore _access = new(1);
    private readonly File3dm _model = model;
    private bool _changed;

    protected override StoreCapabilities Capabilities => address.ReadOnly ? base.Capabilities & ~StoreCapabilities.DeleteDocument : base.Capabilities;

    // --- [ACCESS]

    protected override IO<T> Access<T>(IO<T> work)
        => IO.liftAsync(scope => _access.EnterAsync(scope.Token)).Using(_ => work, static held => IO.lift(held.Dispose));

    protected override IO<bool> Written(Option<KeyName> place, string key, Option<string> value)
        => address.ReadOnly
            ? IO.fail<bool>(Fault.Of(StorageReason.Unsupported, (address.Path, place, key)))
            : base.Written(place, key, value).Map(written => {
                _changed |= written;
                return written;
            });

    // --- [CLEANUP]

    public override async ValueTask DisposeAsync() {
        await Access(when(IO.lift(() => _changed), Archives.Write(_model, address.Path, mode: mode)).As().Ensuring(IO.lift(_model.Dispose)))
            .Ensuring(IO.lift(_access.Dispose)).Ensuring(IO.liftVAsync(() => base.DisposeAsync().ToUnit())).RunAsync().ConfigureAwait(false);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Archives {

    // --- [SCOPES]

    public static IO<T> Use<T>(
        ArchiveSource source, Func<File3dm, IO<T>> body, Option<(File3dm.TableTypeFilter Tables, File3dm.ObjectTypeFilter Objects)> filter = default)
        => Opened(source, filter).Using(body, static model => IO.lift(model.Dispose));

    public static IO<T> Edit<T>(FilePath path, Func<File3dm, IO<T>> edit, Option<File3dmWriteOptions> options = default)
        => Use(path, model => edit(model).Bind(value => Write(model, path, options).Map(_ => value)));

    internal static IO<File3dm> Opened(ArchiveSource source, Option<(File3dm.TableTypeFilter Tables, File3dm.ObjectTypeFilter Objects)> filter = default)
        => (source switch {
            FilePath path => path.Existing.Bind(_ => IO.lift(() => {
                (File3dm.TableTypeFilter tables, File3dm.ObjectTypeFilter objects) = filter.IfNone((File3dm.TableTypeFilter.None, File3dm.ObjectTypeFilter.None));
                return Optional(File3dm.ReadWithLog(path, tables, objects, out string log)).Match<Fin<File3dm>>(
                    Some: static model => model,
                    None: () => IsNewer(path) ? Fault.Of(RhinoReason.Newer, path) : Fault.Of(RhinoReason.Unreadable, path,
                        inner: Error.New(Conversions.Present(log).IfNone(() => File3dm.ReadArchiveVersion(path) > 0 ? "The archive is damaged or cut short" : "The file holds no archive of Rhino"))));
            })),
            ReadOnlyMemory<byte> bytes => IO.lift(() => Fault.Unless(filter.IsNone, RhinoReason.Unsupported, filter).Bind(_ => Optional(File3dm.FromByteArray(
                    MemoryMarshal.TryGetArray(bytes, out ArraySegment<byte> segment) && segment.Array is { } array && array.Length == bytes.Length ? array : bytes.ToArray()))
                .ToFin(Fault.Of(RhinoReason.Unreadable, bytes.Length)))),
        }).OffMainThread;

    // --- [WRITES]

    public static IO<Unit> Write(File3dm model, FilePath path, Option<File3dmWriteOptions> options = default, FileWriteMode mode = FileWriteMode.Overwrite)
        => FilePublication.Together([(path, Writer(model, options, path))], mode);

    internal static BlobSource.PathWriter Writer(File3dm model, Option<File3dmWriteOptions> options = default, Option<FilePath> destination = default)
        => new(staged => IO.lift(() => model.WriteWithLog(staged, options.ValueUnsafe(), out string log)
            ? Fin.Succ(unit)
            : Fault.Of(RhinoReason.Unwritable, destination.IfNone(staged), inner: Error.New(log))).OffMainThread, ModelFormat.Extension) { Output = PathOutput.RelativeToFolder };

    public static IO<ReadOnlyMemory<byte>> Bytes(File3dm model, Option<File3dmWriteOptions> options = default)
        => IO.lift(() => Optional(model.ToByteArray(options.ValueUnsafe()))
            .Map(static bytes => (ReadOnlyMemory<byte>)bytes)
            .ToFin(Fault.Of(RhinoReason.Unwritable, typeof(File3dm))));

    public static IO<Unit> Embed(File3dm model, params Seq<FilePath> files)
        => files.MapM(static file => file.Existing)
            .Bind(present => IO.lift(() => Calls.Each(present, (file, index) => Fault.Unless(model.EmbeddedFiles.Add(file), RhinoReason.Declined, file, index)).Map(static _ => unit)))
            .OffMainThread;

    public static IO<Seq<FilePath>> Extract(File3dm model, FolderPath folder, FileWriteMode mode = FileWriteMode.Overwrite)
        => IO.lift(() => Conversions.Rows(model.EmbeddedFiles)).Using(files =>
            from candidates in IO.lift(files.Traverse(file => NamePart.From(Path.GetFileName(file.Filename.Replace('\\', Path.DirectorySeparatorChar)))
                .Bind(part => folder.File([part]))
                .Map<(FilePath Target, BlobSource Source)>(path => (path, new BlobSource.PathWriter(staged =>
                    IO.lift(() => Fault.Unless(file.SaveToFile(staged), RhinoReason.Unwritable, path)).OffMainThread)))).As())
            from rows in IO.lift(Conversions.Unique(candidates, static row => row.Target.To(), StringComparer.OrdinalIgnoreCase))
            from saved in FilePublication.Together(rows, mode)
            select rows.Map(static row => row.Target).Strict(), static files => IO.lift(() => Calls.Disposed(files)));

    // --- [READS]

    public static IO<Seq<(Guid Id, Option<string> Log)>> Invalid(File3dm model)
        => IO.lift(() => Conversions.Rows(model.Objects).Choose(static item => item.Geometry switch {
            null => Some((item.Id, Log: Option<string>.None)),
            var geometry => geometry.IsValidWithLog(out string log) ? None : Some((item.Id, Log: Some(log))),
        }).Strict());

    public static IO<Transform> Scaling(File3dm model, RhinoDoc doc)
        => IO.lift(() => doc.ModelUnits)
            .OnMainThread
            .Bind(to => IO.lift(() => {
                LengthUnit from = model.Settings.ModelUnits;
                return Conversions.Present(LengthUnit.Scale(in from, in to))
                    .Filter(static scale => scale > 0d)
                    .ToFin(Fault.Of(RhinoReason.Missing, (From: from, To: to)))
                    .Map(static scale => Transform.Scale(Point3d.Origin, scale));
            }));

    internal static bool IsNewer(FilePath path) => File3dm.ReadArchiveVersion(path) / 10 > RhinoApp.ExeVersion;
}
