using System.Globalization;

namespace Rasm.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class MaterialReason : IFaultReason {
    public static readonly MaterialReason Malformed = new("cannot be read");
    public static readonly MaterialReason Absent = new("does not stand in the design");
    public static readonly MaterialReason Unknown = new("has a name nothing here has");
    public static readonly MaterialReason Unfit = new("takes something of another kind");
    public static readonly MaterialReason Outside = new("is outside its limits");
    public static readonly MaterialReason Repeated = new("has a name already taken");
    public static readonly MaterialReason Circular = new("waits for itself");
    public static readonly MaterialReason Approved = new("belongs to an approved state");
    public static readonly MaterialReason Missing = new("is missing");
    public static readonly MaterialReason Invalid = new("does not fit what the operation takes");
    public static readonly MaterialReason Unsupported = new("needs what this library or this GPU lacks");
    public static readonly MaterialReason Failed = new("failed while it ran");
    public static readonly MaterialReason OutOfMemory = new("needs more memory than there is");
    public static readonly MaterialReason Stalled = new("still holds the GPU, which the end of this process may not free");
    public static readonly MaterialReason Interrupted = new("was interrupted by other work on the GPU, and can run again");

    public string Message { get; }

    internal static IO<T> Found<T>(string path, IO<T> read) => read.MapFail(error => IsAbsent(error) ? Fault.Of(Missing, path, inner: error) : error);

    internal static bool IsAbsent(Error error) => error.HasException<FileNotFoundException>() || error.HasException<DirectoryNotFoundException>();
}

public sealed record MaterialRefusal(string Place) {
    public Option<(double Least, double Most)> Limits { get; init; }
    public Option<DateTimeOffset> Approved { get; init; }
    public Option<uint> Row { get; init; }
    public Option<double> Value { get; init; }

    internal static Option<DateTimeOffset> Approval(double seconds)
        => seconds is 0d ? None : Try.lift(() => DateTimeOffset.UnixEpoch.AddSeconds(seconds)).Run().ToOption();

    internal static unsafe Error Of(material_diagnostic error, MaterialReason fallback, object subject) {
        string place = MaterialLibrary.Text(error.place);
        string message = MaterialLibrary.Text(error.message);
        MaterialReason reason = error.refusal switch {
            material_refusal.none => fallback,
            material_refusal.malformed => MaterialReason.Malformed,
            material_refusal.absent => MaterialReason.Absent,
            material_refusal.unknown => MaterialReason.Unknown,
            material_refusal.unfit => MaterialReason.Unfit,
            material_refusal.outside => MaterialReason.Outside,
            material_refusal.repeated => MaterialReason.Repeated,
            material_refusal.circular => MaterialReason.Circular,
            material_refusal.approved => MaterialReason.Approved,
        };
        object at = error.refusal is material_refusal.none ? place.Length is 0 ? subject : place : new MaterialRefusal(place) {
            Row = error.row is 0 ? None : Some(error.row - 1u),
            Value = error.refusal is material_refusal.outside or material_refusal.approved ? Some(error.value) : None,
            Limits = error.refusal is material_refusal.outside ? Some((error.least, error.most)) : None,
            Approved = error.refusal is material_refusal.approved ? Approval(error.value) : None,
        };
        return message.Length > 0 && (reason == MaterialReason.Missing || reason == MaterialReason.Unsupported)
            ? Error.New(0, message, Fault.Of(reason, at))
            : Fault.Of(reason, at, inner: Error.New(message));
    }

    public override string ToString()
        => (Approved.Map(date => string.Create(CultureInfo.InvariantCulture, $"{Place} (approved on {date:D} UTC)"))
            || Limits.Map(held => string.Create(CultureInfo.InvariantCulture, $"{Place} ({held.Least} to {held.Most})"))).IfNone(Place);
}
