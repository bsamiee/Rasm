using Rasm.RhinoCommon.Persistence;
using Rasm.RhinoCommon.UI.Inputs;
using Rasm.RhinoCommon.UI.Rows;
using Rasm.RhinoCommon.UI.Styling;

namespace Rasm.RhinoCommon.UI.Components;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Editors {

    // --- [LISTS]

    public static Row List<TItem, TKey>(string label, Preference<Seq<TItem>> items, Func<TItem, TKey> key, Func<TItem, string> caption, Func<TItem, string, Fin<TItem>> rename, Func<RowScope, IO<TItem>> add)
        where TItem : notnull where TKey : notnull
        => Row.Of(label, new ListRow<TItem, TKey>(IterableNE.create<ListColumn<TItem>>(new ListColumn<TItem>.Label(Some(label), caption, None, Some(rename))), key, items) {
            Reorderable = true,
            Commands = (editor, chosen) => Seq<Command<Invoke>>(
                new Command<Invoke>.Run(new CommandAppearance("list-add", "Add"), new Invoke.Effect(scope =>
                    add(scope).Bind(item => Lists.Changed(editor, held => held.Add(item))))),
                new Command<Invoke>.Run(new CommandAppearance("list-remove", "Remove"), new Invoke.Effect(_ =>
                    from picked in chosen
                    let gone = toHashSet(picked.Map(key))
                    from written in Lists.Changed(editor, held => held.Filter(item => !gone.Contains(key(item))).Strict())
                    select unit)) { Enabled = new RowRule(_ => chosen.Map(static picked => !picked.IsEmpty)) }),
        });

    // --- [PRESETS]

    public static Command<Invoke>.Run Presets(PresetBinding binding)
        => new(new CommandAppearance("section-presets", "Presets") { Icon = Some(IconResource.Presets) }, new Invoke.Popup(_ =>
            from shelf in binding.Shelf
            from current in binding.Current(shelf)
            select Seq(
                shelf.Listed.Map<Command<Invoke>>(preset => new Command<Invoke>.Run(new CommandAppearance($"preset-{preset.Name}", (string)preset.Name), new Invoke.Effect(_ => binding.Apply(preset).Map(unit))) {
                    Marked = new RowRule(_ => IO.pure(current.Exists(held => held.Name == preset.Name))),
                }),
                Seq<Command<Invoke>>(new Command<Invoke>.Run(new CommandAppearance("preset-save", "Save preset"), new Invoke.Effect(_ =>
                    from text in Showing.ShowEditBox(LocalText.Of("Save preset"), LocalText.Of("Name"), Conversions.Unset(current.Map(static held => (string)held.Name)), multiline: false)
                    from name in IO.lift(PresetName.Validated(text))
                    from saved in binding.Save(name)
                    select unit))))));
}
