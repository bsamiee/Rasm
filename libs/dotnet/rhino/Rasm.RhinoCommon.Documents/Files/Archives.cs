using System.Buffers;
using System.Drawing;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using Microsoft.VisualStudio.Threading;
using NodaTime;
using Rasm.Storage.Files;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Traversals;
using Rasm.Storage.Documents;
using Rasm.Storage.Serialization;
using Rhino;
using Rhino.DocObjects;
using Rhino.FileIO;

namespace Rasm.RhinoCommon.Documents.Files;

// --- [MODELS] --------------------------------------------------------------------------

public closed record ArchiveSource {
    public sealed record Located(FilePath Path) : ArchiveSource {
        public Option<(File3dm.TableTypeFilter Tables, File3dm.ObjectTypeFilter Objects)> Filter { get; init; }
    }

    public sealed record Buffered(ReadOnlyMemory<byte> Bytes) : ArchiveSource;

    public sealed record Blank : ArchiveSource;

    public static implicit operator ArchiveSource(FilePath path) => new Located(path);

    internal IO<ArchiveRead> Opened
        => this switch {
            Located { Path: var path, Filter: var filter } => Archives.OffThread(path.Existing
                .Bind(_ => IO.lift(() => filter.Match<(File3dm? Model, string Log)>(
                    Some: held => (File3dm.ReadWithLog(path, held.Tables, held.Objects, out string log), log),
                    None: () => (File3dm.ReadWithLog(path, out string log), log))))
                .Bind(read => IO.lift(Optional(read.Model)
                    .Map(model => new ArchiveRead(model, Conversions.Present(read.Log)))
                    .ToFin(Fault.Of(RhinoReason.Unreadable, path, inner: Error.New(read.Log)))))),
            Buffered { Bytes: var bytes } => Archives.OffThread(IO.lift(() => Optional(File3dm.FromByteArray(
                    MemoryMarshal.TryGetArray(bytes, out ArraySegment<byte> segment) && segment.Array is { } array && array.Length == bytes.Length ? array : bytes.ToArray()))
                .Map(static model => new ArchiveRead(model, None))
                .ToFin(Fault.Of(RhinoReason.Unreadable, bytes.Length)))),
            Blank => IO.lift(static () => new ArchiveRead(new File3dm(), None)),
        };
}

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

public sealed record ObjectFinding(Guid Id, Option<string> Log);

public sealed record ArchiveAddress(FilePath Path) : StoreAddress {
    protected override IO<StoreInterpreter> Connect(IO<Instant> now)
        => (Archives.OffThread(IO.lift(() => File.GetAttributes(Path))).Map<ArchiveSource>(_ => new ArchiveSource.Located(Path))
                | @catch(static error => error.HasException<FileNotFoundException>() || error.HasException<DirectoryNotFoundException>(),
                    static _ => IO.pure<ArchiveSource>(new ArchiveSource.Blank())))
            .Bind(static source => source.Opened)
            .Map(StoreInterpreter (read) => new ArchiveInterpreter(now, Path, read.Model, readOnly: false));
}

public sealed record ArchiveStringsAddress(FilePath Path) : StoreAddress {
    protected override IO<StoreInterpreter> Connect(IO<Instant> now)
        => new ArchiveSource.Located(Path) { Filter = Some((Tables: File3dm.TableTypeFilter.UserTable, Objects: File3dm.ObjectTypeFilter.None)) }.Opened
            .Map(StoreInterpreter (read) => new ArchiveInterpreter(now, Path, read.Model, readOnly: true));
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class ArchiveInterpreter : UserTextInterpreter {
    private readonly AsyncSemaphore _access = new(1);
    private bool _changed;
    private readonly FilePath _path;
    private readonly File3dm _model;
    private readonly bool _readOnly;

    internal ArchiveInterpreter(IO<Instant> now, FilePath path, File3dm model, bool readOnly) : base(now, model, None) => (_path, _model, _readOnly) = (path, model, readOnly);

    // --- [DOCUMENTS]

    protected override Fin<Execution<Option<Stored<EncodedBytes>>>> GetDocument(string collection, string key)
        => KeyName.Validated(collection).Map(section => Execution.Direct(Access(UserText.Get(_model, key, Some(section)))
            .Bind(found => IO.lift(() => found.Traverse(text => Opened(key, text)).As()))));

    protected override Fin<Execution<Revision>> PutDocument(string collection, string key, EncodedBytes content, Option<int> version, Option<Precondition> when)
        => from supported in Fault.Unless(!_readOnly && when.IsNone && content.Kind == CodecKind.Json, StorageReason.Unsupported, (_path, collection, key, when, content.Kind))
           from section in KeyName.Validated(collection)
           from qualified in Fault.Unless(KeyName.Qualified(key), RhinoReason.Unqualified, key)
           from payload in JsonPayload(content.Bytes, key)
           select Execution.Direct(
               from time in Now
               let envelope = Envelope(time.ToUnixTimeTicks(), version, payload.Bytes.Span)
               from saved in Access(Written(Some(section), key, Some(envelope)))
               select payload.Digest);

    protected override Fin<Execution<bool>> DeleteDocument(string collection, string key, Option<Precondition> when)
        => RemoveValue(collection, key, when);

    protected override Fin<Execution<Seq<Stored<Unit>>>> ListDocuments(string collection, Page page)
        => ListDocumentValues(collection, page).Map(static plan => plan.Map(static rows => rows.Map(static row => row.Metadata).Strict()));

    protected override Fin<Execution<Seq<Stored<EncodedBytes>>>> ListDocumentValues(string collection, Page page)
        => KeyName.Validated(collection).Map(section => Execution.Direct(Access(UserText.Read(_model, Some(section)))
            .Bind(held => IO.lift(() => page.Over(held.AsEnumerable<(string Key, string Value)>(), static row => row.Key)
                .Traverse(row => Opened(row.Key, row.Value)).As()))));

    // --- [VALUES]

    protected override Fin<Execution<Revision>> SetValue(string keyspace, string key, EncodedBytes value, Option<Precondition> when, Option<NodaTime.Duration> expiry)
        => _readOnly ? Fault.Of(StorageReason.Unsupported, (_path, keyspace, key)) : base.SetValue(keyspace, key, value, when, expiry);

    protected override Fin<Execution<bool>> RemoveValue(string keyspace, string key, Option<Precondition> when)
        => _readOnly ? Fault.Of(StorageReason.Unsupported, (_path, keyspace, key)) : base.RemoveValue(keyspace, key, when);

    // --- [LIFECYCLE]

    protected override StoreCapabilities Capabilities
        => _readOnly ? StoreCapabilities.Documents | StoreCapabilities.Values : StoreCapabilities.Documents | StoreCapabilities.DeleteDocument | StoreCapabilities.Values;

    public override async ValueTask DisposeAsync() {
        await Access(IO.lift(() => _changed).Bind(changed => when(changed, Archives.Write(_model, _path)).As())
            .Ensuring(IO.lift(_model.Dispose))).Ensuring(IO.lift(_access.Dispose)).RunAsync().ConfigureAwait(false);
        await base.DisposeAsync().ConfigureAwait(false);
    }

    protected override IO<T> Access<T>(IO<T> work)
        => Scopes.Acquired(IO.liftAsync(scope => _access.EnterAsync(scope.Token))).Bind(_ => work).Bracket();

    protected override IO<bool> Written(Option<KeyName> place, string key, Option<string> value)
        => IO.lift(() => place.Exists(section => {
            Option<string> before = Conversions.Present(_model.Strings.GetValue(section, key));
            return before != value && value.Match(
                Some: text => ignore(_model.Strings.SetString(section, key, text)),
                None: () => {
                    _model.Strings.Delete(section, key);
                    return unit;
                }).Return(_changed = true);
        }));

    private Fin<EncodedBytes> JsonPayload(ReadOnlyMemory<byte> bytes, string key)
        => Try.lift(() => {
            using JsonDocument parsed = JsonDocument.Parse(bytes);
            return new EncodedBytes(CodecKind.Json, Encoding.UTF8.GetBytes(parsed.RootElement.GetRawText()));
        }).Run().MapFail(error => Fault.Of(StorageReason.Unreadable, (_path, key), inner: error));

    private static string Envelope(long at, Option<int> version, ReadOnlySpan<byte> payload) {
        ArrayBufferWriter<byte> buffer = new();
        using (Utf8JsonWriter writer = new(buffer)) {
            writer.WriteStartObject();
            _ = version.Iter(schema => writer.WriteNumber("schema", schema));
            writer.WriteNumber("at", at);
            writer.WritePropertyName("content");
            writer.WriteRawValue(payload, skipInputValidation: true);
            writer.WriteEndObject();
        }

        return Encoding.UTF8.GetString(buffer.WrittenSpan);
    }

    private Fin<Stored<EncodedBytes>> Opened(string key, string text)
        => Try.lift(() => {
            using JsonDocument envelope = JsonDocument.Parse(text);
            JsonElement root = envelope.RootElement;
            EncodedBytes content = new(CodecKind.Json, Encoding.UTF8.GetBytes(root.GetProperty("content").GetRawText()));
            return content.Stored(key, Instant.FromUnixTimeTicks(root.GetProperty("at").GetInt64()),
                root.TryGetProperty("schema", out JsonElement schema) ? Some(schema.GetInt32()) : None);
        }).Run().MapFail(error => Fault.Of(StorageReason.Unreadable, (_path, key), inner: error));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Archives {

    // --- [SCHEDULING]

    internal static IO<T> OffThread<T>(IO<T> work) => IO.liftAsync(env => Task.Run(() => work.RunAsync(env).AsTask(), env.Token));

    // --- [SCOPES]

    public static IO<T> Use<T>(ArchiveSource source, Func<ArchiveRead, IO<T>> body) => use(source.Opened, static read => IO.lift(read.Model.Dispose)).Bind(body).Bracket();

    public static IO<T> Edit<T>(FilePath path, Func<File3dm, IO<T>> edit, Option<File3dmWriteOptions> options = default)
        => Use(path, read => edit(read.Model).Bind(value => Write(read.Model, path, options).Map(_ => value)));

    // --- [WRITES]

    public static IO<Unit> Write(File3dm model, FilePath path, Option<File3dmWriteOptions> options = default)
        => FilePublication.WritePath(path, staged => OffThread(IO.lift(() =>
            model.WriteWithLog(staged, options.ValueUnsafe(), out string log)
                ? Fin.Succ(unit)
                : Fault.Of(RhinoReason.Unwritable, path, inner: Error.New(log)))), suffix: Some(ModelFormat.Extension));

    public static IO<ReadOnlyMemory<byte>> Bytes(File3dm model, Option<File3dmWriteOptions> options = default)
        => IO.lift(() => Optional(model.ToByteArray(options.ValueUnsafe()))
            .Map(static bytes => (ReadOnlyMemory<byte>)bytes)
            .ToFin(Fault.Of(RhinoReason.Unwritable, typeof(File3dm))));

    public static IO<Unit> Embed(File3dm model, FilePath path) => OffThread(path.Existing.Bind(_ => Calls.Accepted(() => model.EmbeddedFiles.Add(path))));

    public static IO<Seq<FilePath>> Extract(File3dm model, FolderPath folder)
        => OffThread(
            from candidates in IO.lift(() => Conversions.Rows(model.EmbeddedFiles)
                .Traverse(file => NamePart.From(Path.GetFileName(file.Filename.Replace('\\', Path.DirectorySeparatorChar)))
                    .Bind(part => FilePath.From(Path.Join(folder.To(), part.To())))
                    .Map(path => (File: file, Path: path)))
                .As())
            from rows in IO.lift(Conversions.Unique(candidates, static row => row.Path.To(), StringComparer.OrdinalIgnoreCase))
            from directory in unless(rows.IsEmpty, IO.lift(() => ignore(Directory.CreateDirectory(folder)))).As()
            from saved in IO.lift(() => Calls.Each(rows, static (row, index) => Fault.Unless(row.File.SaveToFile(row.Path), RhinoReason.Unwritable, row.Path, index)))
            select rows.Map(static row => row.Path));

    public static IO<Unit> ModifySourceArchive(
        File3dm model, int index, FileReference sourceArchive, InstanceDefinitionUpdateType updateType, InstanceDefinitionLayerStyle layerStyle)
        => IO.lift(() => (Conversions.Within(index, model.AllInstanceDefinitions.Count), Conversions.Known(updateType), Conversions.Known(layerStyle))
                .Apply(static (_, _, _) => unit).As())
            .Bind(_ => Calls.Accepted(() => model.AllInstanceDefinitions.ModifySourceArchive(index, sourceArchive, updateType, layerStyle)));

    // --- [READS]

    public static IO<Seq<ObjectFinding>> Verify(File3dm model)
        => IO.lift(() => Conversions.Rows(model.Objects).Choose(static item => item.Geometry switch {
            null => Some(new ObjectFinding(item.Id, None)),
            var geometry => geometry.IsValidWithLog(out string log) ? None : Some(new ObjectFinding(item.Id, Some(log))),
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
