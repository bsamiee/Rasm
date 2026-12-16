using System.Collections.Generic;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Host;
using Rhino.Collections;
using Xunit;

namespace Rasm.RhinoCommon.Documents.Tests;

// --- [OPERATIONS] ----------------------------------------------------------------------

public sealed class PersistenceArchivesTests {

    private static readonly DictionaryCodec<int> s_codec = new(
        "record", 3,
        static value => {
            ArchivableDictionary encoded = new();
            return encoded.Put("value", value).Map(_ => encoded);
        },
        static held => held.Required<int>("value"));

    private static readonly int[] s_values = [3, 5];

    [Fact]
    public async Task CurrentWriteStampsVersionWithoutDisturbingSibling() {
        using Point geometry = new(Point3d.Origin);
        ArchivableDictionary raw = geometry.UserDictionary;
        Assert.True(raw.Set("sibling", "keep"));
        DictionaryOwner owner = DictionaryOwner.Of(IO.pure(geometry));

        await RhinoHost.RunAsync(owner.Save(s_codec, 47).OnMainThread);

        Assert.True(raw.TryGetString("sibling", out string sibling));
        Assert.Equal("keep", sibling);
        Assert.True(raw.TryGetDictionary("record", out ArchivableDictionary encoded));
        Assert.True(encoded.TryGetInteger("value", out int value));
        Assert.Equal(("record", 3, 47), (encoded.Name, encoded.Version, value));
        Assert.Equal(Some(47), await RhinoHost.RunAsync(owner.Load(s_codec).OnMainThread));
    }

    [Theory]
    [InlineData(2)]
    [InlineData(3)]
    [InlineData(4)]
    public void VersionedCodecDistinguishesPastCurrentAndFuture(int version) {
        ArchivableDictionary held = new() { Version = version, Name = "record" };
        Assert.True(held.Set("value", 83));
        StoredRecord<int> decoded = s_codec.FromDictionary(held).ThrowIfFail();

        Assert.Equal(version switch {
            2 => new StoredRecord<int>.Absent(),
            3 => new StoredRecord<int>.Decoded(83),
            4 => new StoredRecord<int>.Newer(held),
            _ => throw new ArgumentOutOfRangeException(nameof(version)),
        }, decoded);
    }

    [Fact]
    public async Task FutureRecordCannotBeOverwrittenAndRetainsOpaquePayload() {
        using Point geometry = new(Point3d.Origin);
        ArchivableDictionary future = new() { Version = 4, Name = "record" };
        Assert.True(future.Set("unrecognized", "future-field"));
        Assert.True(geometry.UserDictionary.Set("record", future));
        DictionaryOwner owner = DictionaryOwner.Of(IO.pure(geometry));

        Assert.Equal(Option<int>.None, await RhinoHost.RunAsync(owner.Load(s_codec).OnMainThread));
        await Expect.FailReasonAsync(owner.Save(s_codec, 18).OnMainThread, RhinoReason.Unreadable);

        Assert.True(geometry.UserDictionary.TryGetDictionary("record", out ArchivableDictionary retained));
        Assert.Equal(4, retained.Version);
        Assert.True(retained.TryGetString("unrecognized", out string unknown));
        Assert.Equal("future-field", unknown);
        Assert.False(retained.ContainsKey("value"));
    }

    [Fact]
    public void PutStoresValuesTheHostAcceptsThroughWiderOverloads() {
        ArchivableDictionary held = new();
        Assert.True(held.Put("values", s_values).IsSucc);
        Assert.True(held.TryGetValue("values", out object stored));
        Assert.Equal(s_values, Assert.IsType<IEnumerable<int>>(stored, exactMatch: false));
    }

    [Fact]
    public void ExistingWrongTypedDictionaryFieldIsNotInterpretedAsAbsent() {
        ArchivableDictionary held = new() { Version = 3 };
        Assert.True(held.Set("value", "47"));
        Expect.FailedReason(s_codec.FromDictionary(held), RhinoReason.Mismatched);
        Assert.True(held.Find<int>("missing").ThrowIfFail().IsNone);
    }
}
