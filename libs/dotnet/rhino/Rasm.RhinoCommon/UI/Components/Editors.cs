using System.Collections.Generic;
using Rasm.RhinoCommon.Persistence;
using Rasm.RhinoCommon.UI.Inputs;
using Rasm.RhinoCommon.UI.Rows;
using Rasm.RhinoCommon.UI.Styling;
using Rhino.UI;

namespace Rasm.RhinoCommon.UI.Components;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class Editors {

    // --- [LISTS]

    public static ControlRows List<TItem, TKey>(string label, Preference<Seq<TItem>> items, Func<TItem, TKey> key, Func<TItem, string> caption, Func<TItem, string, Fin<TItem>> rename, Func<RowScope, IO<TItem>> add)
        where TItem : notnull where TKey : notnull
        => new(_ => items.Read.Map(current => Seq(Row.Of(label, new ListRow<TItem, TKey>(IterableNE.create<ListColumn<TItem>>(new ListColumn<TItem>.Label(Some(label), caption, None, Some(rename))), key, current, HashSet<TKey>()) {
            Edited = edit => edit.Applied.Traverse(items.Write).As().Map(unit),
            Reorderable = true,
            Commands = chosen => Seq<Command<Invoke>>(
                new Command<Invoke>.Run(new CommandAppearance("list-add", "Add"), new Invoke.Effect(scope =>
                    from item in add(scope)
                    from held in items.Read
                    from written in items.Write(held.Add(item))
                    select unit)),
                new Command<Invoke>.Run(new CommandAppearance("list-remove", "Remove"), new Invoke.Effect(_ =>
                    from picked in chosen
                    from held in items.Read
                    from written in items.Write(held.Filter(item => !picked.Exists(gone => EqualityComparer<TKey>.Default.Equals(key(gone), key(item)))))
                    select unit))),
        })))) { Signals = _ => IO.pure(Seq(items.Signal)) };

    // --- [PRESETS]

    public static Command<Invoke>.Run Presets(PresetBinding binding)
        => new(new CommandAppearance("section-presets", "Presets") { Icon = Some(IconResource.Presets) }, new Invoke.Popup(_ =>
            from shelf in binding.Shelf
            from current in binding.Current
            select Seq(
                shelf.Listed.Map(preset => (Command<Invoke>)CommandRows.Picked(new CommandAppearance($"preset-{preset.Name}", (string)preset.Name), current.Exists(held => held.Name == preset.Name), _ => binding.Apply(preset).Map(unit))),
                Seq<Command<Invoke>>(new Command<Invoke>.Run(new CommandAppearance("preset-save", "Save preset"), new Invoke.Effect(_ =>
                    from text in HostDialogs.Ask(() => (Dialogs.ShowEditBox(LocalText.Of("Save preset").Local, LocalText.Of("Name").Local, Conversions.Unset(current.Map(static held => (string)held.Name)), multiline: false, out string entered), entered))
                    from name in IO.lift(PresetName.Validated(text))
                    from saved in binding.Save(name)
                    select unit))))));
}
