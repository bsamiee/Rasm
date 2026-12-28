using System.Text.Json;
using MathNet.Numerics;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.Storage;
using Rasm.Storage.Files;
using Rhino;

namespace Rasm.RhinoCommon.Settings;

// --- [TYPES] ---------------------------------------------------------------------------

public closed record PresetLocation {
    public sealed record Document(Func<RhinoDoc, DictionaryOwner> Open, Func<ArchiveHeader, DictionaryOwner> Saved) : PresetLocation;

    public sealed record User : PresetLocation;

    public sealed record Shared(FolderPath Folder) : PresetLocation;
}

public sealed record Preset<T>(Guid Id, string Name, Fin<T> Value) where T : notnull {
    public Option<PresetLocation> Location { get; init; }

    internal Option<PresetCopy> Origin { get; init; }

    internal Option<(string Key, Revision Revision)> File => Origin.Bind(static origin => origin.File);
}

internal sealed record PresetCopy(PresetLocation Location, Option<PresetRecord> Record, Option<(string Key, Revision Revision)> File = default);

internal sealed record PresetRecord(Guid Id, string Name, JsonElement Value) {
    public bool Equals(PresetRecord? other)
        => other is not null && Id == other.Id && string.Equals(Name, other.Name, StringComparison.Ordinal) && JsonElement.DeepEquals(Value, other.Value);

    public override int GetHashCode() => HashCode.Combine(Id, StringComparer.Ordinal.GetHashCode(Name));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Preset {
    public static Option<Preset<T>> Stepped<T>(Seq<Preset<T>> listed, Option<Guid> current, int steps) where T : notnull {
        int at = current.Bind(id => toSeq(listed.Index()).Find(row => row.Item.Id == id)).Map(static row => row.Index).IfNone(steps > 0 ? -1 : 0);
        return listed.At((int)Euclid.Modulus((long)at + steps, int.Max(listed.Count, 1)));
    }
}
