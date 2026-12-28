using System.ComponentModel;
using System.Globalization;
using System.Text.Json.Nodes;
using Rasm.Editing.Values;
using Rasm.Imaging.Pixels;
using Rasm.Imaging.Shading;

namespace Rasm.Materials.Designs;

// --- [TYPES] ---------------------------------------------------------------------------

[Description("What a member of a stage or field holds beyond its number: a field it follows, a picture or a list")]
public sealed class MaterialSlot<TStage> where TStage : unmanaged {
    internal Func<MaterialListing, string, MaterialEdit> Edit { get; }
    internal Option<MaterialField> Field { get; }

    internal MaterialSlot(Func<MaterialListing, string, MaterialEdit> edit, Option<MaterialField> field = default) => (Edit, Field) = (edit, field);
}

[Description("Slots of a stage or field, by the members that hold them")]
public static class MaterialSlot {
    [Description("Lets a field drive a control through points, each a value of the field and the value the control takes there")]
    public static MaterialSlot<TStage> Follow<TStage, TControl>(MaterialMember<TStage, TControl> member, MaterialField field, params ReadOnlySpan<(double At, TControl Value)> knots)
        where TStage : unmanaged where TControl : unmanaged
        => Follow(member, field, new Response<TControl>(toSeq(knots.ToArray()).Map(static knot => new Knot<TControl>(knot.At, knot.Value)).Strict()));

    public static MaterialSlot<TStage> Follow<TStage, TControl>(MaterialMember<TStage, TControl> member, MaterialField field, Response<TControl> response,
        Option<field_lane> lane = default, field_reach reach = default) where TStage : unmanaged where TControl : unmanaged
        => new((listing, step) => MaterialMembers.Control(listing, step, "", member).Follow(field.Name, response, lane, reach), field);

    [Description("Lets a field read another through one of its members, as a mix reads its first")]
    public static MaterialSlot<TStage> Read<TStage>(MaterialMember<TStage, uint> member, MaterialField field) where TStage : unmanaged
        => At(member, place => MaterialEdit.Choose(place, field.Name), field);

    public static MaterialSlot<TStage> Picture<TStage>(MaterialMember<TStage, field_picture_slot> member, PixelFrame picture) where TStage : unmanaged
        => At(member, place => MaterialEdit.Picture(place, picture));

    public static MaterialSlot<TStage> Picture<TStage>(MaterialMember<TStage, field_picture_slot> member, string path) where TStage : unmanaged
        => At(member, place => MaterialEdit.Picture(place, path));

    public static MaterialSlot<TStage> Rows<TStage, TList, TRow>(MaterialMember<TStage, TList> member, params ReadOnlySpan<TRow> rows)
        where TStage : unmanaged where TList : unmanaged where TRow : unmanaged {
        TRow[] held = rows.ToArray();
        return new((listing, step) => MaterialMembers.Rows(listing, step, "", member).Set<TRow>(held));
    }

    private static MaterialSlot<TStage> At<TStage, TControl>(MaterialMember<TStage, TControl> member, Func<string, MaterialEdit> edit, Option<MaterialField> field = default)
        where TStage : unmanaged where TControl : unmanaged
        => new((listing, step) => MaterialMembers.Place(listing, member).Match(Succ: place => edit($"{step}.{place.Path}"), Fail: MaterialEdit.Failed), field);
}

[Description("Field composed in code, which controls and other fields follow")]
public sealed class MaterialField {
    internal string Name { get; }
    internal Func<MaterialListing, MaterialEdit> Edit { get; }
    internal Seq<MaterialField> Read { get; }

    private MaterialField(string name, StageStart start, Seq<Func<MaterialListing, string, MaterialEdit>> slots, Seq<MaterialField> read)
        => (Name, Read, Edit) = (name, read, listing => slots.Fold(start.At($"fields.{name}", None, None, None), (held, slot) => held + slot(listing, $"fields.{name}")));

    public static MaterialField Of<TField>(string name, MaterialPreset<TField> preset, params ReadOnlySpan<MaterialSlot<TField>> slots) where TField : unmanaged
        => Made(name, StageStart.Of(preset), slots);

    public static MaterialField Of<TField>(string name, TField record, params ReadOnlySpan<MaterialSlot<TField>> slots) where TField : unmanaged
        => Made(name, StageStart.Of(record), slots);

    private static MaterialField Made<TField>(string name, StageStart start, ReadOnlySpan<MaterialSlot<TField>> slots) where TField : unmanaged {
        Seq<MaterialSlot<TField>> held = toSeq(slots.ToArray());
        return new(name, start, held.Map(static slot => slot.Edit).Strict(), held.Choose(static slot => slot.Field).Strict());
    }

    internal static Seq<MaterialField> Ordered(Seq<MaterialField> fields)
        => fields.Fold(Seq<MaterialField>(), static (held, field) => Following(held, field));

    private static Seq<MaterialField> Following(Seq<MaterialField> held, MaterialField field)
        => held.Exists(other => ReferenceEquals(other, field)) ? held : field.Read.Fold(held, Following).Add(field);
}

[Description("""
    Material composed in code from the records of its stages. A design made of it can be edited, saved and formed.
    Naming a stage lets edits and other stages refer to it. One without a name is called by its record
    """)]
public sealed class MaterialSurface {
    private readonly StageStart _start;
    private readonly Option<string> _name;
    private readonly Seq<Func<MaterialListing, string, MaterialEdit>> _slots;
    private readonly Seq<MaterialField> _fields;
    private readonly Option<MaterialSurface> _before;
    private readonly Option<MaterialSurface> _second;

    private MaterialSurface(StageStart start, Option<string> name, Seq<Func<MaterialListing, string, MaterialEdit>> slots, Seq<MaterialField> fields,
        Option<MaterialSurface> before, Option<MaterialSurface> second)
        => (_start, _name, _slots, _fields, _before, _second) = (start, name, slots, fields, before, second);

    // --- [STAGES]

    public static MaterialSurface Of<TStage>(MaterialPreset<TStage> preset, params ReadOnlySpan<MaterialSlot<TStage>> slots) where TStage : unmanaged
        => Staged(StageStart.Of(preset), slots, None, None);

    public static MaterialSurface Of<TStage>(TStage record, params ReadOnlySpan<MaterialSlot<TStage>> slots) where TStage : unmanaged
        => Staged(StageStart.Of(record), slots, None, None);

    [Description("Changes this surface by another stage")]
    public MaterialSurface Then<TStage>(MaterialPreset<TStage> preset, params ReadOnlySpan<MaterialSlot<TStage>> slots) where TStage : unmanaged
        => Staged(StageStart.Of(preset), slots, this, None);

    public MaterialSurface Then<TStage>(TStage record, params ReadOnlySpan<MaterialSlot<TStage>> slots) where TStage : unmanaged
        => Staged(StageStart.Of(record), slots, this, None);

    [Description("Makes one surface of this and a second")]
    public MaterialSurface Joined<TStage>(MaterialSurface second, MaterialPreset<TStage> preset, params ReadOnlySpan<MaterialSlot<TStage>> slots) where TStage : unmanaged
        => Staged(StageStart.Of(preset), slots, this, second);

    public MaterialSurface Joined<TStage>(MaterialSurface second, TStage record, params ReadOnlySpan<MaterialSlot<TStage>> slots) where TStage : unmanaged
        => Staged(StageStart.Of(record), slots, this, second);

    public MaterialSurface Named(string name) => new(_start, name, _slots, _fields, _before, _second);

    private static MaterialSurface Staged<TStage>(StageStart start, ReadOnlySpan<MaterialSlot<TStage>> slots, Option<MaterialSurface> before, Option<MaterialSurface> second) where TStage : unmanaged {
        Seq<MaterialSlot<TStage>> held = toSeq(slots.ToArray());
        return new(start, None, held.Map(static slot => slot.Edit).Strict(), held.Choose(static slot => slot.Field).Strict(), before, second);
    }

    // --- [LAYING]

    [Description("Every field, then every stage after the ones it starts from, as one edit. The first takes the surface it is laid on")]
    internal MaterialEdit Laid(MaterialListing listing, StageList list) {
        Seq<(MaterialSurface Stage, string Name)> stages = Ordered([]).Fold(Seq<(MaterialSurface Stage, string Name)>(), static (held, stage) => held.Add((stage, Unused(held, stage._name.IfNone(stage._start.Stage)))));
        MaterialEdit fields = MaterialField.Ordered(stages.Bind(static row => row.Stage._fields)).Fold(MaterialEdit.Empty, (held, field) => held + field.Edit(listing));
        return stages.Map(static (row, index) => (row.Stage, row.Name, Index: index)).Fold(fields, (held, row) => row.Stage._slots.Fold(
            held + row.Stage._start.At($"{list.Place}[]", row.Name, Name(row.Stage._before), Name(row.Stage._second))
                + (row.Index > 0 && row.Stage._before.IsNone ? MaterialEdit.Json($"{row.Name}.on", static () => new JsonArray()) : MaterialEdit.Empty),
            (edits, slot) => edits + slot(listing, row.Name)));

        Option<string> Name(Option<MaterialSurface> surface) => surface.Bind(wanted => stages.Find(row => ReferenceEquals(row.Stage, wanted))).Map(static row => row.Name);
    }

    private static string Unused(Seq<(MaterialSurface Stage, string Name)> taken, string name)
        => toSeq(Enumerable.Range(1, taken.Count + 1)).Map(number => number is 1 ? name : string.Create(CultureInfo.InvariantCulture, $"{name}_{number}"))
            .Find(wanted => !taken.Exists(row => string.Equals(row.Name, wanted, StringComparison.Ordinal))).IfNone(name);

    private Seq<MaterialSurface> Ordered(Seq<MaterialSurface> held)
        => held.Exists(other => ReferenceEquals(other, this)) ? held : Seq(_before, _second).Somes().Fold(held, static (earlier, surface) => surface.Ordered(earlier)).Add(this);
}
