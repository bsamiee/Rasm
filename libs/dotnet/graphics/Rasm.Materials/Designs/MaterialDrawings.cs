using System.ComponentModel;
using System.Text.Json.Nodes;
using Rasm.Editing.Fields;
using Rasm.Editing.Properties;
using Rasm.Editing.Values;

namespace Rasm.Materials.Designs;

// --- [OPERATIONS] ----------------------------------------------------------------------

[Description("""
    Drawings on squares that a design holds: the figure of a bond, and the tie-up, lift plan or crossings of a weave.
    A square names a letter of its record, empty for none. Squares run row after row from the top left, and the first row of a weave is its first pick
    """)]
public static class MaterialDrawings {
    extension(MaterialPart<material_bond_drawing> drawing) {
        [Description("Letter of each place, from the top course down")]
        public Property<MaterialDesign, CellGrid<string>> Squares
            => Drawn(drawing.Step, drawing.Path, nameof(material_bond_drawing.marks), nameof(material_bond_mark.letter), nameof(material_bond_drawing.letters));

        [Description("Places each repeat below stands further to the right, as CellRepeat counts them")]
        public Property<MaterialDesign, int> Shift {
            get {
                MaterialControl<uint> step = drawing.Control(static (ref material_bond_drawing held) => ref held.step);
                MaterialControl<uint> columns = drawing.Control(static (ref material_bond_drawing held) => ref held.columns);
                return new(MaterialControls.KeyOf(drawing.Step, Beside(drawing.Path, nameof(material_bond_drawing.step))), nameof(Shift), design => step.In(design).Map(static held => -(int)held.Value)) {
                    Section = [drawing.Step],
                    Write = Some<Func<MaterialDesign, int, Fin<MaterialDesign>>>((design, right) => {
                        int wide = int.Max(1, columns.In(design).Map(static held => (int)held.Value).IfNone(1));
                        return design.Edit(step.Set((uint)((wide - right % wide) % wide)));
                    }),
                };
            }
        }
    }

    extension(MaterialPart<material_draft> draft) {
        [Description("Letter of each square, a row for each pick or treadle and a column for each end or shaft")]
        public Property<MaterialDesign, CellGrid<string>> Squares
            => Drawn(draft.Step, draft.Path, nameof(material_draft.squares), nameof(material_draft_square.letter), nameof(material_draft.letters));

        [Description("Shaft of each end in turn, counted from 0. Empty where every end has a column of its own")]
        public Property<MaterialDesign, Seq<int>> Threading => Lined(draft.Step, draft.Path, nameof(material_draft.threading), nameof(material_threaded_end.shaft));

        [Description("Treadle of each pick in turn, counted from 0. Empty where every pick has a row of its own")]
        public Property<MaterialDesign, Seq<int>> Treadling => Lined(draft.Step, draft.Path, nameof(material_draft.treadling), nameof(material_trodden_pick.treadle));

        [Description("One repeat of the cloth, true where the warp passes over. A shaft or treadle the squares lack leaves the weft on top, as in the weave")]
        public Option<CellGrid<bool>> Cloth(MaterialDesign design)
            => from path in draft.Path.ToOption()
               from step in design.Step(draft.Step)
               from wide in step.Lanes(MaterialMembers.Joined(path, nameof(material_draft.columns))).Bind(static lanes => lanes.Head).Map(static columns => int.Max(1, (int)columns))
               let squares = step.Each(MaterialMembers.Joined(path, nameof(material_draft.squares)), nameof(material_draft_square.letter))
               let raised = step.Each(MaterialMembers.Joined(path, nameof(material_draft.letters)), nameof(material_draft_letter.raised))
               let ends = Lines(draft.Threading.Read(design), wide)
               let picks = Lines(draft.Treadling.Read(design), int.Max(1, squares.Count / wide))
               select new CellGrid<bool>(ends.Length, [
                   .. picks.SelectMany(pick => ends.Select(shaft => pick >= 0 && shaft >= 0 && shaft < wide && squares.At(pick * wide + shaft).Exists(letter => letter > 0d && raised.At((int)letter - 1).Exists(static over => over > 0d)))),
               ]);
    }

    private static ImmutableArray<int> Lines(Option<Seq<int>> stated, int count) => stated.Filter(static lines => !lines.IsEmpty).Map(static lines => lines.ToImmutableArray()).IfNone(() => [.. Enumerable.Range(0, count)]);

    // --- [CONTROLS]

    [Description("The drawing a list holds: every entry names one letter of a list beside it, and the record around both states how many stand in a row")]
    internal static Option<Field<MaterialDesign, CellGrid<string>>> Of(MaterialStep step, MaterialPlace place)
        => from _ in Some(place).Filter(static held => held.Parameter is MaterialParameter.Rows && held.Entry.IsNone)
           from square in step.Inside(place.Parameter)
           from letter in square.Parameters is [MaterialParameter.Entry only] ? Some(only) : None
           from record in place.Within.Match(Some: outer => step.Inside(outer.Parameter), None: () => Some(step.Stage))
           from columns in record.Parameters.Find(static member => string.Equals(member.Name, nameof(material_bond_drawing.columns), StringComparison.Ordinal))
           select new Field<MaterialDesign, CellGrid<string>>(Drawn(step.Key, place.Within.Map(static outer => outer.Path).IfNone(""), place.Parameter.Name, letter.Name, letter.List) with {
               Name = place.Parameter.Title,
               Help = place.Parameter.Meaning,
               Section = MaterialControls.Sectioned(step, place),
           });

    private static Property<MaterialDesign, CellGrid<string>> Drawn(string step, Fin<string> record, string squares, string letter, string letters)
        => new(MaterialControls.KeyOf(step, Beside(record, squares)), squares, design =>
            from path in record.ToOption()
            from held in design.Step(step)
            from columns in held.Lanes(MaterialMembers.Joined(path, nameof(material_bond_drawing.columns))).Bind(static lanes => lanes.Head)
            let names = MaterialControls.Names(held, MaterialMembers.Joined(path, letters)).Map(static (name, index) => MaterialControls.Called(name, index)).Strict()
            select new CellGrid<string>((int)columns, [.. held.Each(MaterialMembers.Joined(path, squares), letter).Map(number => names.At(int.Max(0, (int)number - 1)).Filter(_ => number > 0d).IfNone(""))])) {
            Section = [step],
            Write = Some<Func<MaterialDesign, CellGrid<string>, Fin<MaterialDesign>>>((design, drawing) => record.Bind(path => {
                string place = MaterialMembers.Joined(step, path);
                return design.Edit(MaterialEdit.Set($"{place}.{nameof(material_bond_drawing.columns)}", drawing.Columns), Listed($"{place}.{squares}", letter, toSeq(drawing.Cells), static name =>
                    MaterialControls.Numbered(name).Match<JsonNode>(Some: static number => JsonValue.Create(number), None: () => JsonValue.Create(name))));
            })),
        };

    private static Property<MaterialDesign, Seq<int>> Lined(string step, Fin<string> record, string list, string line)
        => new(MaterialControls.KeyOf(step, Beside(record, list)), list, design =>
            from path in record.ToOption()
            from held in design.Step(step)
            select held.Each(MaterialMembers.Joined(path, list), line).Map(static number => (int)number - 1).Strict()) {
            Section = [step],
            Write = Some<Func<MaterialDesign, Seq<int>, Fin<MaterialDesign>>>((design, lines) => record.Bind(path =>
                design.Edit(Listed($"{step}.{MaterialMembers.Joined(path, list)}", line, lines, static number => JsonValue.Create(number + 1))))),
        };

    private static MaterialEdit Listed<T>(string place, string member, Seq<T> values, Func<T, JsonNode> written)
        => MaterialEdit.Json(place, () => new JsonArray([.. values.Map(value => (JsonNode)new JsonObject { [member] = written(value) })]));

    private static string Beside(Fin<string> record, string member) => MaterialMembers.Joined(record.IfFail(""), member);
}
