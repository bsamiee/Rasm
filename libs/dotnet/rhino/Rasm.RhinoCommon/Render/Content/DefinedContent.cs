using System.Collections.Generic;
using System.Drawing;
using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization.Metadata;
using Rasm.Editing;
using Rasm.RhinoCommon.Bindings;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Events;
using Rasm.RhinoCommon.PlugIns;
using Rasm.RhinoCommon.PlugIns.Commands;
using Rasm.RhinoCommon.PlugIns.HostViews;
using Rasm.Storage.Files;
using Rasm.Traversals;
using Rhino;
using Rhino.Commands;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.Render.Fields;
using Rhino.UI;
using Rhino.UI.Controls;
using Rhino.UI.Controls.DataSource;

namespace Rasm.RhinoCommon.Render.Content;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IDefinedContent<TState> where TState : notnull {
    public ContentBinding<TState> Binding { get; }
}

public sealed record ContentDefinition<TState>(string Caption, string Help, TState Default) where TState : notnull {
    public Option<IconResource> Icon { get; init; }
    public Option<Func<TState, TState, TState>> Context { get; init; }
    public Seq<ContentField<TState>> Fields { get; init; }
    public Seq<string> Sections { get; init; }
    public Seq<Func<RowScope, IO<Mounted>>> Form { get; init; }
    public Option<Func<Guid, string, bool>> AcceptsChild { get; init; }
    public Option<Func<Guid, bool>> Compatible { get; init; }
    public Option<IO<bool>> Defaults { get; init; }
    public Option<Func<RenderContent, TState, IO<Seq<string>>>> Embedded { get; init; }
}

public static class ContentDefinition {
    public static StateSource<TState> Selected<TState>(RowScope scope) where TState : notnull {
        return StateSource.Of(
            Held<TState>(scope).Bind(static held => IO.lift(() => held.Traverse(static defined => defined.Read()).As()).OnMainThread),
            (HostEvent.Of<RenderContentChangedEventArgs>(static h => RenderContent.ContentChanged += h, static h => RenderContent.ContentChanged -= h).Choose(args => Shown(args.Content))
                + HostEvent.Of<RenderContentFieldChangedEventArgs>(static h => RenderContent.ContentFieldChanged += h, static h => RenderContent.ContentFieldChanged -= h)
                    .Choose(args => Shown(args.Content))).Feed,
            commit => {
                IO<Unit> edit = Held<TState>(scope).Bind(held => held.IterM(defined => defined.Change(commit.Change).Map(unit)));
                return scope.Document.Match(Some: doc => Commits.Commit(doc, commit.Name, edit).Map(unit), None: () => edit);
            });

        Option<Unit> Shown(RenderContent? content)
            => Conversions.Present(content is IDefinedContent<TState> && scope.Document.ForAll(doc => content.DocumentAssoc?.RuntimeSerialNumber == doc.RuntimeSerialNumber), unit);
    }

    private static IO<Seq<ContentBinding<TState>>> Held<TState>(RowScope scope) where TState : notnull
        => scope.Contents.Match(
            Some: static selected => selected.Map(static contents => contents.Choose(static content => Optional((content as IDefinedContent<TState>)?.Binding)).Strict()),
            None: () => IO.fail<Seq<ContentBinding<TState>>>(Fault.Of(RhinoReason.Mismatched, scope.Identity)));
}

public sealed class ContentBinding<TState>(RenderContent content, ContentDefinition<TState> definition) where TState : notnull {
    private readonly Seq<(Field Field, ContentField<TState> Row)> _fields = Session.Run(Bound(content, definition)).ThrowIfFail();
    private readonly Atom<TState> _context = Atom(definition.Default);

    private static IO<Seq<(Field Field, ContentField<TState> Row)>> Bound(RenderContent content, ContentDefinition<TState> definition)
        => (from dynamic in when(
                definition.Fields.Exists(static row => row.Limits.IsSome),
                Scopes.Acquired(IO.lift(() => content.BeginCreateDynamicFields(automatic: false)), _ => IO.lift(content.EndCreateDynamicFields))).As()
            from bound in IO.lift(() => definition.Fields.Traverse(row => row
                .Bind(row, content, Conversions.Unset(row.Prompt.Map(static prompt => LocalText.Of(prompt).Local)), definition.Default)
                .Map(field => (Field: field, Row: row))).As())
            from attached in IO.lift(() => bound.Iter(held => content.BindParameterToField(held.Field.Name, held.Field, RenderContent.ChangeContexts.UI)))
            select bound).Bracket();

    public TState State
        => Read().IfFail(error => Session.Failed(error, definition.Caption).Return(definition.Default));

    public Fin<TState> Read()
        => _fields.FoldM(_context.Value, static (state, bound) => bound.Row.Read(bound.Field, state)).As().Map(state => Retain(state).Return(state));

    public Unit Retain(TState state) => definition.Context.Iter(context => ignore(_context.Swap(held => context(held, state))));

    public void CopyContextTo(ContentBinding<TState> copy) {
        TState current = _context.Value;
        _ = copy._context.Swap(_ => current);
    }

    public IO<RenderContent> Change(Func<TState, Fin<TState>> change)
        => (from current in IO.lift(Read)
            from next in IO.lift(() => change(current))
            let changes = _fields.Map(bound => (Name: bound.Row.Key, Value: bound.Row.Value(next), Held: bound.Row.Value(current)))
                .Filter(static row => !Equals(row.Value, row.Held)).Map(static row => (row.Name, row.Value)).Strict()
            from written in Contents.Write(content, changes)
            from retained in IO.lift(() => Retain(next))
            from refreshed in when(changes.IsEmpty && definition.Context.IsSome && !EqualityComparer<TState>.Default.Equals(current, next), Contents.Refresh(content)).As()
            select written).OnMainThread;

    internal string TypeName => LocalText.Of(definition.Caption).Local;

    internal string TypeDescription => LocalText.Of(definition.Help).Local;

    internal IEnumerable<string> FilesToEmbed
        => _fields.Filter(static bound => bound.Row.File).Choose(static bound => Conversions.Present(bound.Field.GetValue<string>()))
            + definition.Embedded.Map(files => Session.Run(files(content, State)).IfFail(static _ => Seq<string>())).IfNone([]);

    internal bool Icon(Size size, out Bitmap? bitmap)
        => (bitmap = definition.Icon.Bind(icon => Session.Run(Icons.Raster(icon, size)).ToOption()).ValueUnsafe()) is not null;

    internal Unit Sections()
        => ignore(Session.Run(definition.Form.IsEmpty ? Automatic : Calls.Accepted(() => content.AddUserInterfaceSection(new DefinedContentSection(new ContentSection(
            new HostView.Section {
                Identity = content.GetType(), Presentation = new CommandPresentation(definition.Caption) { Help = definition.Help }, Children = definition.Form,
            },
            new ContentScope(RenderContentKind.Material | RenderContentKind.Environment | RenderContentKind.Texture) { Types = [content.TypeId] }))))));

    private IO<Unit> Automatic
        => Calls.Each(toSeq(definition.Fields.Filter(static row => row.Prompt.IsSome).Map(static row => row.Section).Distinct())
            .Map(section => Calls.Accepted(() => content.AddAutomaticUserInterfaceSection(
                definition.Sections.At(section).Map(static caption => LocalText.Of(caption).Local).IfNone(TypeName), section)))).Map(static _ => unit);

    internal Option<bool> AcceptsChild(Guid type, string slot) => definition.AcceptsChild.Map(accepts => Session.Run(IO.lift(() => accepts(type, slot))).IfFail(alternative: false));

    internal Option<bool> Compatible(Guid engine) => definition.Compatible.Map(compatible => Session.Run(IO.lift(() => compatible(engine))).IfFail(alternative: false));

    internal bool Defaults() => Session.Run(definition.Defaults.IfNone(IO.pure(value: true))).IfFail(alternative: false);

    internal Option<string> SlotName(RenderMaterial.StandardChildSlots slot) => definition.Fields.Find(field => field.Slot == Some(slot)).Map(static field => field.Key);

    internal string[] Excluded(string[] names) => [.. names, .. definition.Fields.Filter(static field => !field.Hashed).Map(static field => field.Key)];
}

public abstract class DefinedMaterial<TSelf, TState> : RenderMaterial, IDefinedContent<TState>
    where TSelf : DefinedMaterial<TSelf, TState>, IDefined<ContentDefinition<TState>> where TState : notnull {
    protected DefinedMaterial() => Binding = new(this, TSelf.Definition);

    public ContentBinding<TState> Binding { get; }

    protected virtual uint Revision => 0u;

    protected abstract IO<Unit> Simulated(TState state, Material simulation, RenderTexture.TextureGeneration generation);

    public sealed override string TypeName => Binding.TypeName;

    public sealed override string TypeDescription => Binding.TypeDescription;

    public sealed override IEnumerable<string> FilesToEmbed => Binding.FilesToEmbed;

    public sealed override bool VirtualIcon(Size size, out Bitmap? bitmap) => Binding.Icon(size, out bitmap);

    protected sealed override void OnAddUserInterfaceSections() => Binding.Sections();

    public sealed override bool IsContentTypeAcceptableAsChild(Guid type, string childSlotName)
        => Binding.AcceptsChild(type, childSlotName).IfNone(() => base.IsContentTypeAcceptableAsChild(type, childSlotName));

    public sealed override bool IsCompatible(Guid renderEngineId) => Binding.Compatible(renderEngineId).IfNone(() => base.IsCompatible(renderEngineId));

    protected sealed override bool OnGetDefaultsInteractive() => Binding.Defaults();

    protected sealed override uint CalculateRenderHash2(CrcRenderHashFlags flags, string[] excludeParameterNames)
        => base.CalculateRenderHash2(flags, Binding.Excluded(excludeParameterNames)) ^ Revision;

    public sealed override string TextureChildSlotName(StandardChildSlots slot) => Binding.SlotName(slot).IfNone(() => base.TextureChildSlotName(slot));

    public sealed override void SimulateMaterial(ref Material simulation, RenderTexture.TextureGeneration tg) {
        base.SimulateMaterial(ref simulation, tg);
        _ = Session.Run(Simulated(Binding.State, simulation, tg));
    }
}

public abstract class DefinedTexture<TSelf, TState> : RenderTexture, IDefinedContent<TState>
    where TSelf : DefinedTexture<TSelf, TState>, IDefined<ContentDefinition<TState>> where TState : notnull {
    protected DefinedTexture() => Binding = new(this, TSelf.Definition);

    public ContentBinding<TState> Binding { get; }

    protected abstract Color4f Sample(TState state, Point3d uvw, Vector3d duvwdx, Vector3d duvwdy, TextureEvaluatorFlags flags);

    public sealed override string TypeName => Binding.TypeName;

    public sealed override string TypeDescription => Binding.TypeDescription;

    public sealed override IEnumerable<string> FilesToEmbed => Binding.FilesToEmbed;

    public sealed override bool VirtualIcon(Size size, out Bitmap? bitmap) => Binding.Icon(size, out bitmap);

    protected sealed override void OnAddUserInterfaceSections() => Binding.Sections();

    public sealed override bool IsContentTypeAcceptableAsChild(Guid type, string childSlotName)
        => Binding.AcceptsChild(type, childSlotName).IfNone(() => base.IsContentTypeAcceptableAsChild(type, childSlotName));

    public sealed override bool IsCompatible(Guid renderEngineId) => Binding.Compatible(renderEngineId).IfNone(() => base.IsCompatible(renderEngineId));

    protected sealed override bool OnGetDefaultsInteractive() => Binding.Defaults();

    protected sealed override uint CalculateRenderHash2(CrcRenderHashFlags flags, string[] excludeParameterNames) => base.CalculateRenderHash2(flags, Binding.Excluded(excludeParameterNames));

    public sealed override TextureEvaluator CreateEvaluator(TextureEvaluatorFlags evaluatorFlags)
        => new Evaluator(evaluatorFlags, this, Binding.State, (evaluatorFlags.HasFlag(TextureEvaluatorFlags.DisableLocalMapping), LocalMappingTransform) switch {
            (false, { IsIdentity: false } local) => local,
            _ => null,
        });

    private sealed class Evaluator(TextureEvaluatorFlags flags, DefinedTexture<TSelf, TState> texture, TState state, Transform? mapping) : TextureEvaluator(flags) {
        private readonly TextureEvaluatorFlags _flags = flags;

        public override Color4f GetColor(Point3d uvw, Vector3d duvwdx, Vector3d duvwdy)
            => mapping is { } local ? texture.Sample(state, local * uvw, local * duvwdx, local * duvwdy, _flags) : texture.Sample(state, uvw, duvwdx, duvwdy, _flags);
    }
}

public abstract class DefinedEnvironment<TSelf, TState> : RenderEnvironment, IDefinedContent<TState>
    where TSelf : DefinedEnvironment<TSelf, TState>, IDefined<ContentDefinition<TState>> where TState : notnull {
    protected DefinedEnvironment() => Binding = new(this, TSelf.Definition);

    public ContentBinding<TState> Binding { get; }

    protected abstract IO<Unit> Simulated(TState state, SimulatedEnvironment simulation, bool isForDataOnly);

    public sealed override string TypeName => Binding.TypeName;

    public sealed override string TypeDescription => Binding.TypeDescription;

    public sealed override IEnumerable<string> FilesToEmbed => Binding.FilesToEmbed;

    public sealed override bool VirtualIcon(Size size, out Bitmap? bitmap) => Binding.Icon(size, out bitmap);

    protected sealed override void OnAddUserInterfaceSections() => Binding.Sections();

    public sealed override bool IsContentTypeAcceptableAsChild(Guid type, string childSlotName)
        => Binding.AcceptsChild(type, childSlotName).IfNone(() => base.IsContentTypeAcceptableAsChild(type, childSlotName));

    public sealed override bool IsCompatible(Guid renderEngineId) => Binding.Compatible(renderEngineId).IfNone(() => base.IsCompatible(renderEngineId));

    protected sealed override bool OnGetDefaultsInteractive() => Binding.Defaults();

    protected sealed override uint CalculateRenderHash2(CrcRenderHashFlags flags, string[] excludeParameterNames) => base.CalculateRenderHash2(flags, Binding.Excluded(excludeParameterNames));

    public sealed override void SimulateEnvironment(ref SimulatedEnvironment simulation, bool isForDataOnly) {
        base.SimulateEnvironment(ref simulation, isForDataOnly);
        _ = Session.Run(Simulated(Binding.State, simulation, isForDataOnly));
    }
}

public sealed record ContentScope(RenderContentKind Kinds) {
    public Seq<Guid> Types { get; init; }

    public bool Covers(RenderContent content) => Contents.Covers(Kinds, content) && (Types.IsEmpty || Types.Exists(type => type == content.TypeId));

    internal bool Covers(Seq<RenderContent> selected) => !selected.IsEmpty && selected.ForAll(Covers);
}

public sealed record ContentSection(HostView.Section View, ContentScope Scope) {
    public IO<Unit> Registered
        => when(View.Presentation.Platforms.IsCurrent,
            HostEvent.Of<AddCustomUISectionsEventArgs>(static h => AddCustomUISections.OnAddCustomUISections += h, static h => AddCustomUISections.OnAddCustomUISections -= h)
                .Within(args => IO.lift(() => { args.ExpandableContentUI.AddSection(new DefinedContentSection(this)); }))).As();
}

file sealed class DefinedContentSection : EtoContentUISection3, ICollapsibleSection {
    private readonly ContentSection _section;
    private readonly HostedSection _hosted;

    internal DefinedContentSection(ContentSection section) {
        _section = section;
        _hosted = new HostedSection(this, section.View,
            Selected.Map(selected => new RowScope(section.View.Identity, selected.Head.Bind(static content => Optional(content.DocumentAssoc))) { Contents = Some(Selected) }),
            Some(SectionModels.DataChanged(this, ProviderIds.ContentSelection)), () => Excluded);
    }

    // --- [IDENTITY]

    Guid ICollapsibleSection.Id => _section.View.Id;

    public override string SettingsTag => _section.View.Id.ToString("D", CultureInfo.InvariantCulture);

    public override LocalizeStringPair Caption => _section.View.Title;

    public override Guid PlugInId => Session.Product.IfFail(Guid.Empty);

    public override int SectionHeight => _hosted.Height;

    public override bool Hidden => Excluded || _hosted.Hidden;

    public override IHeaderButtonHandler NewHeaderButtonHandler() => _hosted.Header.IfNone(base.NewHeaderButtonHandler);

    // --- [CALLBACKS]

    public override void UpdateView(uint flags) => _hosted.Reread();

    private IO<Seq<RenderContent>> Selected => use(GetSelection).Map(static selection => Conversions.Rows(selection)).Bracket();

    private bool Excluded => base.Hidden || !Session.Run(Selected).Exists(_section.Scope.Covers);

    // --- [CLEANUP]

    protected override void Dispose(bool disposing) {
        Conversions.Present(disposing, _hosted).Iter(static held => held.Dispose());
        base.Dispose(disposing);
    }
}

public sealed record ContentMenuRow(string Caption, IconResource Icon, ContentScope Scope, Func<Seq<RenderContent>, IO<Unit>> Run) {
    public Seq<RenderContentMenu.Context> Contexts { get; init; }
    public RenderContentMenu.SeparatorStyle Separator { get; init; }
    public bool TopLevel { get; init; }

    public static IO<Unit> Register(Seq<ContentMenuRow> rows)
        => rows.IsEmpty ? unitIO : IO.lift(static () => Session.Product).Bind(product =>
            Calls.Each(rows.Map((row, order) => Icons.DrawingIcon(row.Icon, IconSlot.Small).Bind(icon => IO.lift(() => RenderContentMenu.AddMenuItem(
                product, LocalText.Of(row.Caption).Local, order, row.Separator, row.TopLevel, icon,
                collection => Session.Run(IO.lift(() => Conversions.Rows(collection)).Bind(row.Run).ToResult()).IfFail(Result.Failure),
                (collection, context) => (row.Contexts.IsEmpty || row.Contexts.Exists(held => held == context))
                    && Session.Run(IO.lift(() => row.Scope.Covers(Conversions.Rows(collection)))).IfFail(alternative: false))))))
                .Map(static _ => unit)).OnMainThread;
}

public sealed record ContentSerializer(FileExtension FileExtension, RenderContentKind ContentKind, string EnglishDescription) {
    public Option<Func<FilePath, RenderContent?>> Read { get; init; }
    public Option<Func<FilePath, RenderContent, Option<CreatePreviewEventArgs>, IO<Unit>>> Write { get; init; }
    public Option<Func<FilePath, RenderContentKind, Option<RhinoDoc>, RenderContentSerializer.LoadMultipleFlags, Seq<Func<RenderContent?>>>> Load { get; init; }

    public unsafe IO<Unit> Register
        => (from product in IO.lift(static () => Session.Product)
            from taken in IO.lift(() => Native.Available
                ? Native.Value<bool>(FileExtension, registered =>
                    Native.Sent(FileExtension.Name, suffix => NativeMethods.rhino_content_serializer_read(suffix, registered)))
                : false)
            from registered in IO.lift(() => Fault.Unless(!taken && Serializer.RegisterSerializer(product), RhinoReason.Repeated, FileExtension))
            select unit).OnMainThread;

    internal RenderContentSerializer Serializer => new DefinedContentSerializer(this);
}

public sealed record ContentData<T>(Guid Key, JsonTypeInfo<T> Format) where T : notnull {
    private IO<rhino_content_data_key> Keyed => IO.lift(() =>
        from product in Session.Product
        from identified in Fault.Unless(Key != Guid.Empty, RhinoReason.Invalid, Key)
        select new rhino_content_data_key { plugin = product, key = Key });

    public IO<Unit> Register => Keyed.Bind(key => Native.Available
        ? IO.lift(() => Native.Value<byte>(Key, _ => NativeMethods.rhino_content_data_register(key))).OnMainThread.Map(static _ => unit)
        : unitIO);

    public IO<Option<T>> Read(RenderContent content)
        => from key in Keyed
           from bytes in Held(content, key)
           from value in IO.lift(() => bytes.Traverse(held => RhinoJson.Decoded(Format.Type.Name, () => JsonSerializer.Deserialize(held.AsSpan(), Format))).As())
           select value;

    public IO<Unit> Write(RenderContent content, T value) => IO.lift(() => toSeq(JsonSerializer.SerializeToUtf8Bytes(value, Format))).Bind(bytes => Stored(content, Some(bytes)));

    public IO<Unit> Remove(RenderContent content) => Stored(content, None);

    private IO<Unit> Stored(RenderContent content, Option<Seq<byte>> bytes)
        => (from key in Keyed
            from owner in IO.lift(() => Optional(content.DocumentOwner))
            from stored in owner.Match(
                Some: doc => Contents.Recorded(doc, content, undo => undo.ModifyContent(content), Held(content, key), Put(content, key, bytes), (target, prior) => Put(target, key, prior)),
                None: () => Put(content, key, bytes))
            select unit).OnMainThread;

    private static string FieldName(rhino_content_data_key key) => $"{key.plugin:N}-{key.key:N}";

    private static unsafe IO<Option<Seq<byte>>> Held(RenderContent content, rhino_content_data_key key)
        => IO.lift(() => Native.Available
            ? Native.Rows<byte, byte>(key.key, identity, rows => NativeMethods.rhino_content_data_read((CRhRdkContent*)content.CppPointer, key, *rows), content).Map(static bytes => Some(bytes))
                .BindFail(static error => error.Only(RhinoReason.Missing) ? Option<Seq<byte>>.None : error)
            : content.Fields.TryGetValue(FieldName(key), out byte[] value) ? Some(toSeq(value)) : Option<Seq<byte>>.None).OnMainThread;

    private static unsafe IO<RenderContent> Put(RenderContent content, rhino_content_data_key key, Option<Seq<byte>> bytes)
        => Native.Available
            ? IO.lift(() => Native.Value<byte>(key.key, _ => bytes.Match(
                Some: held => Native.Pinned<byte, rhino_status>(held.ToArray(), data => NativeMethods.rhino_content_data_write((CRhRdkContent*)content.CppPointer, key, data, (nuint)held.Count)),
                None: () => NativeMethods.rhino_content_data_remove((CRhRdkContent*)content.CppPointer, key)), content)).Map(_ => content).OnMainThread
            : Contents.Changed(content, Contents.Context(content), [Step.Write<RenderContent>(target => {
                string name = FieldName(key);
                return bytes.Match(
                    Some: held => target.Fields.ContainsField(name)
                        ? IO.lift(() => target.Fields.Set(name, [.. held]))
                        : (Scopes.Acquired(IO.lift(() => target.BeginCreateDynamicFields(automatic: true)), _ => IO.lift(target.EndCreateDynamicFields))
                            >> Calls.Accepted(() => target.CreateDynamicField(name, localName: "", englishName: "", held.ToArray(), minValue: null, maxValue: null, sectionId: 0))).Bracket(),
                    None: () => IO.lift(() => target.Fields.RemoveField(name)));
            })]).OnMainThread;
}

file sealed class DefinedContentSerializer(ContentSerializer row)
    : RenderContentSerializer(row.FileExtension.Name, row.ContentKind, row.Read.IsSome || row.Load.IsSome, row.Write.IsSome) {

    // --- [DESCRIPTIONS]

    public override string EnglishDescription => row.EnglishDescription;

    public override string LocalDescription => LocalText.Of(row.EnglishDescription).Local;

    // --- [CALLBACKS]

    public override RenderContent? Read(string pathToFile)
        => Session.Run(row.Read.Traverse(read => OnFile(pathToFile, RhinoReason.Unreadable, file => Scopes.Transfer(() => read(file), static created =>
            IO.lift(() => Fault.Unless(created.RuntimeSerialNumber > 0 && created.CppPointer != nint.Zero, RhinoReason.Invalid, created.Id).Map(_ => {
                created.AutoDelete = false;
                return created;
            }))))).As()).IfFail(Option<RenderContent>.None).ValueUnsafe();

    public override bool Write(string pathToFile, RenderContent renderContent, CreatePreviewEventArgs? previewArgs)
        => Session.Run(row.Write.Traverse(write => OnFile(pathToFile, RhinoReason.Unwritable, file => write(file, renderContent, Optional(previewArgs)))).As()
                .Map(static written => written.IsSome))
            .IfFail(alternative: false);

    public override bool CanLoadMultiple() => row.Load.IsSome;

    public override bool LoadMultiple(RhinoDoc? doc, IEnumerable<string> fileNames, RenderContentKind contentKind, LoadMultipleFlags flags) {
        return Session.Run(row.Load.Match(
            Some: load => from report in IO.lift(() => Reported(flags))
                          from loaded in Calls.Each(toSeq(fileNames).Map(path => OnFile(path, RhinoReason.Unreadable, file =>
                              Calls.Each(load(file, contentKind, Optional(doc), flags).Map(make => Scopes.Transfer(make, created => Handoff(created, path, report)))))))
                          select true,
            None: static () => IO.pure(value: false))).IfFail(alternative: false);

        static IO<Unit> Handoff(RenderContent content, string path, Action<RenderContent, string, int> report) => IO.lift(() => {
            report(content, path, 0);
            content.AutoDelete = false;
        });
    }

    private Fin<Action<RenderContent, string, int>> Reported(LoadMultipleFlags flags)
        => Conversions.Known(flags).Map(Action<RenderContent, string, int> (known) => known switch {
            LoadMultipleFlags.Normal => ReportContentAndFile,
            LoadMultipleFlags.Preload => ReportDeferredContentAndFile,
        });

    private static IO<T> OnFile<T>(string path, RhinoReason reason, Func<FilePath, IO<T>> run) => IO.lift(FilePath.From(path)).Bind(run).MapFail(error => Fault.Of(reason, path, inner: error));
}
