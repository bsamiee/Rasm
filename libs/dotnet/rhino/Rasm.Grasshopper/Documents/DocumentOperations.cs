using System.Collections.Generic;
using System.Runtime.CompilerServices;
using Grasshopper2.Components.Standard;
using Grasshopper2.Data;
using Grasshopper2.Doc;
using Grasshopper2.UI;
using Grasshopper2.Undo;
using Rasm.Editing;
using Rasm.Grasshopper.Canvases;
using Rasm.Grasshopper.Components;
using Rasm.Grasshopper.Parameters;
using Rasm.RhinoCommon;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Settings;
using Rasm.RhinoCommon.Events;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.FileIO;

namespace Rasm.Grasshopper.Documents;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class DocumentOperations {
    private static readonly ConditionalWeakTable<Document, Document> s_editing = [];

    // --- [DOCUMENTS]

    extension(Document document) {
        internal IEnumerable<Document> ChildDocuments(bool selectedOnly = false)
            => (selectedOnly ? document.Objects.SelectedObjects : document.Objects.Forwards)
                .Select(static member => member switch {
                    Cluster cluster => cluster._innerDocument,
                    Chain chain => chain.InnerDocument,
                    _ => null,
                }).OfType<Document>();

        internal IEnumerable<Document> NestedDocuments(bool selectedOnly = false)
            => GraphSearch.Reach(Seq(document), parents => parents.Bind(parent => toSeq(parent.ChildDocuments(selectedOnly && parent == document)))).Strict();

        public IO<EditResult> Edit(VerbNoun name, params Seq<DocumentEdit> edits) => document.Edit(name, IO.pure(edits));

        public IO<EditResult> Edit(VerbNoun name, IO<Seq<DocumentEdit>> plan)
            => document.Exclusively(plan.OnMainThread.Bind(edits => IO.env.Bind(environment => EditResult.Performed(document, name, edits, environment).Uninterrupted)));

        public IO<T> Exclusively<T>(IO<T> body)
            => IO.lift(() => Fault.Unless(s_editing.TryAdd(document, document), RhinoReason.Taken, document.Identity))
                .Using(_ => IO.lift(() => Fault.Unless(document.State is not (DocumentState.Closing or DocumentState.Closed),
                    RhinoReason.Unavailable, document.Identity)).OnMainThread >> body, _ => IO.lift(() => ignore(s_editing.Remove(document))));

        internal IO<Option<EditResult>> ReplaceEdit(Option<EditResult> prior, VerbNoun name, Seq<DocumentEdit> edits)
            => document.Exclusively(IO.env.Bind(environment => prior.Fold(
                    EditResult.Performed(document, name, edits, environment, apart: true, replaced: prior.Bind(static held => held.Node)),
                    static (next, held) => held.Replace(next))
                .Map(static changed => Some(changed).Filter(static held => held.Node.IsSome)).Uninterrupted));

        public IO<bool> Undo()
            => document.Exclusively(IO.lift(() => document.Undo.FirstUndo is not null && fun(document.Undo.Undo)().Return(anything: true)).OnMainThread);

        public IO<bool> Redo()
            => document.Exclusively(IO.lift(() => document.Undo.FirstRedo is not null && fun(document.Undo.Redo)().Return(anything: true)).OnMainThread);

        public IO<Unit> ClearHistory() => document.Exclusively(IO.lift(document.Undo.Clear).OnMainThread);

        // --- [STORED_VALUES]

        public IO<Storage.Documents.Envelope<T, StoredValue>> Read<T>(StoredValueKey<T> key) where T : notnull
            => IO.lift(() => key.Read(document.CustomValues)).OnMainThread;

        public IO<Unit> Write<T>(StoredValueKey<T> key, T value) where T : notnull
            => IO.lift(() => key.Written(document.CustomValues, value).Map(next => key.Apply(document.CustomValues, next))).OnMainThread;

        public IO<Unit> Modify<T>(StoredValueKey<T> key, Func<Option<T>, Fin<Option<T>>> edit) where T : notnull
            => IO.lift(() => key.Edited(document.CustomValues, edit).Map(next => key.Apply(document.CustomValues, next))).OnMainThread;

        public IO<Unit> Remove<T>(StoredValueKey<T> key) where T : notnull => document.Modify(key, static _ => Option<T>.None);

        public HostEvent<Unit> Changed<T>(StoredValueKey<T> key) where T : notnull => key.Changes(document.CustomValues);

        // --- [RHINO]

        public IO<Unit> CopyFrom<T>(RhinoDoc rhino, DocumentData<T> data, StoredValueKey<T> key) where T : notnull, IEquatable<T>
            => from value in Held(rhino, data)
               from stored in document.Read(key)
               from written in unless(stored.Present.Exists(held => held.Equals(value)), document.Write(key, value)).As()
               select unit;

        public IO<Unit> CopyTo<T>(RhinoDoc rhino, DocumentData<T> data, StoredValueKey<T> key) where T : notnull, IEquatable<T>
            => document.Read(key).Bind(stored => stored.Present.Traverse(value => Held(rhino, data).Bind(held =>
                unless(held.Equals(value), data.Writable(rhino) >> data.Restore(rhino, value)).As())).As()).Map(unit);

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
                .Bind(static node => toSeq(Enumerable.Range(0, node.Record.Count)).Map(index =>
                    (Node: node, Action: GestureAction.Original(node.Record[index]))))
                .Strict()).OnMainThread;

        public IO<Unit> Restore(Node node) {
            void Replay() {
                if (history.FirstUndo is null)
                    history.FirstRedo = history.Root.Children.First(child => child == node || child.IsDescendantNode(node));
                history.Redo(node);
            }

            return history.Document.Exclusively(IO.lift(() => Fault.Unless(node == history.Root || history.Root.IsDescendantNode(node),
                RhinoReason.Missing, node).Map(_ => {
                    System.Action restore = node == history.FirstUndo ? history.Undo
                        : node.IsRoot || node.Record.State is Grasshopper2.Undo.State.Undo ? () => history.Undo(node) : Replay;
                    restore();
                    return unit;
                })).OnMainThread);
        }

        public IO<Unit> Withdraw(Node node)
            => history.Document.Exclusively(
                IO.lift(() => history.Root.IsDescendantNode(node)).Bind(held => when(held, IO.lift(() => history.Remove(node))).As()).OnMainThread);
    }

    // --- [OBJECTS]

    extension(IDocumentObject owner) {
        public IO<Storage.Documents.Envelope<T, StoredValue>> Read<T>(StoredValueKey<T> key) where T : notnull
            => IO.lift(() => key.Read(owner.CustomValues)).OnMainThread;

        public IO<Unit> Write<T>(StoredValueKey<T> key, T value, Option<VerbNoun> name = default, Guid gesture = default) where T : notnull
            => owner.Stored(key, () => key.Written(owner.CustomValues, value), name, gesture);

        public IO<Unit> Modify<T>(StoredValueKey<T> key, Func<Option<T>, Fin<Option<T>>> edit, Option<VerbNoun> name = default, Guid gesture = default) where T : notnull
            => owner.Stored(key, () => key.Edited(owner.CustomValues, edit), name, gesture);

        public IO<Unit> Remove<T>(StoredValueKey<T> key, Option<VerbNoun> name = default) where T : notnull => owner.Modify(key, static _ => Option<T>.None, name);

        public HostEvent<Unit> Changed<T>(StoredValueKey<T> key) where T : notnull => key.Changes(owner.CustomValues);

        public Preference<T> Setting<T>(StoredValueKey<T> key, T fallback, Nomen nomen) where T : notnull
            => Preference.Of(IO.lift(() => owner.Held(key, fallback)).OnMainThread,
                value => owner.Revise(key, fallback, _ => value, ("Set", nomen.Name)), Some(owner.Changed(key)));

        public Fin<StateSource<TState>> Source<TState>(Func<Port, Option<Site>>? focus = null) where TState : notnull => ObjectState.Of<TState>(owner, focus);

        internal T Held<T>(StoredValueKey<T> key, T fallback) where T : notnull
            => key.Read(owner.CustomValues).ToOption().Bind(static opened => opened.Present).IfNone(fallback);

        internal void Hold<T>(StoredValueKey<T> key, T value) where T : notnull => owner.CustomValues.Set(key.Name, key.Print(value).ThrowIfFail());

        internal IO<Unit> Revise<T>(StoredValueKey<T> key, T fallback, Func<T, Fin<T>> change, VerbNoun name, Guid gesture = default) where T : notnull
            => owner.Modify(key, stored => change(stored.IfNone(fallback)).Map(next => stored.IsNone && Conversions.Same(fallback, next) ? Option<T>.None : next), name, gesture);

        private IO<Unit> Stored<T>(StoredValueKey<T> key, Func<Fin<Option<string>>> next, Option<VerbNoun> name, Guid gesture) where T : notnull
            => IO.lift(() => owner.Document is { } document
                ? document.Edit(name.IfNone(() => ("Set", owner.Nomen.Name)), IO.lift(() => next().Map(text => Edits(owner, key, text, gesture)))).Map(unit)
                : IO.lift(() => next().Map(text => key.Apply(owner.CustomValues, text)))).Flatten().OnMainThread;
    }

    // --- [DEPENDENCIES]

    extension(DocumentDependencies dependencies) {
        public IO<DependencyData> Resolve(IDocumentObject origin, Solution solution, FilePath file, string name)
            => IO.lift(() => Try.lift(() => dependencies.ResolveDependency(origin, solution, file.To(), name)).Run()
                .MapFail(error => error.HasException<DependencyNotFoundException>()
                    ? Fault.Of(RhinoReason.Missing, (file, name), inner: error)
                    : Fault.Of(RhinoReason.Unreadable, (file, name), inner: error))).OnMainThread;
    }

    // --- [STORAGE]

    private static IO<T> Held<T>(RhinoDoc rhino, DocumentData<T> data) where T : notnull, IEquatable<T>
        => use(static () => new FileWriteOptions()).Bind(options => data.Held(rhino, options)).Bracket().OnMainThread;

    private static Seq<DocumentEdit> Edits<T>(IDocumentObject owner, StoredValueKey<T> key, Option<string> next, Guid gesture) where T : notnull
        => next.Match(
            Some: text => StringComparer.Ordinal.Equals(owner.CustomValues.Get(key.Name, ""), text) ? []
                : Seq(DocumentEdit.SetCustomValue(owner, key.Name, values => values.Set(key.Name, text), gesture: gesture)),
            None: () => key.Names.Filter(owner.CustomValues.IsDefined).Map(name => DocumentEdit.SetCustomValue(owner, name, values => values.Delete(name), gesture: gesture)).Strict());
}
