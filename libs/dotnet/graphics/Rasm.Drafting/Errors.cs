namespace Rasm.Drafting;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum]
public sealed partial class DraftingReason : IFaultReason {
    public static readonly DraftingReason Blank = new("is blank");
    public static readonly DraftingReason Empty = new("has no entries");
    public static readonly DraftingReason Range = new("is out of range");
    public static readonly DraftingReason Order = new("is out of order");
    public static readonly DraftingReason Repeated = new("appears more than once");
    public static readonly DraftingReason Uneven = new("differ in length");
    public static readonly DraftingReason Incompatible = new("require different drawing scales or pens");
    public static readonly DraftingReason Unreadable = new("cannot be read");

    public static readonly DraftingReason Missing = new("is missing");
    public static readonly DraftingReason Undeclared = new("is not declared");
    public static readonly DraftingReason Width = new("has the wrong number of characters");
    public static readonly DraftingReason Characters = new("holds a character its field refuses");
    public static readonly DraftingReason Unlisted = new("opens with none of the codes listed");
    public static readonly DraftingReason Surplus = new("follows the last field");
    public static readonly DraftingReason Ambiguous = new("cannot be read back from the name");
    public static readonly DraftingReason Taken = new("already numbers a sheet");

    public string Message { get; }
}
