using System.Collections.Generic;
using System.Drawing;
using Rasm.Editing;
using Rasm.RhinoCommon.Commands;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Styling;
using Rasm.RhinoCommon.UI.Views;
using Rasm.Traversals;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.Render.Fields;

namespace Rasm.RhinoCommon.Render.Content;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IDefinedContent<TState> where TState : notnull {
    public ContentBinding<TState> Binding { get; }
}

public sealed record ContentDefinition<TState>(string Caption, string Help, IconResource Icon, TState Default) where TState : notnull {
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
        => scope.Mode switch {
            CommitMode.Contents { Selected: var selected } =>
                selected.Map(static contents => contents.Choose(static content => Optional((content as IDefinedContent<TState>)?.Binding)).Strict()),
            CommitMode.Immediate or CommitMode.Revertible or CommitMode.Deferred or CommitMode.Targets =>
                IO.fail<Seq<ContentBinding<TState>>>(Fault.Of(RhinoReason.Mismatched, (scope.Identity, scope.Mode.GetType()))),
        };
}

public sealed class ContentBinding<TState>(RenderContent content, ContentDefinition<TState> definition) where TState : notnull {
    private readonly Seq<(Field Field, ContentField<TState> Row)> _fields = Session.Run(Bound(content, definition)).ThrowIfFail();
    internal Atom<TState> Context { get; } = Atom(definition.Default);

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
        => _fields.FoldM(Context.Value, static (state, bound) => bound.Row.Read(bound.Field, state)).As().Map(state => Retain(state).Return(state));

    internal Unit Retain(TState state) => definition.Context.Iter(context => ignore(Context.Swap(held => context(held, state))));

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

    internal bool Icon(Size size, out Bitmap? bitmap) => (bitmap = Session.Run(Icons.Raster(definition.Icon, size)).ToOption().ValueUnsafe()) is not null;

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
