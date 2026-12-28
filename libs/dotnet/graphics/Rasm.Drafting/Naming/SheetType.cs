namespace Rasm.Drafting.Naming;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<int>(SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None)]
public sealed partial class SheetType {
    public static readonly SheetType General = new(0, "General");
    public static readonly SheetType Plans = new(1, "Plans");
    public static readonly SheetType Elevations = new(2, "Elevations");
    public static readonly SheetType Sections = new(3, "Sections");
    public static readonly SheetType LargeScaleViews = new(4, "Large-Scale Views");
    public static readonly SheetType Details = new(5, "Details");
    public static readonly SheetType SchedulesAndDiagrams = new(6, "Schedules and Diagrams");
    public static readonly SheetType UserDefined = new(7, "User Defined");
    public static readonly SheetType FurtherUserDefined = new(8, "User Defined");
    public static readonly SheetType Representations = new(9, "3D Representations");

    public string Name { get; }

    public static Clause Source { get; } = Publication.Ncs.At("UDS 1.3, Sheet Type Designators");
}
