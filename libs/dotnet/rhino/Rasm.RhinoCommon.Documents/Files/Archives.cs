using System.Drawing;
using System.Runtime.InteropServices;
using System.Text.Json;
using NodaTime;
using Rasm.Data;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Documents.Units;
using Rasm.Traversals;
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
            Located { Path: var path, Filter: var filter } => path.Existing
                .Bind(_ => IO.lift(() => filter.Match<(File3dm? Model, string Log)>(
                    Some: held => (File3dm.ReadWithLog(path, held.Tables, held.Objects, out string log), log),
                    None: () => (File3dm.ReadWithLog(path, out string log), log))))
                .Bind(read => IO.lift(Optional(read.Model)
                    .Map(model => new ArchiveRead(model, Conversions.Present(read.Log)))
                    .ToFin(Fault.Of(RhinoReason.Unreadable, path, inner: Error.New(read.Log))))),
            Buffered { Bytes: var bytes } => IO.lift(() => Optional(File3dm.FromByteArray(
                    MemoryMarshal.TryGetArray(bytes, out ArraySegment<byte> segment) && segment.Array is { } array && array.Length == bytes.Length ? array : bytes.ToArray()))
                .Map(static model => new ArchiveRead(model, None))
                .ToFin(Fault.Of(RhinoReason.Unreadable, bytes.Length))),
            Blank => IO.lift(static () => new ArchiveRead(new File3dm(), None)),
        };
}

public sealed record ArchiveRead(File3dm Model, Option<string> Log);

public sealed record ArchiveHeader(FilePath Path) {
    public IO<int> Version
        => Read<int>(static path => File3dm.ReadArchiveVersion(path) is > 0 and var version ? version : Fault.Of(RhinoReason.Unreadable, path));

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
        => Path.Existing
            .Bind(static path => use(IO.lift(() => Optional(File3dm.ReadEarthAnchorPoint(path)).ToFin(Fault.Of(RhinoReason.Unreadable, path)))))
            .Bind(static anchor => IO.lift(anchor.Placed.Traverse(Units.EarthAnchor.Of).As()))
            .Bracket();

    public IO<Seq<ViewInfo>> PageViews => Read<Seq<ViewInfo>>(static path => Conversions.Rows(File3dm.ReadPageViews(path)));

    public IO<Seq<DimensionStyle>> DimensionStyles => Read<Seq<DimensionStyle>>(static path => Conversions.Rows(File3dm.ReadDimensionStyles(path)));

    public IO<Option<Bitmap>> Preview => Read<Option<Bitmap>>(static path => Optional(File3dm.ReadPreviewImage(path)));

    public IO<T> Settings<T>(Func<File3dmSettings, IO<T>> read)
        => Path.Existing
            .Bind(static path => use(IO.lift(() => Optional(File3dm.ReadSettings(path)).ToFin(Fault.Of(RhinoReason.Unreadable, path)))))
            .Bind(model => read(model.Settings))
            .Bracket();

    private IO<T> Read<T>(Func<string, Fin<T>> read) => Path.Existing.Bind(path => IO.lift(() => read(path)));
}

public sealed record ObjectFinding(Guid Id, Option<string> Log);

public sealed record ArchiveAddress(FilePath Path) : StoreAddress {
    protected override IO<StoreInterpreter> Connect(IO<Instant> now)
        => IO.lift(() => File.Exists(Path) ? new ArchiveSource.Located(Path) : (ArchiveSource)new ArchiveSource.Blank())
            .Bind(static source => source.Opened)
            .Map(StoreInterpreter (read) => new ArchiveInterpreter(now, Path, read.Model));
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class ArchiveInterpreter : UserTextInterpreter {
    private readonly Atom<bool> _changed = Atom(value: false);
    private readonly FilePath _path;
    private readonly File3dm _model;

    internal ArchiveInterpreter(IO<Instant> now, FilePath path, File3dm model) : base(now, model, None) => (_path, _model) = (path, model);

    // --- [DOCUMENTS]

    protected override Fin<IO<IO<Option<Stored<EncodedBytes>>>>> GetDocument(string collection, string key)
        => KeyName.Validated(collection).Map(section => IO.lift(() => Conversions.Present(_model.Strings.GetValue(section, key))
            .Traverse(text => Opened(key, text)).As()).Map(static found => IO.pure(found)));

    protected override Fin<IO<IO<Revision>>> PutDocument(string collection, string key, EncodedBytes content, Option<int> version, Option<Precondition> when)
        => from supported in Fault.Unless(when.IsNone && content.Kind == CodecKind.Json, DataReason.Unsupported, (_path, collection, key, when, content.Kind))
           from section in KeyName.Validated(collection)
           from payload in Try.lift(() => JsonElement.Parse(content.Bytes.Span)).Run()
               .MapFail(error => Fault.Of(DataReason.Unreadable, (_path, collection, key), inner: error))
           let revision = new EncodedBytes(CodecKind.Json, JsonSerializer.SerializeToUtf8Bytes(payload)).Digest
           select (from time in Now
                  let at = time.ToUnixTimeTicks()
                  let envelope = version.Match(
                      Some: schema => JsonSerializer.Serialize(new { schema, at, content = payload }),
                      None: () => JsonSerializer.Serialize(new { at, content = payload }))
                  from saved in Written(Some(section), key, Some(envelope))
                  select IO.pure(revision));

    protected override Fin<IO<IO<bool>>> DeleteDocument(string collection, string key, Option<Precondition> when) => RemoveValue(collection, key, when);

    protected override Fin<IO<IO<Seq<Stored<Unit>>>>> ListDocuments(string collection, Page page)
        => KeyName.Validated(collection).Map(section => UserText.Read(_model, Some(section))
            .Bind(held => IO.lift(page
                .Over(held.AsEnumerable<(string Key, string Value)>(), static row => row.Key)
                .Traverse(row => Opened(row.Key, row.Value).Map(static stored => stored.Metadata))
                .As()))
            .Map(static rows => IO.pure(rows)));

    // --- [LIFECYCLE]

    protected override StoreCapabilities Capabilities => StoreCapabilities.Documents | StoreCapabilities.DeleteDocument | StoreCapabilities.Values;

    public override async ValueTask DisposeAsync() {
        await when(_changed.Value, Archives.Write(_model, _path)).As().Ensuring(IO.lift(_model.Dispose)).RunAsync().ConfigureAwait(false);
        await base.DisposeAsync().ConfigureAwait(false);
    }

    protected override IO<bool> Written(Option<KeyName> place, string key, Option<string> value)
        => base.Written(place, key, value).Bind(changed => changed ? _changed.SwapIO(static _ => true) : IO.pure(value: false));

    private Fin<Stored<EncodedBytes>> Opened(string key, string text)
        => Try.lift(() => {
            JsonElement envelope = JsonElement.Parse(text);
            EncodedBytes content = new(CodecKind.Json, JsonSerializer.SerializeToUtf8Bytes(envelope.GetProperty("content")));
            return content.Stored(key, Instant.FromUnixTimeTicks(envelope.GetProperty("at").GetInt64()),
                envelope.TryGetProperty("schema", out JsonElement schema) ? Some(schema.GetInt32()) : None);
        }).Run().MapFail(error => Fault.Of(DataReason.Unreadable, (_path, key), inner: error));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Archives {

    // --- [SCOPES]

    public static IO<T> Use<T>(ArchiveSource source, Func<ArchiveRead, IO<T>> body) => use(source.Opened, static read => IO.lift(read.Model.Dispose)).Bind(body).Bracket();

    public static IO<T> Edit<T>(FilePath path, Func<File3dm, IO<T>> edit, Option<File3dmWriteOptions> options = default)
        => Use(path, read => edit(read.Model).Bind(value => Write(read.Model, path, options).Map(_ => value)));

    // --- [WRITES]

    public static IO<Unit> Write(File3dm model, FilePath path, Option<File3dmWriteOptions> options = default)
        => from folder in IO.lift(() => Directory.CreateDirectory(path.Folder))
           let staged = path.Folder[NamePart.Create(Guid.NewGuid().ToString("N")), ModelFormat.Extension]
           from published in IO.lift(() => model.WriteWithLog(staged, options.ValueUnsafe(), out string log)
                   ? Fin.Succ(unit)
                   : Fault.Of(RhinoReason.Unwritable, path, inner: Error.New(log)))
               .Bind(_ => use(() => File.OpenHandle(staged, FileMode.Open, FileAccess.Write)).Bind(handle => IO.lift(() => RandomAccess.FlushToDisk(handle))).Bracket())
               .Bind(_ => FilePublication.Publish(staged, path))
               .Ensuring(IO.lift(() => File.Delete(staged)))
           select published;

    public static IO<ReadOnlyMemory<byte>> Bytes(File3dm model, Option<File3dmWriteOptions> options = default)
        => IO.lift(() => Optional(options.Match<byte[]>(Some: model.ToByteArray, None: model.ToByteArray))
            .Map(static bytes => (ReadOnlyMemory<byte>)bytes)
            .ToFin(Fault.Of(RhinoReason.Unwritable, typeof(File3dm))));

    public static IO<Unit> Embed(File3dm model, FilePath path) => path.Existing.Bind(_ => Products.Accepted(() => model.EmbeddedFiles.Add(path)));

    public static IO<Seq<FilePath>> Extract(File3dm model, FolderPath folder)
        => from candidates in IO.lift(() => Conversions.Rows(model.EmbeddedFiles)
               .Traverse(file => NamePart.From(Path.GetFileName(file.Filename.Replace('\\', Path.DirectorySeparatorChar)))
                   .Bind(part => FilePath.From(Path.Join(folder.To(), part.To())))
                   .Map(path => (File: file, Path: path)))
               .As())
           from rows in IO.lift(Conversions.Unique(candidates, static row => row.Path.To(), StringComparer.OrdinalIgnoreCase))
           from directory in unless(rows.IsEmpty, IO.lift(() => ignore(Directory.CreateDirectory(folder)))).As()
           from saved in IO.lift(() => Products.Each(rows, static (row, index) => Fault.Unless(row.File.SaveToFile(row.Path), RhinoReason.Unwritable, row.Path, index)))
           select rows.Map(static row => row.Path);

    // --- [READS]

    public static IO<Seq<ObjectFinding>> Verify(File3dm model)
        => IO.lift(() => Conversions.Rows(model.Objects).Choose(static item => item.Geometry switch {
            null => Some(new ObjectFinding(item.Id, None)),
            var geometry => geometry.IsValidWithLog(out string log) ? None : Some(new ObjectFinding(item.Id, Some(log))),
        }).Strict());

    public static IO<Transform> Scaling(File3dm model, RhinoDoc doc)
        => IO.lift(() => (From: model.Settings.ModelUnits, To: doc.ModelUnits))
            .OnMainThread
            .Bind(units => IO.lift(Conversions.Present(LengthUnit.Scale(units.From, units.To))
                .Filter(static scale => scale > 0d)
                .ToFin(Fault.Of(RhinoReason.Missing, units))
                .Map(static scale => Transform.Scale(Point3d.Origin, scale))));
}
