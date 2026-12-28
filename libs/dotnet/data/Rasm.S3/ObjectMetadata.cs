using System.Globalization;
using System.Net.Http.Headers;
using Amazon.S3.Model;
using Rasm.Storage.Digests;
using Rasm.Storage.Files;

namespace Rasm.S3;

// --- [TYPES] ---------------------------------------------------------------------------

internal sealed record ObjectMetadata(BlobMeta Blob, HashMap<DigestKind, ContentDigest> Digests, Option<string> Version, Option<string> Provenance) {
    private const string MetadataPrefix = "x-amz-meta-";
    private const string DigestPrefix = "digest-";
    internal const string ProvenanceField = "publication-entry";

    internal bool Holds(FileReceipt receipt) => Blob.ByteCount == receipt.ByteCount && Digests.Find(receipt.Digest.Kind) == Some(receipt.Digest);

    private static string Field(string name) => name.StartsWith(MetadataPrefix, StringComparison.OrdinalIgnoreCase) ? name[MetadataPrefix.Length..] : name;

    internal static string Name(DigestKind kind) => DigestPrefix + kind.Key;

    internal static Fin<BlobHeaders> Validated(BlobHeaders headers) {
        Seq<(string Name, string Field, string Value)> fields = toSeq(headers.Metadata.Pairs)
            .Map(static pair => (Name: pair.Key, Field: Field(pair.Key), pair.Value))
            .Strict();
        return Fault.Unless(
                (headers.ContentType.ToSeq() + headers.ContentEncoding.ToSeq() + fields.Map(static item => item.Value))
                    .ForAll(static text => !text.AsSpan().ContainsAnyExceptInRange(' ', '~'))
                    && fields.ForAll(static item => NameValueHeaderValue.TryParse(item.Name, out NameValueHeaderValue? token)
                        && token.Value is null && string.Equals(token.Name, item.Name, StringComparison.Ordinal)
                        && item.Field.Length > 0 && !item.Field.StartsWith(MetadataPrefix, StringComparison.OrdinalIgnoreCase)
                        && !item.Field.StartsWith(DigestPrefix, StringComparison.OrdinalIgnoreCase)
                        && !string.Equals(item.Field, ProvenanceField, StringComparison.OrdinalIgnoreCase))
                    && fields.Map(static item => item.Field).ToFrozenSet(StringComparer.OrdinalIgnoreCase).Count == fields.Count,
                StorageReason.Invalid,
                headers)
            .Map(_ => headers with { Metadata = toMap(fields.Map(static item => (item.Field, item.Value))) });
    }

    internal static Fin<Revision> Tag(string key, string? etag) => Optional(etag).ToFin(Fault.Of(StorageReason.Unreadable, (Key: key, Missing: nameof(Revision)))).Bind(Revision.From);

    internal static Fin<BlobMeta> Listed(string key, string? etag, DateTime? modified, long? byteCount)
        => (Tag(key, etag),
                Optional(modified).ToFin(Fault.Of(StorageReason.Unreadable, (Key: key, Missing: nameof(BlobMeta.UpdatedAt)))),
                Optional(byteCount).Filter(static count => count >= 0).ToFin(Fault.Of(StorageReason.Unreadable, (Key: key, Missing: nameof(BlobMeta.ByteCount)))))
            .Apply((revision, at, count) => new BlobMeta(key, count, None, revision, at.ToUniversalTime().ToInstant(), new BlobHeaders()))
            .As();

    internal static Fin<ObjectMetadata> From(string key, string? etag, DateTime? modified, long byteCount,
        HeadersCollection headers, MetadataCollection metadata, string? version)
        => (Listed(key, etag, modified, byteCount),
                toSeq(DigestKind.Items)
                    .Choose(kind => Optional(metadata[Name(kind)]).Map(text => (Kind: kind, Text: text)))
                    .Traverse(entry => Stated(key, entry.Kind, entry.Text))
                    .As())
            .Apply((listed, digests) => new ObjectMetadata(
                listed with {
                    Digest = digests.Find(digest => key.EndsWith(digest.Hex, StringComparison.Ordinal)) || digests.Head,
                    Headers = new BlobHeaders(
                        Optional(headers.ContentType),
                        Optional(headers.ContentEncoding),
                        toMap(toSeq(metadata.Keys)
                            .Map(name => (Name: Field(name), Value: metadata[name]))
                            .Filter(static entry => !entry.Name.StartsWith(DigestPrefix, StringComparison.OrdinalIgnoreCase)
                                && !string.Equals(entry.Name, ProvenanceField, StringComparison.OrdinalIgnoreCase)))),
                },
                toHashMap(digests.Map(static digest => (digest.Kind, digest))),
                Optional(version), Optional(metadata[ProvenanceField])))
            .As();

    private static Fin<ContentDigest> Stated(string key, DigestKind kind, string text)
        => ContentDigest.TryParse(text, CultureInfo.InvariantCulture, out ContentDigest? digest) && digest.Kind == kind
            ? digest
            : Fault.Of(StorageReason.Corrupt, (Key: key, Kind: kind, Text: text));
}

internal sealed class ObjectStream(IDisposable response, Stream content, string key, long length, Action? release) : Stream {
    private IDisposable? _response = response;
    private long _remaining = length;

    public override bool CanRead => _response is not null && content.CanRead;

    public override bool CanSeek => false;

    public override bool CanWrite => false;

    public override long Length { get; } = length;

    public override long Position { get => Length - _remaining; set => throw new NotSupportedException(); }

    public override int Read(Span<byte> buffer) {
        try {
            return buffer.IsEmpty ? 0 : Consumed(content.Read(buffer));
        } catch (Exception thrown) when (Bucket.Translate(key, thrown) is { } fault) {
            throw fault;
        }
    }

    public override int Read(byte[] buffer, int offset, int count) => Read(buffer.AsSpan(offset, count));

    public override async ValueTask<int> ReadAsync(Memory<byte> buffer, CancellationToken cancellationToken = default) {
        try {
            return buffer.IsEmpty ? 0 : Consumed(await content.ReadAsync(buffer, cancellationToken).ConfigureAwait(false));
        } catch (Exception thrown) when (Bucket.Translate(key, thrown) is { } fault) {
            throw fault;
        }
    }

    public override Task<int> ReadAsync(byte[] buffer, int offset, int count, CancellationToken cancellationToken) => ReadAsync(buffer.AsMemory(offset, count), cancellationToken).AsTask();

    private int Consumed(int count) {
        _remaining = (count, _remaining) switch {
            (0, not 0) => Fault.Of(StorageReason.Corrupt, (Key: key, Expected: Length, Actual: Position)).Throw<long>(),
            (var read, var remaining) when read > remaining => Fault.Of(StorageReason.Corrupt, (Key: key, Expected: Length, Actual: Position + read)).Throw<long>(),
            (var read, var remaining) => remaining - read,
        };
        return count;
    }

    public override void Flush() => throw new NotSupportedException();

    public override long Seek(long offset, SeekOrigin origin) => throw new NotSupportedException();

    public override void SetLength(long value) => throw new NotSupportedException();

    public override void Write(byte[] buffer, int offset, int count) => throw new NotSupportedException();

    protected override void Dispose(bool disposing) {
        IDisposable? owned = disposing ? Interlocked.Exchange(ref _response, value: null) : null;
        try {
            owned?.Dispose();
        } finally {
            (owned is null ? null : release)?.Invoke();
            base.Dispose(disposing);
        }
    }
}
