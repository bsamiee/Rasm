using System.ComponentModel;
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

    public string Message { get; }
}

[Description("Place in a design that an edit got wrong, with the limits it broke where it is a number")]
public sealed record MaterialRefusal(string Place) {
    public Option<(double Least, double Most)> Limits { get; init; }

    public override string ToString()
        => Limits.Map(held => string.Create(CultureInfo.InvariantCulture, $"{Place} ({held.Least} to {held.Most})")).IfNone(Place);
}
