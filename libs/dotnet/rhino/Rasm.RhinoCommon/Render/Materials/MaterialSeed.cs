using System.ComponentModel;
using System.Globalization;
using LanguageExt.Traits.Domain;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Objects;
using Rasm.Storage.Digests;
using Rhino;

namespace Rasm.RhinoCommon.Render.Materials;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("Number that decides how a procedural material falls on one object. Two objects with one number get one draw")]
[ValueObject<uint>(
    AdditionOperators = OperatorsGeneration.None, SubtractionOperators = OperatorsGeneration.None,
    MultiplyOperators = OperatorsGeneration.None, DivisionOperators = OperatorsGeneration.None)]
[ValidationError<Fault<RhinoReason>>]
public sealed partial class MaterialSeed : DomainType<MaterialSeed, uint> {
    [Description("Where an object keeps its number, for pieces a caller already holds")]
    public static PlacedRecord<MaterialSeed> Record { get; } = PlacedRecord.Text(
        nameof(MaterialSeed), static text => Fin.Succ(Named(text)), static seed => seed._value.ToString(CultureInfo.InvariantCulture), Of);

    [Description("Another draw, the same one each time from the same number")]
    public MaterialSeed Next => Drawn(ContentKeys.Of(nameof(Next), hash => hash.Integer(_value)));

    // --- [CONSTRUCTION]

    public static Fin<MaterialSeed> From(uint value) => TryCreate(value, out MaterialSeed? seed, out Fault<RhinoReason>? fault) ? seed : fault;

    public uint To() => _value;

    static partial void ValidateFactoryArguments(ref Fault<RhinoReason>? validationError, ref uint value) => validationError = value > 0u ? null : Fault.Of(RhinoReason.OutOfRange, value);

    [Description("Number of an object that keeps none, from the ids that lead to it")]
    public static MaterialSeed Of(Seq<Guid> path) => Drawn(ContentKeys.Of(nameof(MaterialSeed), hash => path.Fold(hash, static (held, id) => held.Id(id))));

    [Description("Number a person types. Digits are the number itself, and any other text stands for one")]
    public static MaterialSeed Named(string text)
        => uint.TryParse(text, NumberStyles.None, CultureInfo.InvariantCulture, out uint number) && number > 0u
            ? Create(number)
            : Drawn(ContentKeys.Of(nameof(MaterialSeed), hash => hash.Text(text)));

    private static MaterialSeed Drawn(UInt128 digest) => Create(uint.Max(1u, uint.CreateTruncating(digest)));

    // --- [DOCUMENTS]

    [Description("Number of each surface a target reaches, in the order of its Reached")]
    public static IO<Seq<PlacedValue<MaterialSeed>>> Read(RhinoDoc doc, MaterialTarget target)
        => target.Reached(doc).Bind(static reached => Record.Read(reached.Map(static row => row.Placed).Strict()));

    [Description("Keeps the number the change answers for the one an object has. None clears it, and the ids decide again")]
    public static IO<Seq<PlacedValue<MaterialSeed>>> Edit(RhinoDoc doc, MaterialTarget target, Func<MaterialSeed, Option<MaterialSeed>> change, Option<ObjectModes> modes = default)
        => target.Reached(doc).Bind(reached => Record.Edit(doc, reached.Map(static row => row.Placed).Strict(), held => Fin.Succ(change(held.Value)), modes));
}
