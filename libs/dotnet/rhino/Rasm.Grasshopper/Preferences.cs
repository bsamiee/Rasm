using System.Globalization;
using Grasshopper2;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.Types;
using Grasshopper2.UI;
using Grasshopper2.Undo.Actions;
using Rasm.Grasshopper.Doc;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Persistence;

namespace Rasm.Grasshopper;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class GrasshopperPreferences {

    // --- [HOSTS]

    public static Preference<T> Setting<T>(Settings.Setting<T> setting)
        => Preference.Property(() => setting.Value, value => setting.Value = value, Some(Changed(setting)));

    internal static HostEvent<Unit> Changed<T>(Settings.Setting<T> setting) => Subscriptions.Inline<EventArgs>(h => setting.Changed += h, h => setting.Changed -= h).Signal;

    // --- [OBJECTS]

    private const string Element = "Value";

    public static Preference<T> Object<T>(IDocumentObject owner, GrasshopperIO.Name key, T fallback, Nomen nomen) where T : notnull {
        string name = key.ToString();
        return Preference.Of(
            IO.lift(() => owner.CustomValues.Get(name, NTuple.Empty) switch {
                var tuple when typeof(T).IsEnum => tuple.Get(Element, StringComparison.Ordinal, out int number) ? (T)Enum.ToObject(typeof(T), number) : fallback,
                var tuple => tuple.Get(Element, StringComparison.Ordinal, out T stored) ? stored : fallback,
            }),
            value => from document in IO.lift(() => Optional(owner.Document))
                     let set = IO.lift(() => owner.CustomValues.Set(name, new NTuple((Element, typeof(T).IsEnum ? Garden.IPear(Convert.ToInt32(value, CultureInfo.InvariantCulture)) : Garden.Pear(value)))))
                     from written in document.Match(
                         Some: placed => DocumentEdits.Commit(placed, ("Set", nomen.Name), actions => IO.lift(() => actions.Add(new CustomValueAction(owner, name))) >> set),
                         None: () => set)
                     select unit,
            Some(Subscriptions.Merged(
                Subscriptions.Inline<KeyValueEventArgs>(h => owner.CustomValues.ValueChanged += h, h => owner.CustomValues.ValueChanged -= h),
                Subscriptions.Inline<KeyValueEventArgs>(h => owner.CustomValues.ValueDeleted += h, h => owner.CustomValues.ValueDeleted -= h))
                .Choose(args => Conversions.Present(StringComparer.InvariantCultureIgnoreCase.Equals(args.Key, name), unit))));
    }
}
