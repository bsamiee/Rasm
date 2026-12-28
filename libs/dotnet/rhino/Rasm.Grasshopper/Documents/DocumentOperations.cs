using System.ComponentModel;
using System.Runtime.CompilerServices;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.UI;
using Grasshopper2.Undo;
using Rasm.Editing;
using Rasm.Grasshopper.Canvases;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Parameters;
using Rasm.Grasshopper.Solutions;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.Settings;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.FileIO;
using static Rasm.Traversals.Effects;

namespace Rasm.Grasshopper.Documents;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DocumentOperations {
    private static readonly ConditionalWeakTable<Document, SemaphoreSlim> s_editing = [];

    // --- [DOCUMENTS]

    extension(Document document) {
        public IO<EditResult> Edit(VerbNoun name, params Seq<DocumentEdit> edits) => document.Edit(name, IO.pure(edits));

        public IO<EditResult> Edit(VerbNoun name, IO<Seq<DocumentEdit>> plan)
            => document.Exclusively(plan.OnMainThread.Bind(edits => IO.env.Bind(environment => EditTransaction.Performed(document, name, edits, environment).Uninterrupted)));

        public IO<T> Exclusively<T>(IO<T> body)
            => (from entered in Scopes.Acquired(IO.lift(() => {
                SemaphoreSlim gate = s_editing.GetValue(document, static _ => new SemaphoreSlim(1));
                return Fault.Unless(gate.Wait(0, CancellationToken.None), RhinoReason.Taken, document.Identity).Map(_ => gate);
            }), static gate => IO.lift(() => ignore(gate.Release())))
                from ready in IO.lift(() => Fault.Unless(document.State is not (DocumentState.Closing or DocumentState.Closed),
                    RhinoReason.Unavailable, document.Identity)).OnMainThread
                from result in body
                select result).Bracket();

        internal IO<Option<EditResult>> ReplaceEdit(Option<EditResult> prior, VerbNoun name, Seq<DocumentEdit> edits) {
            History history = document.Undo;
            IO<Unit> Suspend(EditResult held)
                => Scopes.Acquired(held.Rewind.Bind(undone => IO.lift(Fault.Unless(undone, RhinoReason.Mismatched, document.Identity))),
                    _ => IO.lift(() => Fault.Unless(held.Node.Exists(node => node == history.FirstRedo), RhinoReason.Mismatched, document.Identity)
                        .Map(_ => fun(history.Redo)())).OnMainThread);

            return document.Exclusively(IO.env.Bind(environment => prior.Traverse(Suspend).As()
                .Bind(_ => EditTransaction.Performed(document, name, edits, environment, apart: true)).BracketFail().Map(changed => {
                    _ = prior.Bind(static held => held.Node).Iter(history.Remove);
                    return Some(changed).Filter(static held => held.Node.IsSome);
                }).OnMainThread.Uninterrupted));
        }

        public IO<bool> Undo()
            => document.Exclusively(IO.lift(() => document.Undo.FirstUndo is not null && fun(document.Undo.Undo)().Return(anything: true)).OnMainThread);

        public IO<bool> Redo()
            => document.Exclusively(IO.lift(() => document.Undo.FirstRedo is not null && fun(document.Undo.Redo)().Return(anything: true)).OnMainThread);

        public IO<Unit> ClearHistory() => document.Exclusively(IO.lift(document.Undo.Clear).OnMainThread);

        // --- [VALUES]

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

        // --- [RHINO]

        public IO<Unit> CopyFrom<T>(RhinoDoc rhino, DocumentData<T> data, StoredValueKey<T> key) where T : notnull, IEquatable<T>
            => from value in Held(rhino, data)
               from stored in document.Read(key)
               from written in unless(stored.Present.Exists(held => held.Equals(value)), document.Write(key, value)).As()
               select unit;

        public IO<Unit> CopyTo<T>(RhinoDoc rhino, DocumentData<T> data, StoredValueKey<T> key) where T : notnull, IEquatable<T>
            => document.Read(key).Bind(stored => stored.Present.Traverse(value => Held(rhino, data).Bind(held =>
                unless(held.Equals(value), data.Writable(rhino) >> data.Restore(rhino, value)).As())).As()).Map(unit);

        [Description("Keeps a value the same in both documents. Where both changed in one turn of the main loop, the later change is copied")]
        public IO<Unit> Follow<T>(RhinoDoc rhino, DocumentData<T> data, StoredValueKey<T> key, Option<HostEvent<Unit>> rhinoChanged = default) where T : notnull, IEquatable<T>
            => IO.lift(static () => Ref(Option<Owned<Unit>>.None)).Bind(slot => Scopes.Replace(slot,
                from post in MainLoop.Mailbox<Unit, IO<Unit>>(static copies => copies.Find(unit).IfNone(unitIO))
                from closing in (DocumentEvents.Closing.In(rhino).Signal() + HostEvent.Of<DocumentStateEventArgs>(
                        handler => document.StateChanged += handler, handler => document.StateChanged -= handler)
                    .Choose(static args => Conversions.Present(args.NewState is DocumentState.Closing or DocumentState.Closed, unit))).Within(_ => Scopes.Clear(slot))
                from pulled in rhinoChanged.IfNone(() => DocumentEvents.Opened.In(rhino).Signal() + DocumentEvents.PropertiesChanged.In(rhino).Signal() + DocumentEvents.UndoRedone.In(rhino).Signal())
                    .Within(_ => post(unit, document.CopyFrom(rhino, data, key)))
                from pushed in document.Changed(key).Within(_ => post(unit, document.CopyTo(rhino, data, key)))
                select unit)).OnMainThread;
    }

    // --- [HISTORY]

    extension(History history) {
        public HostEvent<Unit> Changed
            => HostEvent.Of<UndoEventArgs>(handler => history.Modified += handler, handler => history.Modified -= handler).Signal()
                + HostEvent.Of<UndoEventArgs>(handler => history.Undone += handler, handler => history.Undone -= handler).Signal()
                + HostEvent.Of<UndoEventArgs>(handler => history.Redone += handler, handler => history.Redone -= handler).Signal();

        public IO<Seq<(Node Node, Grasshopper2.Undo.Action Action)>> Actions
            => IO.lift(() => (toSeq(history.CentralUndoSequence) + toSeq(history.CentralRedoSequence))
                .Bind(static node => LanguageExt.Seq.repeat(node, node.Record.Count))
                .Zip(toSeq(history.UndoActions) + toSeq(history.RedoActions), static (node, action) => (Node: node, Action: action))
                .Strict()).OnMainThread;

        public IO<Unit> Restore(Node node)
            => history.Document.Exclusively(IO.lift(() => Fault.Unless(node == history.Root || history.Root.IsDescendantNode(node),
                RhinoReason.Missing, node).Map(_ => {
                    Action<Node> move = node.IsRoot || node.Record.State is Grasshopper2.Undo.State.Undo ? history.Undo : history.Redo;
                    move(node);
                    return unit;
                })).OnMainThread);

        public IO<Unit> Withdraw(Node node)
            => history.Document.Exclusively(
                IO.lift(() => history.Root.IsDescendantNode(node)).Bind(held => when(held, IO.lift(() => history.Remove(node))).As()).OnMainThread);
    }

    // --- [OBJECTS]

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

    // --- [DEPENDENCIES]

    extension(DocumentDependencies dependencies) {
        public IO<DependencyData> Resolve(IDocumentObject origin, Solution solution, FilePath file, string name)
            => IO.lift(() => Try.lift(() => dependencies.ResolveDependency(origin, solution, file.To(), name)).Run()
                .MapFail(error => error.HasException<DependencyNotFoundException>()
                    ? Fault.Of(RhinoReason.Missing, (file, name), inner: error)
                    : Fault.Of(RhinoReason.Unreadable, (file, name), inner: error))).OnMainThread;
    }

    // --- [VALUES]

    private static IO<T> Held<T>(RhinoDoc rhino, DocumentData<T> data) where T : notnull, IEquatable<T>
        => use(static () => new FileWriteOptions()).Bind(options => data.Held(rhino, options)).Bracket().OnMainThread;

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
