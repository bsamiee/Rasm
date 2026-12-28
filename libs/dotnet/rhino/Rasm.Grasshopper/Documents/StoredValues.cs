using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.UI;
using Grasshopper2.Undo;
using Rasm.Editing;
using Rasm.Grasshopper.Canvases;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Parameters;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;

namespace Rasm.Grasshopper.Documents;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class StoredValues {
    extension(Document document) {
        public IO<Storage.Documents.Envelope<T, StoredValue>> Read<T>(StoredValueKey<T> key) where T : notnull
            => IO.lift(() => key.Read(Text(document.CustomValues, key))).OnMainThread;

        public IO<Unit> Write<T>(StoredValueKey<T> key, T value) where T : notnull
            => IO.lift(() => Written(document.CustomValues, key, value).Map(text => Put(document.CustomValues, key.Name, text))).OnMainThread;

        public IO<Unit> Modify<T>(StoredValueKey<T> key, Func<Option<T>, Fin<Option<T>>> edit) where T : notnull
            => IO.lift(() => Edited(document.CustomValues, key, edit).Map(next => next.Match(
                Some: text => Put(document.CustomValues, key.Name, text),
                None: () => Deleted(document.CustomValues, key)))).OnMainThread;

        public IO<Unit> Remove<T>(StoredValueKey<T> key) where T : notnull => document.Modify(key, static _ => Option<T>.None);

        public HostEvent<Unit> Changed<T>(StoredValueKey<T> key) where T : notnull => Changes(document.CustomValues, key);
    }

    extension(IDocumentObject owner) {
        public IO<Storage.Documents.Envelope<T, StoredValue>> Read<T>(StoredValueKey<T> key) where T : notnull
            => IO.lift(() => key.Read(Text(owner.CustomValues, key))).OnMainThread;

        public IO<Unit> Write<T>(StoredValueKey<T> key, T value, Option<VerbNoun> name = default, Guid gesture = default) where T : notnull
            => owner.Stored(key, () => Written(owner.CustomValues, key, value).Map(Some), name, gesture);

        public IO<Unit> Modify<T>(StoredValueKey<T> key, Func<Option<T>, Fin<Option<T>>> edit, Option<VerbNoun> name = default, Guid gesture = default) where T : notnull
            => owner.Stored(key, () => Edited(owner.CustomValues, key, edit), name, gesture);

        public IO<Unit> Remove<T>(StoredValueKey<T> key, Option<VerbNoun> name = default) where T : notnull => owner.Modify(key, static _ => Option<T>.None, name);

        public HostEvent<Unit> Changed<T>(StoredValueKey<T> key) where T : notnull => Changes(owner.CustomValues, key);

        public Preference<T> Preference<T>(StoredValueKey<T> key, T fallback, Nomen nomen) where T : notnull
            => RhinoCommon.Settings.Preference.Of(IO.lift(() => owner.Held(key, fallback)),
                value => owner.Revise(key, fallback, _ => Fin.Succ(value), ("Set", nomen.Name)), Some(owner.Changed(key)));

        public Fin<StateSource<TState>> Source<TState>(Func<Port, Option<Site>>? focus = null) where TState : notnull => ObjectState.Of<TState>(owner, focus);

        internal T Held<T>(StoredValueKey<T> key, T fallback) where T : notnull
            => key.Read(Text(owner.CustomValues, key)).ToOption().Bind(static opened => opened.Present).IfNone(fallback);

        internal Unit Hold<T>(StoredValueKey<T> key, T value) where T : notnull => Put(owner.CustomValues, key.Name, key.Print(value).ThrowIfFail());

        internal IO<Unit> Revise<T>(StoredValueKey<T> key, T fallback, Func<T, Fin<T>> change, VerbNoun name, Guid gesture = default) where T : notnull
            => owner.Modify(key, stored => change(stored.IfNone(fallback)).Map(next => stored.IsNone && Conversions.Same(fallback, next) ? Option<T>.None : next), name, gesture);

        private IO<Unit> Stored<T>(StoredValueKey<T> key, Func<Fin<Option<string>>> next, Option<VerbNoun> name, Guid gesture) where T : notnull
            => IO.lift(() => owner.Document is { } document
                ? document.Edit(name.IfNone(() => ("Set", owner.Nomen.Name)), IO.lift(() => next().Map(text => Edits(owner, key, text, gesture)))).Map(unit)
                : IO.lift(() => next().Map(text => text.Match(
                    Some: value => Put(owner.CustomValues, key.Name, value),
                    None: () => Deleted(owner.CustomValues, key))))).Flatten().OnMainThread;
    }

    // --- [VALUES]

    private static string Text<T>(KeyedValues values, StoredValueKey<T> key) where T : notnull
        => key.Names.Choose(name => Conversions.Present(values.Get(name, ""))).Head.IfNone("");

    private static Fin<string> Written<T>(KeyedValues values, StoredValueKey<T> key, T value) where T : notnull
        => key.Parse(Text(values, key)).Bind(key.Replaceable).Bind(_ => key.Print(value));

    private static Fin<Option<string>> Edited<T>(KeyedValues values, StoredValueKey<T> key, Func<Option<T>, Fin<Option<T>>> edit) where T : notnull
        => key.Parse(Text(values, key)).Bind(stored => key.Edited(stored, edit)).Bind(next => next.Traverse(key.Print).As());

    private static Seq<DocumentEdit> Edits<T>(IDocumentObject owner, StoredValueKey<T> key, Option<string> next, Guid gesture) where T : notnull
        => next.Match(
            Some: text => StringComparer.Ordinal.Equals(owner.CustomValues.Get(key.Name, ""), text) ? []
                : Seq(DocumentEdit.SetCustomValue(owner, key.Name, values => values.Set(key.Name, text), gesture: gesture)),
            None: () => key.Names.Filter(owner.CustomValues.IsDefined).Map(name => DocumentEdit.SetCustomValue(owner, name, values => values.Delete(name), gesture: gesture)).Strict());

    private static Unit Put(KeyedValues values, string name, string text)
        => StringComparer.Ordinal.Equals(values.Get(name, ""), text) ? unit : fun(() => values.Set(name, text))();

    private static Unit Deleted<T>(KeyedValues values, StoredValueKey<T> key) where T : notnull => key.Names.Filter(values.IsDefined).Iter(values.Delete);

    private static HostEvent<Unit> Changes<T>(KeyedValues values, StoredValueKey<T> key) where T : notnull
        => (HostEvent.Of<KeyValueEventArgs>(handler => values.ValueChanged += handler, handler => values.ValueChanged -= handler)
            + HostEvent.Of<KeyValueEventArgs>(handler => values.ValueDeleted += handler, handler => values.ValueDeleted -= handler))
            .Choose(args => Conversions.Present(key.Names.Exists(name => StringComparer.InvariantCultureIgnoreCase.Equals(args.Key, name)), unit));
}
