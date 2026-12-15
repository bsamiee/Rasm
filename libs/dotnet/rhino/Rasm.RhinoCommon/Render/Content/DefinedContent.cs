using System.Collections.Generic;
using System.Drawing;
using Rasm.RhinoCommon.Documents;
using Rasm.RhinoCommon.Documents.Editing;
using Rasm.RhinoCommon.Documents.Events;
using Rasm.RhinoCommon.Documents.Host;
using Rasm.RhinoCommon.UI;
using Rasm.RhinoCommon.UI.Views;
using Rasm.Traversals;
using Rasm.UI.Editing;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.Render;
using Rhino.Render.Fields;
using Rhino.UI;

namespace Rasm.RhinoCommon.Render.Content;

// --- [TYPES] ---------------------------------------------------------------------------

public interface IDefinedContent<TState> where TState : notnull {
    public TState State { get; }

    public IO<RenderContent> Change(Func<TState, TState> change);
}

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ContentDefinition<TState>(string Caption, string Help, string Svg, TState Default) where TState : notnull {
    public Seq<ContentField<TState>> Fields { get; init; }
    public Seq<string> Sections { get; init; }
    public Option<Func<TState, LengthUnit, LengthUnit, TState>> ConvertUnits { get; init; }
    public Option<Func<Guid, string, bool>> AcceptsChild { get; init; }
    public Option<Func<Guid, bool>> Compatible { get; init; }
    public Option<IO<bool>> Defaults { get; init; }

    public Func<RowScope, StateSource<TState>> Selected
        => static scope => new(
            Held(scope).Map(static held => held.Map(static defined => defined.State)),
            Edited(scope).Signal.Source,
            commit => (from doc in scope.DocumentIO
                       from undo in use(() => new ContentUndoHelper(doc, commit.Name))
                       from held in Held(scope)
                       from changed in held.MapM(defined => IO.lift(commit.Change(defined.State)).Bind(next => defined.Change(_ => next)))
                       select unit).Bracket());

    private static IO<Seq<IDefinedContent<TState>>> Held(RowScope scope)
        => scope.Mode switch {
            CommitMode.Contents { Selected: var selected } => selected.Map(static contents => contents.Choose(static content => Optional(content as IDefinedContent<TState>)).Strict()),
            CommitMode.Immediate or CommitMode.Revertible or CommitMode.Deferred or CommitMode.Targets =>
                IO.fail<Seq<IDefinedContent<TState>>>(Fault.Of(RhinoReason.Mismatched, (scope.Identity, scope.Mode.GetType()))),
        };

    private static HostEvent<ContentEvent.Changed> Edited(RowScope scope)
        => scope.Document.Match(
            Some: HostEvent<ContentEvent.Changed> (doc) => ContentEvent.Family.Of<ContentEvent.Changed>().In(doc),
            None: static () => ContentEvent.Family.Of<ContentEvent.Changed>())
            .Choose(static changed => Conversions.Present(changed.Content is IDefinedContent<TState>, changed));
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class ContentBody<TState> where TState : notnull {
    private readonly RenderContent _content;
    private readonly ContentDefinition<TState> _definition;
    private readonly Seq<(Field Field, ContentField<TState> Row)> _fields;

    public ContentBody(RenderContent content, ContentDefinition<TState> definition)
        => (_content, _definition, _fields) = (content, definition, Session.Run(Bound(content, definition)).IfFail(Seq<(Field Field, ContentField<TState> Row)>()));

    private static IO<Seq<(Field Field, ContentField<TState> Row)>> Bound(RenderContent content, ContentDefinition<TState> definition)
        => (from dynamic in when(
                definition.Fields.Exists(static row => row.Limits.IsSome),
                IO.lift(() => content.BeginCreateDynamicFields(automatic: false)) >> Products.Released(content.EndCreateDynamicFields)).As()
            from bound in IO.lift(() => definition.Fields.Choose(row => row
                .Bind(row, content, Conversions.Unset(row.Prompt.Map(static prompt => LocalText.Of(prompt).Local)), definition.Default)
                .Map(field => Some((Field: field, Row: row)))
                .IfFail(error => Session.Failed(error, row.Key).Return(Option<(Field Field, ContentField<TState> Row)>.None))).Strict())
            from attached in IO.lift(() => bound.Iter(held => content.BindParameterToField(held.Field.Name, held.Field, RenderContent.ChangeContexts.UI)))
            select bound).Bracket();

    // --- [STATE]

    public TState State
        => _fields.FoldM(_definition.Default, static (state, bound) => bound.Row.Read(bound.Field, state)).As()
            .IfFail(error => Session.Failed(error, _definition.Caption).Return(_definition.Default));

    public IO<RenderContent> Changed(Func<TState, TState> change)
        => Contents.Edit(_content, RenderContent.ChangeContexts.Program, Step.Then<RenderContent>(_ => Written(change)));

    private IO<RenderContent> Written(Func<TState, TState> change)
        => from next in IO.lift(() => change(State))
           from written in Products.Each(_fields.Map(bound => new ParameterOwner.Content(_content).Write(bound.Row.Key, bound.Row.Value(next))))
           select _content;

    // --- [HOST]

    public string TypeName => LocalText.Of(_definition.Caption).Local;

    public string TypeDescription => LocalText.Of(_definition.Help).Local;

    public IEnumerable<string> FilesToEmbed => _fields.Filter(static bound => bound.Row.File).Choose(static bound => Conversions.Present(bound.Field.GetValue<string>()));

    public bool Icon(Size size, out Bitmap? bitmap) => (bitmap = DrawingUtilities.BitmapFromSvg(_definition.Svg, size.Width, size.Height, adjustForDarkMode: true)) is not null;

    public Unit Sections()
        => ignore(Session.Run(Products.Each(toSeq(_definition.Fields.Filter(static row => row.Prompt.IsSome).Map(static row => row.Section).Distinct())
            .Map(section => Products.Accepted(() => _content.AddAutomaticUserInterfaceSection(
                _definition.Sections.At(section).Map(static caption => LocalText.Of(caption).Local).IfNone(TypeName), section))))));

    public Unit ConvertUnits(LengthUnit from, LengthUnit to)
        => _definition.ConvertUnits.Iter(convert => ignore(Session.Run(Changed(state => convert(state, from, to)))));

    public Option<bool> AcceptsChild(Guid type, string slot) => _definition.AcceptsChild.Map(accepts => Session.Run(IO.lift(() => accepts(type, slot))).IfFail(false));

    public Option<bool> Compatible(Guid engine) => _definition.Compatible.Map(compatible => Session.Run(IO.lift(() => compatible(engine))).IfFail(false));

    public bool Defaults() => Session.Run(_definition.Defaults.IfNone(IO.pure(true))).IfFail(false);

    public Option<string> SlotName(RenderMaterial.StandardChildSlots slot) => _definition.Fields.Find(field => field.Slot == Some(slot)).Map(static field => field.Key);

    public string[] Excluded(string[] names) => [.. names, .. _definition.Fields.Filter(static field => !field.Hashed).Map(static field => field.Key)];
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public abstract class DefinedMaterial<TSelf, TState> : RenderMaterial, IDefinedContent<TState>
    where TSelf : DefinedMaterial<TSelf, TState>, IDefined<ContentDefinition<TState>> where TState : notnull {
    private readonly ContentBody<TState> _body;

    protected DefinedMaterial() => _body = new(this, TSelf.Definition);

    public TState State => _body.State;

    public IO<RenderContent> Change(Func<TState, TState> change) => _body.Changed(change);

    protected abstract Material Simulated(TState state, RenderTexture.TextureGeneration generation);

    public sealed override string TypeName => _body.TypeName;

    public sealed override string TypeDescription => _body.TypeDescription;

    public sealed override IEnumerable<string> FilesToEmbed => _body.FilesToEmbed;

    public sealed override bool VirtualIcon(Size size, out Bitmap? bitmap) => _body.Icon(size, out bitmap);

    protected sealed override void OnAddUserInterfaceSections() => _body.Sections();

    public sealed override void ConvertUnits(LengthUnit from, LengthUnit to) => _body.ConvertUnits(from, to);

    public sealed override bool IsContentTypeAcceptableAsChild(Guid type, string childSlotName)
        => _body.AcceptsChild(type, childSlotName).IfNone(() => base.IsContentTypeAcceptableAsChild(type, childSlotName));

    public sealed override bool IsCompatible(Guid renderEngineId) => _body.Compatible(renderEngineId).IfNone(() => base.IsCompatible(renderEngineId));

    protected sealed override bool OnGetDefaultsInteractive() => _body.Defaults();

    protected sealed override uint CalculateRenderHash2(CrcRenderHashFlags flags, string[] excludeParameterNames) => base.CalculateRenderHash2(flags, _body.Excluded(excludeParameterNames));

    public sealed override string TextureChildSlotName(StandardChildSlots slot) => _body.SlotName(slot).IfNone(() => base.TextureChildSlotName(slot));

    public sealed override void SimulateMaterial(ref Material simulation, RenderTexture.TextureGeneration tg) {
        Material target = simulation;
        simulation = Session.Run(Products.Acquired(Products.Of(() => Simulated(_body.State, tg))).Bind(built => IO.lift(() => target.CopyFrom(built))).Bracket().Map(_ => target))
            .IfFail(_ => {
                base.SimulateMaterial(ref target, tg);
                return target;
            });
    }
}

public abstract class DefinedTexture<TSelf, TState> : RenderTexture, IDefinedContent<TState>
    where TSelf : DefinedTexture<TSelf, TState>, IDefined<ContentDefinition<TState>> where TState : notnull {
    private readonly ContentBody<TState> _body;

    protected DefinedTexture() => _body = new(this, TSelf.Definition);

    public TState State => _body.State;

    public IO<RenderContent> Change(Func<TState, TState> change) => _body.Changed(change);

    protected abstract Color4f Sample(TState state, Point3d uvw, Vector3d duvwdx, Vector3d duvwdy);

    public sealed override string TypeName => _body.TypeName;

    public sealed override string TypeDescription => _body.TypeDescription;

    public sealed override IEnumerable<string> FilesToEmbed => _body.FilesToEmbed;

    public sealed override bool VirtualIcon(Size size, out Bitmap? bitmap) => _body.Icon(size, out bitmap);

    protected sealed override void OnAddUserInterfaceSections() => _body.Sections();

    public sealed override void ConvertUnits(LengthUnit from, LengthUnit to) => _body.ConvertUnits(from, to);

    public sealed override bool IsContentTypeAcceptableAsChild(Guid type, string childSlotName)
        => _body.AcceptsChild(type, childSlotName).IfNone(() => base.IsContentTypeAcceptableAsChild(type, childSlotName));

    public sealed override bool IsCompatible(Guid renderEngineId) => _body.Compatible(renderEngineId).IfNone(() => base.IsCompatible(renderEngineId));

    protected sealed override bool OnGetDefaultsInteractive() => _body.Defaults();

    protected sealed override uint CalculateRenderHash2(CrcRenderHashFlags flags, string[] excludeParameterNames) => base.CalculateRenderHash2(flags, _body.Excluded(excludeParameterNames));

    public sealed override TextureEvaluator CreateEvaluator(TextureEvaluatorFlags evaluatorFlags)
        => new Evaluator(evaluatorFlags, this, _body.State, evaluatorFlags.HasFlag(TextureEvaluatorFlags.DisableLocalMapping) || LocalMappingTransform is not { IsIdentity: false } local ? null : local);

    private sealed class Evaluator(TextureEvaluatorFlags flags, DefinedTexture<TSelf, TState> texture, TState state, Transform? mapping) : TextureEvaluator(flags) {
        public override Color4f GetColor(Point3d uvw, Vector3d duvwdx, Vector3d duvwdy)
            => mapping is { } local ? texture.Sample(state, local * uvw, local * duvwdx, local * duvwdy) : texture.Sample(state, uvw, duvwdx, duvwdy);
    }
}

public abstract class DefinedEnvironment<TSelf, TState> : RenderEnvironment, IDefinedContent<TState>
    where TSelf : DefinedEnvironment<TSelf, TState>, IDefined<ContentDefinition<TState>> where TState : notnull {
    private readonly ContentBody<TState> _body;

    protected DefinedEnvironment() => _body = new(this, TSelf.Definition);

    public TState State => _body.State;

    public IO<RenderContent> Change(Func<TState, TState> change) => _body.Changed(change);

    protected abstract IO<Unit> Simulated(TState state, SimulatedEnvironment simulation, bool isForDataOnly);

    public sealed override string TypeName => _body.TypeName;

    public sealed override string TypeDescription => _body.TypeDescription;

    public sealed override IEnumerable<string> FilesToEmbed => _body.FilesToEmbed;

    public sealed override bool VirtualIcon(Size size, out Bitmap? bitmap) => _body.Icon(size, out bitmap);

    protected sealed override void OnAddUserInterfaceSections() => _body.Sections();

    public sealed override void ConvertUnits(LengthUnit from, LengthUnit to) => _body.ConvertUnits(from, to);

    public sealed override bool IsContentTypeAcceptableAsChild(Guid type, string childSlotName)
        => _body.AcceptsChild(type, childSlotName).IfNone(() => base.IsContentTypeAcceptableAsChild(type, childSlotName));

    public sealed override bool IsCompatible(Guid renderEngineId) => _body.Compatible(renderEngineId).IfNone(() => base.IsCompatible(renderEngineId));

    protected sealed override bool OnGetDefaultsInteractive() => _body.Defaults();

    protected sealed override uint CalculateRenderHash2(CrcRenderHashFlags flags, string[] excludeParameterNames) => base.CalculateRenderHash2(flags, _body.Excluded(excludeParameterNames));

    public sealed override void SimulateEnvironment(ref SimulatedEnvironment simulation, bool isForDataOnly) {
        SimulatedEnvironment target = simulation;
        simulation = Session.Run(Simulated(_body.State, target, isForDataOnly).Map(_ => target))
            .IfFail(_ => {
                base.SimulateEnvironment(ref target, isForDataOnly);
                return target;
            });
    }
}
