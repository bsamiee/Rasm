namespace Rasm.Drafting.Designations;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>(
    SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None,
    EqualityComparisonOperators = OperatorsGeneration.None, ComparisonOperators = OperatorsGeneration.None, SkipIComparable = true)]
[ValidationError<DraftingReason>]
public sealed partial class Discipline {
    public static readonly Discipline General = new("G");
    public static readonly Discipline HazardousMaterials = new("H");
    public static readonly Discipline Survey = new("V");
    public static readonly Discipline Geotechnical = new("B");
    public static readonly Discipline Civil = new("C");
    public static readonly Discipline Landscape = new("L");
    public static readonly Discipline Structural = new("S");
    public static readonly Discipline Architectural = new("A");
    public static readonly Discipline Interiors = new("I");
    public static readonly Discipline Equipment = new("Q");
    public static readonly Discipline FireProtection = new("F");
    public static readonly Discipline Plumbing = new("P");
    public static readonly Discipline Process = new("D");
    public static readonly Discipline Mechanical = new("M");
    public static readonly Discipline Electrical = new("E");
    public static readonly Discipline DistributedEnergy = new("W");
    public static readonly Discipline Telecommunications = new("T");
    public static readonly Discipline Resource = new("R");
    public static readonly Discipline OtherDisciplines = new("X");
    public static readonly Discipline Contractor = new("Z");
    public static readonly Discipline Operations = new("O");
}
