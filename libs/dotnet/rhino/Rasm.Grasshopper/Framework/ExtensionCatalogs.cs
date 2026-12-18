using Eto.Drawing;
using Grasshopper2.Doc;
using Grasshopper2.Framework;
using Grasshopper2.Maths;
using Grasshopper2.Types.Functions;
using Grasshopper2.Undo;
using Rasm.Data.Files;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns;

namespace Rasm.Grasshopper.Framework;

// --- [OPERATIONS] ----------------------------------------------------------------------

public static class SnippetCatalog {

    // --- [EVENTS]

    public static HostEvent<Unit> SnippetsChanged { get; } = new(nameof(SnippetServer.SnippetsChanged), static deliver => Scopes.Acquired(IO.lift(() => {
        Atom<bool> live = Atom(value: true);
        void Handle(object? _, EventArgs __)
            => ignore(Try.lift(() => Conversions.Present(live.Value, unit).Iter(deliver))
                .Run().IfFail(static error => Session.Failed(error, nameof(SnippetServer.SnippetsChanged))));
        SnippetServer.SnippetsChanged += Handle;
        Action release = () => SnippetServer.SnippetsChanged -= Handle;
        return (Live: live, Release: release);
    }), static held => IO.lift(() => {
        held.Live.Swap(static _ => false);
        held.Release();
    })).Map(unit));

    // --- [QUERIES]

    public static IO<Seq<string>> Folders => IO.lift(static () => toSeq(SnippetServer.Folders).Strict()).OnMainThread;

    public static IO<Seq<Snippet>> Snippets => IO.lift(static () => toSeq(SnippetServer.Snippets).Strict()).OnMainThread;

    public static IO<Seq<Snippet>> UserSnippets => IO.lift(static () => toSeq(SnippetServer.UserSnippets).Strict()).OnMainThread;

    public static IO<int> UserCount => IO.lift(static () => SnippetServer.UserCount).OnMainThread;

    public static IO<Option<Snippet>> FindById(Guid id) => IO.lift(() => Optional(SnippetServer.FindById(id))).OnMainThread;

    public static IO<Seq<Snippet>> Search(Seq<string> queryFragments, int maxResults = 32)
        => IO.lift(() => Fault.Unless(maxResults > 0, RhinoReason.OutOfRange, maxResults).Map(_ => {
            string[] terms = [.. queryFragments.Filter(static term => !string.IsNullOrWhiteSpace(term))];
            if (terms.Length == 0)
                return Seq<Snippet>();

            MaximumSearchMultiple<object> results = new(maxResults);
            SnippetServer.Search(terms, results);
            return toSeq(results.Values.OfType<Snippet>()).Strict();
        })).OnMainThread;

    // --- [MUTATIONS]

    public static IO<Unit> AddFolder(FolderPath folder, bool isUser) {
        string path = folder.To();
        return Scopes.Acquired(
            IO.lift(() => {
                bool existed = toSeq(SnippetServer.Folders).Exists(existing => string.Equals(existing, path, StringComparison.OrdinalIgnoreCase));
                SnippetServer.AddFolder(path, isUser);
                return !existed;
            }).OnMainThread,
            added => when(added, IO.lift(() => ignore(SnippetServer.RemoveFolder(path))).OnMainThread).As()).Map(unit);
    }

    public static IO<Unit> Drop(Document document, Snippet snippet, PointF location, Option<ActionList> actions = default)
        => IO.lift(() => Fault.Unless(document.State is not (DocumentState.Closing or DocumentState.Closed), RhinoReason.Unavailable, document.Identity)
            .Map(_ => {
                document.Methods.DropSnippet(snippet, location, actions.ValueUnsafe());
                return unit;
            })).OnMainThread;

    public static IO<Unit> SaveInteractive(Document document)
        => HostLifecycle.Unattended.Bind(unattended => unattended
            ? IO.fail<Unit>(Fault.Of(RhinoReason.Unavailable, nameof(DocumentIO.SaveSnippet)))
            : IO.lift(() => Fault.Unless(document.State is not (DocumentState.Closing or DocumentState.Closed), RhinoReason.Unavailable, document.Identity)
                .Bind(_ => Fault.Unless(new DocumentIO(document).SaveSnippet(), RhinoReason.Declined, document.Identity))).OnMainThread);
}

public static class FunctionCatalog {

    // --- [QUERIES]

    public static IO<Seq<FunctionProxy>> Proxies => IO.lift(static () => toSeq(FunctionProxies.Proxies).Strict()).OnMainThread;

    public static IO<int> Count => IO.lift(static () => FunctionProxies.Count).OnMainThread;

    public static IO<bool> IsKnownId(Guid id) => IO.lift(() => FunctionProxies.IsKnownId(id)).OnMainThread;

    public static IO<Option<FunctionProxy>> FindById(Guid id) => IO.lift(() => Optional(FunctionProxies.FindById(id))).OnMainThread;

    public static IO<Option<FunctionProxy>> FindByType(Type functionType)
        => IO.lift(() => Optional(FunctionProxies.FindByType(functionType))).OnMainThread;

    public static IO<Option<FunctionProxy>> FindByType<TFunction>() where TFunction : Function
        => IO.lift(static () => Optional(FunctionProxies.FindByType(typeof(TFunction)))).OnMainThread;

    public static IO<Seq<FunctionProxy>> Search(string query, int maxResults = 32)
        => IO.lift(() => Fault.Unless(maxResults > 0, RhinoReason.OutOfRange, maxResults)
            .Map(_ => Conversions.Rows(FunctionProxies.Search(query, maxResults)))).OnMainThread;

    // --- [REGISTRATION]

    public static IO<Unit> Register<TFunction>(Plugin owner) where TFunction : Function
        => IO.lift(() => Fault.Unless(FunctionProxies.RegisterObject(typeof(TFunction), owner), RhinoReason.Declined, (typeof(TFunction), owner.Id)))
            .OnMainThread;
}
