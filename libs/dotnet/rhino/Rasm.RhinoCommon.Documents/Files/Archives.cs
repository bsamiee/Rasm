using System.Drawing;
using System.Runtime.InteropServices;
using Microsoft.VisualStudio.Threading;
using NodaTime;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Traversals;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Documents.Files;

// --- [TYPES] ---------------------------------------------------------------------------

public readonly union ArchiveSource(FilePath, ReadOnlyMemory<byte>);

public sealed record ArchiveRead(File3dm Model, Option<string> Log);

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
        => Archives.OffThread(Path.Existing
            .Bind(static path => use(IO.lift(() => Optional(File3dm.ReadEarthAnchorPoint(path)).ToFin(Fault.Of(RhinoReason.Unreadable, path)))))
            .Bind(static anchor => IO.lift(anchor.Placed.Traverse(Units.EarthAnchor.Of).As()))
            .Bracket());

    public IO<T> PageViews<T>(Func<Seq<ViewInfo>, IO<T>> read)
        => Scopes.Acquired(Archives.OffThread(Path.Existing.Bind(static path => IO.lift(() => Conversions.Rows(File3dm.ReadPageViews(path))))))
            .Bind(read)
            .Bracket();

    public IO<T> DimensionStyles<T>(Func<Seq<DimensionStyle>, IO<T>> read)
        => Scopes.Acquired(Archives.OffThread(Path.Existing.Bind(static path => IO.lift(() => Conversions.Rows(File3dm.ReadDimensionStyles(path))))))
            .Bind(read)
            .Bracket();

    public IO<T> Preview<T>(Func<Option<Bitmap>, IO<T>> read)
        => Scopes.Acquired(Archives.OffThread(Path.Existing.Bind(static path => IO.lift(() => Optional(File3dm.ReadPreviewImage(path))))))
            .Bind(read)
            .Bracket();

    public IO<T> Settings<T>(Func<File3dmSettings, IO<T>> read)
        => use(Archives.OffThread(Path.Existing.Bind(static path => IO.lift(() => Optional(File3dm.ReadSettings(path)).ToFin(Fault.Of(RhinoReason.Unreadable, path))))))
            .Bind(model => read(model.Settings))
            .Bracket();

    public IO<Seq<File3dmPlugInDetails>> LoadedPlugIns => Settings(static settings => IO.lift(() => Conversions.Rows(settings.LoadedPlugIns())));

    private IO<T> Read<T>(Func<string, Fin<T>> read) => Archives.OffThread(Path.Existing.Bind(path => IO.lift(() => read(path))));
}

public sealed record ArchiveAddress(FilePath Path, bool ReadOnly = false) : StoreAddress {
    protected override IO<StoreInterpreter> Connect(IO<Instant> now)
        => (ReadOnly
                ? Archives.Opened(Path, Some((Tables: File3dm.TableTypeFilter.UserTable, Objects: File3dm.ObjectTypeFilter.None)))
                : (Archives.OffThread(IO.lift(() => File.GetAttributes(Path))).Map(static _ => true)
                        | @catch(static error => error.HasException<FileNotFoundException>() || error.HasException<DirectoryNotFoundException>(), static _ => IO.pure(value: false)))
                    .Bind(present => present ? Archives.Opened(Path) : IO.lift(static () => new ArchiveRead(new File3dm(), None))))
            .Map(StoreInterpreter (read) => new ArchiveInterpreter(now, Path, read.Model, ReadOnly));
}

internal sealed class ArchiveInterpreter : UserTextInterpreter {
    private readonly AsyncSemaphore _access = new(1);
    private bool _changed;
    private readonly FilePath _path;
    private readonly File3dm _model;
    private readonly bool _readOnly;

    internal ArchiveInterpreter(IO<Instant> now, FilePath path, File3dm model, bool readOnly) : base(now, model, None) => (_path, _model, _readOnly) = (path, model, readOnly);

    protected override StoreCapabilities Capabilities => _readOnly ? base.Capabilities & ~StoreCapabilities.DeleteDocument : base.Capabilities;

    // --- [ACCESS]

    protected override IO<T> Access<T>(IO<T> work)
        => Scopes.Acquired(IO.liftAsync(scope => _access.EnterAsync(scope.Token))).Bind(_ => work).Bracket();

    protected override IO<bool> Written(Option<KeyName> place, string key, Option<string> value)
        => _readOnly
            ? IO.fail<bool>(Fault.Of(StorageReason.Unsupported, (_path, place, key)))
            : base.Written(place, key, value).Map(written => {
                _changed |= written;
                return written;
            });

    // --- [CLEANUP]

    public override async ValueTask DisposeAsync() {
        await Access(IO.lift(() => _changed).Bind(changed => when(changed, Archives.Write(_model, _path)).As())
            .Ensuring(IO.lift(_model.Dispose))).Ensuring(IO.lift(_access.Dispose)).RunAsync().ConfigureAwait(false);
        await base.DisposeAsync().ConfigureAwait(false);
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Archives {

    // --- [SCOPES]

    internal static IO<T> OffThread<T>(IO<T> work) => IO.liftAsync(env => Task.Run(() => work.RunAsync(env).AsTask(), env.Token));

    internal static IO<ArchiveRead> Opened(ArchiveSource source, Option<(File3dm.TableTypeFilter Tables, File3dm.ObjectTypeFilter Objects)> filter = default)
        => OffThread(source switch {
            FilePath path => path.Existing
                .Bind(_ => IO.lift(() => filter.Match<(File3dm? Model, string Log)>(
                    Some: held => (File3dm.ReadWithLog(path, held.Tables, held.Objects, out string log), log),
                    None: () => (File3dm.ReadWithLog(path, out string log), log))))
                .Bind(read => IO.lift(Optional(read.Model)
                    .Map(model => new ArchiveRead(model, Conversions.Present(read.Log)))
                    .ToFin(Fault.Of(RhinoReason.Unreadable, path, inner: Error.New(read.Log))))),
            ReadOnlyMemory<byte> bytes => IO.lift(() => Fault.Unless(filter.IsNone, RhinoReason.Unsupported, filter).Bind(_ => Optional(File3dm.FromByteArray(
                    MemoryMarshal.TryGetArray(bytes, out ArraySegment<byte> segment) && segment.Array is { } array && array.Length == bytes.Length ? array : bytes.ToArray()))
                .Map(static model => new ArchiveRead(model, None))
                .ToFin(Fault.Of(RhinoReason.Unreadable, bytes.Length)))),
        });

    public static IO<T> Use<T>(
        ArchiveSource source, Func<ArchiveRead, IO<T>> body, Option<(File3dm.TableTypeFilter Tables, File3dm.ObjectTypeFilter Objects)> filter = default)
        => use(Opened(source, filter), static read => IO.lift(read.Model.Dispose)).Bind(body).Bracket();

    public static IO<T> Edit<T>(FilePath path, Func<File3dm, IO<T>> edit, Option<File3dmWriteOptions> options = default)
        => Use(path, read => edit(read.Model).Bind(value => Write(read.Model, path, options).Map(_ => value)));

    // --- [WRITES]

    public static IO<Unit> Write(File3dm model, FilePath path, Option<File3dmWriteOptions> options = default, FileWriteMode mode = FileWriteMode.Overwrite)
        => FilePublication.WritePath(path, staged => OffThread(IO.lift(() =>
            model.WriteWithLog(staged, options.ValueUnsafe(), out string log)
                ? Fin.Succ(unit)
                : Fault.Of(RhinoReason.Unwritable, path, inner: Error.New(log)))), mode, suffix: Some(ModelFormat.Extension), output: PathOutput.RelativeToFolder);

    public static IO<ReadOnlyMemory<byte>> Bytes(File3dm model, Option<File3dmWriteOptions> options = default)
        => IO.lift(() => Optional(model.ToByteArray(options.ValueUnsafe()))
            .Map(static bytes => (ReadOnlyMemory<byte>)bytes)
            .ToFin(Fault.Of(RhinoReason.Unwritable, typeof(File3dm))));

    public static IO<Unit> Embed(File3dm model, params Seq<FilePath> files)
        => OffThread(files.MapM(static file => file.Existing)
            .Bind(present => IO.lift(() => Calls.Each(present, (file, index) => Fault.Unless(model.EmbeddedFiles.Add(file), RhinoReason.Declined, file, index)).Map(static _ => unit))));

    public static IO<Seq<FilePath>> Extract(File3dm model, FolderPath folder, FileWriteMode mode = FileWriteMode.Overwrite)
        => from candidates in IO.lift(() => Conversions.Rows(model.EmbeddedFiles)
               .Traverse(file => NamePart.From(Path.GetFileName(file.Filename.Replace('\\', Path.DirectorySeparatorChar)))
                   .Bind(part => FilePath.From(Path.Join(folder.To(), part.To())))
                   .Map(path => (File: file, Path: path)))
               .As())
           from rows in IO.lift(Conversions.Unique(candidates, static row => row.Path.To(), StringComparer.OrdinalIgnoreCase))
           from saved in FilePublication.Together(
               rows.Map<(FilePath Target, BlobSource Source)>(static row => (row.Path, new BlobSource.PathWriter(staged =>
                   OffThread(IO.lift(() => Fault.Unless(row.File.SaveToFile(staged), RhinoReason.Unwritable, row.Path)))))).Strict(),
               mode)
           select rows.Map(static row => row.Path);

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
}
