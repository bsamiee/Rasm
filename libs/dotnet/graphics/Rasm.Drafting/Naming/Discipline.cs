namespace Rasm.Drafting.Naming;

// --- [TYPES] ---------------------------------------------------------------------------

[SmartEnum<string>(
    SwitchMethods = SwitchMapMethodsGeneration.None, MapMethods = SwitchMapMethodsGeneration.None,
    EqualityComparisonOperators = OperatorsGeneration.None, ComparisonOperators = OperatorsGeneration.None, SkipIComparable = true)]
[ValidationError<Fault<DraftingReason>>]
public sealed partial class Discipline {
    public static readonly Discipline General = new("G", "General");
    public static readonly Discipline HazardousMaterials = new("H", "Hazardous Materials");
    public static readonly Discipline Survey = new("V", "Survey/Mapping");
    public static readonly Discipline Geotechnical = new("B", "Geotechnical");
    public static readonly Discipline Civil = new("C", "Civil");
    public static readonly Discipline Landscape = new("L", "Landscape");
    public static readonly Discipline Structural = new("S", "Structural");
    public static readonly Discipline Architectural = new("A", "Architectural");
    public static readonly Discipline Interiors = new("I", "Interiors");
    public static readonly Discipline Equipment = new("Q", "Equipment");
    public static readonly Discipline FireProtection = new("F", "Fire Protection");
    public static readonly Discipline Plumbing = new("P", "Plumbing");
    public static readonly Discipline Process = new("D", "Process");
    public static readonly Discipline Mechanical = new("M", "Mechanical");
    public static readonly Discipline Electrical = new("E", "Electrical");
    public static readonly Discipline DistributedEnergy = new("W", "Distributed Energy");
    public static readonly Discipline Telecommunications = new("T", "Telecommunications");
    public static readonly Discipline Resource = new("R", "Resource");
    public static readonly Discipline OtherDisciplines = new("X", "Other Disciplines");
    public static readonly Discipline Contractor = new("Z", "Contractor/Shop Drawings");
    public static readonly Discipline Operations = new("O", "Operations");

    public string Name { get; }

    public static Clause Source { get; } = Publication.Ncs.At("UDS 1.3, Level 1 Discipline Designators");
}
