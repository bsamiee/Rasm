using Eto.Forms;
using Grasshopper2.Framework;
using Grasshopper2.UI;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.Traversals;

namespace Rasm.Grasshopper.PlugIns;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record MenuShortcut(Seq<MenuItem> Parents, MenuItem Item) {
    public Keys Shortcut => Item.Shortcut;
    public Option<string> Text => Conversions.Present(Item.Text);
    public Option<string> Key => Parents.Add(Item).Traverse(static member => Conversions.Present(member.Text))
        .As().Map(static names => string.Join('/', names));
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class EditorWindow {
    extension(Editor) {
        public static IO<Editor> Open(bool visible = true, Option<string> layout = default)
            => InstalledPlugins.Attainable(LoadState.Editor).Bind(static attainable => IO.lift(Fault.Unless(attainable, RhinoReason.Unavailable, nameof(Editor))))
                >> InstalledPlugins.Reached(LoadState.Plugins)
                >> IO.lift(() => Conversions.Required(Editor.ShowEditor(visible, layout.ValueUnsafe()), subject: nameof(Editor))).OnMainThread;
    }

    extension(Editor editor) {
        public IO<Seq<MenuShortcut>> Shortcuts {
            get {
                static Seq<MenuShortcut> Walk(Seq<MenuItem> parents, MenuItemCollection items)
                    => toSeq(items).Bind(item => item switch {
                        ISubmenu { Items.Count: > 0 } branch => Walk(parents.Add(item), branch.Items),
                        SeparatorMenuItem => [],
                        _ => Seq(new MenuShortcut(parents, item)),
                    }).Strict();

                return IO.lift(() => Conversions.Required(editor.Menu, subject: nameof(editor.Menu)).Map(static menu => Walk([], menu.Items))).OnMainThread;
            }
        }

        public IO<Unit> Rebind(Map<string, Keys> shortcuts)
            => editor.Shortcuts.Bind(items => {
                HashMap<string, MenuItem> unique = toHashMap(toSeq(items.Bind(entry => (entry.Key.ToSeq() + entry.Text.ToSeq()).Distinct()
                    .Map(name => (Name: name, entry.Item))).GroupBy(static entry => entry.Name, StringComparer.Ordinal))
                    .Choose(static group => group.Take(2).ToArray() is [var single] ? Some((group.Key, single.Item)) : None));
                return items.Choose(entry => (entry.Key.Filter(name => unique.ContainsKey(name)).Bind(shortcuts.Find) || entry.Text.Filter(name => unique.ContainsKey(name)).Bind(shortcuts.Find))
                        .Map(shortcut => Scopes.Changed(() => entry.Item.Shortcut, value => entry.Item.Shortcut = value, shortcut)))
                    .IterM(identity);
            }).OnMainThread;
    }
}
