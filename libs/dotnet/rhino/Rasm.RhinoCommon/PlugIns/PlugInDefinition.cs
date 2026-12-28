using Microsoft.VisualStudio.Threading;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Display.Modes;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Attachments;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Files;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.PlugIns.Licenses;
using Rasm.RhinoCommon.Render.PostEffects;
using Rasm.RhinoCommon.Settings;
using Rasm.RhinoCommon.Toolbars;
using Rasm.RhinoCommon.UI.Views;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.PlugIns;
using Rhino.Render;
using Rhino.Runtime;

namespace Rasm.RhinoCommon.PlugIns;

// --- [TYPES] ---------------------------------------------------------------------------

public sealed record ComputeEndpoint(string Path, Type Type) {
    internal static IO<Unit> Register(Seq<ComputeEndpoint> endpoints)
        => unless(endpoints.IsEmpty,
            from installed in IO.lift(static () => HostUtils.GetCustomComputeEndpoints().ToLookup(static row => row.Item1, static row => row.Item2, StringComparer.Ordinal))
            from requested in IO.lift(Conversions.Unique(toSeq(endpoints.Distinct()).Strict(), static endpoint => endpoint.Path, StringComparer.Ordinal))
            from free in IO.lift(requested.Traverse(endpoint => Fault.Unless(
                installed[endpoint.Path].All(type => type == endpoint.Type), RhinoReason.Taken, endpoint)).As())
            from registered in IO.lift(() => requested.Filter(endpoint => !installed.Contains(endpoint.Path))
                .Iter(static endpoint => HostUtils.RegisterComputeEndpoint(endpoint.Path, endpoint.Type)))
            select unit).As();
}

public sealed record DocumentBinding(HeadlessSources Sources, Func<RhinoDoc, IO<Unit>> Attach);

public sealed record DocumentSlot<T>(Guid Key) where T : notnull {
    private closed record Entry(long Epoch) {
        public sealed record Empty(long Epoch) : Entry(Epoch);

        public sealed record Present(long Epoch, T Value) : Entry(Epoch);

        public sealed record Pending(long Epoch, AsyncManualResetEvent Ready) : Entry(Epoch);
    }

    private Ref<Entry> Cell(RhinoDoc doc) => doc.RuntimeData.GetValue(this, static _ => Ref<Entry>(new Entry.Empty(0)));

    private static Entry.Present Publish(Ref<Entry> cell, T value) {
        (Entry Prior, Entry.Present Next) changed = atomic(() => {
            Entry prior = cell.Value;
            Entry.Present next = new(prior.Epoch + 1, value);
            _ = cell.Swap(_ => next);
            return (prior, next);
        });
        (changed.Prior as Entry.Pending)?.Ready.Set();
        return changed.Next;
    }

    public IO<Option<T>> Read(RhinoDoc doc)
        => IO.lift(() => Optional(doc.RuntimeData.TryGetValue<Ref<Entry>>(this)).Bind(static cell => cell.Value switch {
            Entry.Present { Value: var value } => Some(value),
            Entry.Empty or Entry.Pending => None,
        })).OnMainThread;

    public IO<Unit> Write(RhinoDoc doc, T value) => IO.lift(() => ignore(Publish(Cell(doc), value))).OnMainThread;

    public IO<bool> Remove(RhinoDoc doc)
        => IO.lift(() => Optional(doc.RuntimeData.TryGetValue<Ref<Entry>>(this)).Exists(static cell =>
            atomic(() => cell.Value switch {
                Entry.Present { Epoch: var epoch } => cell.Swap(_ => new Entry.Empty(epoch + 1)) is Entry.Empty,
                Entry.Empty or Entry.Pending => false,
            }))).OnMainThread;

    public IO<T> GetOrAdd(RhinoDoc doc, IO<T> create)
        => IO.lift(() => {
            Ref<Entry> cell = Cell(doc);
            return (Cell: cell, Step: atomic<(Entry Entry, bool Creator)>(() => cell.Value switch {
                Entry.Present present => (present, false),
                Entry.Pending pending => (pending, false),
                Entry.Empty { Epoch: var epoch } => (cell.Swap(_ => new Entry.Pending(epoch + 1, new AsyncManualResetEvent(initialState: false))), true),
            }));
        }).OnMainThread.Bind(plan => plan.Step switch {
            (Entry.Present { Value: var value }, _) => IO.pure(value),
            (Entry.Pending { Ready: var ready }, false) => Session.Waited(token => ready.WaitAsync(token).ToUnit()) >> IO.lift(() => GetOrAdd(doc, create)).Flatten(),
            (Entry.Pending pending, true) => Load(plan.Cell, pending, create),
            (Entry.Empty, _) => IO.lift(() => GetOrAdd(doc, create)).Flatten(),
        });

    private static IO<T> Load(Ref<Entry> cell, Entry.Pending pending, IO<T> create)
        => create.Bind(value => IO.lift(() => atomic(() => cell.Value switch {
            Entry.Pending held when ReferenceEquals(held, pending) => ignore(cell.Swap(_ => new Entry.Present(held.Epoch + 1, value))).Return(value),
            Entry.Present newer => newer.Value,
            Entry.Empty or Entry.Pending => value,
        })))
            .Ensuring(result => IO.lift(() => {
                if (result.IsFail)
                    _ = atomic(() => ReferenceEquals(cell.Value, pending)
                        ? cell.Swap(_ => new Entry.Empty(pending.Epoch + 1))
                        : cell.Value);
                pending.Ready.Set();
            }));

    public IO<T> Hold(RhinoDoc doc, IO<T> create)
        => create.Bind(value => Scopes.Acquired(
            IO.lift(() => {
                Ref<Entry> cell = Cell(doc);
                return (Cell: cell, Held: Publish(cell, value));
            }).OnMainThread,
            static acquired => IO.lift(() => ignore(atomic(() =>
                ReferenceEquals(acquired.Cell.Value, acquired.Held)
                && acquired.Cell.Swap(held => new Entry.Empty(held.Epoch + 1)) is Entry.Empty))).OnMainThread)
            .Map(static acquired => acquired.Held.Value)).OnMainThread;
}

public sealed record PlugInDefinition {
    public Option<CommandPresentation> Presentation { get; init; }
    public Option<PlugInLoadTime> LoadTime { get; init; }
    public Option<LicenseDefinition> License { get; init; }
    public Seq<PlugInReference> Dependencies { get; init; }
    public Seq<OutputFolder> AssemblyFolders { get; init; }
    public Seq<CommandDefinition> Commands { get; init; }
    public Seq<HostView> Views { get; init; }
    public Seq<Registration> Registered { get; init; }
    public Option<RuiFile> Toolbars { get; init; }
    public Option<DisplayModeSpec> Modes { get; init; }
    public Seq<RhinoTheme> Themes { get; init; }
    public Func<Scheme, SchemeDefinition> Schemes { get; init; } = static _ => new();
    public Seq<string> Instrumentation { get; init; }
    public Seq<IO<Unit>> Load { get; init; }
    public Seq<IO<Unit>> Started { get; init; }
    public Seq<DocumentBinding> Documents { get; init; }
    public Seq<IO<Unit>> Stopping { get; init; }
    public Option<Func<PlugIn.UnknownUserDataEventArgs, IO<Unit>>> UnknownUserData { get; init; }
    public Option<Func<RenderTexture, bool>> IsTextureSupported { get; init; }
    public Seq<ComputeEndpoint> Endpoints { get; init; }
    public Seq<DocumentFrame> Frames { get; init; }
    public Seq<ChunkFrame> Chunks { get; init; }
    public Option<HelpTopic> Help { get; init; }
    public Option<Func<nint, IO<Unit>>> HelpWindow { get; init; }
    public Option<object> Published { get; init; }

    public IO<Unit> Apply(Seq<Registration> registered)
        => from valid in IO.lift(() => Fault.Unless(Frames.IsEmpty || Chunks.IsEmpty, RhinoReason.Invalid, nameof(Chunks)))
           from session in IO.lift(static () => Session.Current)
           from plugIn in IO.lift(session.PlugIn)
           let body = session.Assembly
           from dependencies in InstalledPlugIns.Load(Dependencies)
           let root = HostLifecycle.PackageFolder().ToOption() || FilePath.From(body.Location).ToOption().Map(static file => file.Folder)
           from folders in AssemblyFolders.MapM(folder => IO.lift(folder switch {
               OutputFolder.Absolute { Folder: var absolute } => absolute,
               OutputFolder.BesideDocument { Segments: var segments } => root
                   .ToFin(Fault.Of(RhinoReason.Missing, folder))
                   .Bind(baseFolder => FolderPath.From(Path.Join([baseFolder.To(), .. segments.Map(static segment => segment.To())]))),
           }))
           from searched in IO.lift(() => toSeq(folders.Distinct()).Iter(static folder => AssemblyResolver.AddSearchFolder(folder.To())))
           from scanned in Registrations.Register(plugIn, registered + Registered)
           from endpoints in ComputeEndpoint.Register(Endpoints)
           from commands in CommandDefinition.Register(session, plugIn, Commands)
           from views in ViewCatalog.Load(new ViewCatalog(Views) { Help = Help })
           from toolbars in Toolbars.Filter(static file => !file.Menus.IsEmpty || !file.Extensions.IsEmpty).Traverse(static file => file.Register).As()
           from effects in when((registered + Registered).Exists(static registration => registration is Registration.Scan { Scanner: var scanner } && scanner == Scanner.Effects), EffectList.Following).As()
           from modes in Modes.Traverse(DisplayModes.Declared).As()
           from themes in when(!Themes.IsEmpty, RhinoTheme.Following(Themes)).As()
           from scheme in Scheme.Active
           from schemes in Schemes(scheme).Applied(scheme, body)
           from loaded in Load.IterM(identity).Scoped()
           from documents in Documents.IterM(static binding => DocumentEvents.Each(binding.Attach, binding.Sources)).Scoped()
           from unknown in UnknownUserData.Traverse(static handler => HostLifecycle.UnknownUserData.Within(handler)).As().Scoped()
           from started in unless(Started.IsEmpty, HostLifecycle.WhenInitialized(Started.IterM(identity))).As()
           select unit;
}
