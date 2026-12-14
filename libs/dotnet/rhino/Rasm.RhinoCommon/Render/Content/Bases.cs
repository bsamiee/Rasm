using System.Collections.Generic;
using System.Drawing;
using Rhino;
using Rhino.Display;
using Rhino.DocObjects;
using Rhino.PlugIns;
using Rhino.Render;
using Rhino.Render.Fields;
using Rhino.UI;

namespace Rasm.RhinoCommon.Render.Content;

// --- [MODELS] --------------------------------------------------------------------------

public sealed record ContentPreviewRow(
    RenderPlugIn.PreviewRenderTypes Type,
    Func<CreatePreviewEventArgs, IO<Option<Bitmap>>> Content,
    Func<CreateTexture2dPreviewEventArgs, IO<Option<Bitmap>>> Texture);

public sealed record ContentDefinition<TState>(string Caption, string Help, string Svg, TState Default) where TState : notnull {
    public Seq<ContentField<TState>> Fields { get; init; }
    public Option<Func<TState, LengthUnit, LengthUnit, TState>> ConvertUnits { get; init; }
    public Option<Func<Guid, string, bool>> AcceptsChild { get; init; }
    public Option<Func<Guid, bool>> Compatible { get; init; }
    public Option<IO<bool>> Defaults { get; init; }
}

// --- [SERVICES] ------------------------------------------------------------------------

internal sealed class ContentBody<TState> where TState : notnull {
    private readonly RenderContent _content;
    private readonly ContentDefinition<TState> _definition;
    private readonly Seq<(Field Field, ContentField<TState> Row)> _fields;
    private readonly Seq<string> _unhashed;

    public ContentBody(RenderContent content, ContentDefinition<TState> definition) {
        (_content, _definition) = (content, definition);
        _fields = definition.Fields.Map(row => (Field: row.Add(content.Fields, Conversions.Unset(row.Prompt.Map(static prompt => LocalText.Of(prompt).Local)), definition.Default), Row: row)).Strict();
        _unhashed = definition.Fields.Filter(static field => !field.Hashed).Map(static field => field.Key).Strict();
        _fields.Iter(bound => content.BindParameterToField(bound.Field.Name, bound.Field, RenderContent.ChangeContexts.UI));
    }

    public TState State() => _fields.Fold(_definition.Default, static (state, bound) => bound.Row.Read(bound.Field, state));

    public IO<RenderContent> Changed(Func<TState, TState> change)
        => Contents.Edit(_content, RenderContent.ChangeContexts.Program, [Step.Derived<RenderContent>(_ => Written(change))]);

    private IO<RenderContent> Written(Func<TState, TState> change)
        => from next in IO.lift(() => change(State()))
           from written in Products.Each(_fields.Map(bound => ContentField.SetParameter(_content, bound.Field.Name, bound.Row.Value(next))))
           select _content;

    public string TypeName => LocalText.Of(_definition.Caption).Local;

    public string TypeDescription => LocalText.Of(_definition.Help).Local;

    public IEnumerable<string> FilesToEmbed
        => _fields.Filter(static bound => bound.Row.File).Choose(static bound => Conversions.Present(bound.Field.GetValue<string>()));

    public bool Icon(Size size, out Bitmap? bitmap) => (bitmap = DrawingUtilities.BitmapFromSvg(_definition.Svg, size.Width, size.Height, adjustForDarkMode: true)) is not null;

    public void Sections()
        => Session.Run(when(_definition.Fields.Exists(static field => field.Prompt.IsSome), Products.Accepted(() => _content.AddAutomaticUserInterfaceSection(TypeName, 0))).As());

    public void ConvertUnits(LengthUnit from, LengthUnit to) => _definition.ConvertUnits.Iter(convert => Session.Run(Written(state => convert(state, from, to))));

    public Option<bool> AcceptsChild(Guid type, string slot) => _definition.AcceptsChild.Map(accepts => Session.Run(IO.lift(() => accepts(type, slot)), failed: false));

    public Option<bool> Compatible(Guid engine) => _definition.Compatible.Map(compatible => Session.Run(IO.lift(() => compatible(engine)), failed: false));

    public bool Defaults() => Session.Run(_definition.Defaults.IfNone(IO.pure(value: true)), failed: false);

    public Option<string> SlotName(RenderMaterial.StandardChildSlots slot) => _definition.Fields.Find(field => field.Slot == Some(slot)).Map(static field => field.Key);

    public string[] Excluded(string[] names) => _unhashed.IsEmpty ? names : [.. names, .. _unhashed];
}

public abstract class DefinedMaterial<TSelf, TState> : RenderMaterial
    where TSelf : DefinedMaterial<TSelf, TState>, IDefined<ContentDefinition<TState>> where TState : notnull {
    private readonly ContentBody<TState> _body;

    protected DefinedMaterial() => _body = new(this, TSelf.Definition);

    public TState State => _body.State();

    public IO<RenderContent> Change(Func<TState, TState> change) => _body.Changed(change);

    protected abstract Material Simulated(TState state, RenderTexture.TextureGeneration generation);

    public sealed override string TypeName => _body.TypeName;

    public sealed override string TypeDescription => _body.TypeDescription;

    public sealed override IEnumerable<string> FilesToEmbed => _body.FilesToEmbed;

    public sealed override bool VirtualIcon(Size size, out Bitmap? bitmap) => _body.Icon(size, out bitmap);

    protected sealed override void OnAddUserInterfaceSections() => _body.Sections();

    public sealed override void ConvertUnits(LengthUnit from, LengthUnit to) => _body.ConvertUnits(from, to);

    public sealed override bool IsContentTypeAcceptableAsChild(Guid type, string childSlotName) => _body.AcceptsChild(type, childSlotName).IfNone(() => base.IsContentTypeAcceptableAsChild(type, childSlotName));

    public sealed override bool IsCompatible(Guid renderEngineId) => _body.Compatible(renderEngineId).IfNone(() => base.IsCompatible(renderEngineId));

    protected sealed override bool OnGetDefaultsInteractive() => _body.Defaults();

    protected sealed override uint CalculateRenderHash2(CrcRenderHashFlags flags, string[] excludeParameterNames) => base.CalculateRenderHash2(flags, _body.Excluded(excludeParameterNames));

    public sealed override string TextureChildSlotName(StandardChildSlots slot) => _body.SlotName(slot).IfNone(() => base.TextureChildSlotName(slot));

    public sealed override void SimulateMaterial(ref Material simulation, RenderTexture.TextureGeneration tg) {
        Material target = simulation;
        simulation = Session.Run(
                () => Products.Acquired(Products.Of(() => Simulated(_body.State(), tg))).Bind(built => IO.lift(() => target.CopyFrom(built))).Bracket().Map(_ => Some(target)).RunSafe(),
                Option<Material>.None)
            .IfNone(() => {
                base.SimulateMaterial(ref target, tg);
                return target;
            });
    }
}

public abstract class DefinedTexture<TSelf, TState> : RenderTexture
    where TSelf : DefinedTexture<TSelf, TState>, IDefined<ContentDefinition<TState>> where TState : notnull {
    private readonly ContentBody<TState> _body;

    protected DefinedTexture() => _body = new(this, TSelf.Definition);

    public TState State => _body.State();

    public IO<RenderContent> Change(Func<TState, TState> change) => _body.Changed(change);

    protected abstract Color4f Sample(TState state, Point3d uvw, Vector3d duvwdx, Vector3d duvwdy);

    public sealed override string TypeName => _body.TypeName;

    public sealed override string TypeDescription => _body.TypeDescription;

    public sealed override IEnumerable<string> FilesToEmbed => _body.FilesToEmbed;

    public sealed override bool VirtualIcon(Size size, out Bitmap? bitmap) => _body.Icon(size, out bitmap);

    protected sealed override void OnAddUserInterfaceSections() => _body.Sections();

    public sealed override void ConvertUnits(LengthUnit from, LengthUnit to) => _body.ConvertUnits(from, to);

    public sealed override bool IsContentTypeAcceptableAsChild(Guid type, string childSlotName) => _body.AcceptsChild(type, childSlotName).IfNone(() => base.IsContentTypeAcceptableAsChild(type, childSlotName));

    public sealed override bool IsCompatible(Guid renderEngineId) => _body.Compatible(renderEngineId).IfNone(() => base.IsCompatible(renderEngineId));

    protected sealed override bool OnGetDefaultsInteractive() => _body.Defaults();

    protected sealed override uint CalculateRenderHash2(CrcRenderHashFlags flags, string[] excludeParameterNames) => base.CalculateRenderHash2(flags, _body.Excluded(excludeParameterNames));

    public sealed override TextureEvaluator CreateEvaluator(TextureEvaluatorFlags evaluatorFlags)
        => evaluatorFlags.HasFlag(TextureEvaluatorFlags.DisableLocalMapping) || LocalMappingTransform is not { IsIdentity: false } mapping
            ? new Evaluator(evaluatorFlags, this, _body.State())
            : new MappedEvaluator(evaluatorFlags, this, _body.State(), mapping);

    private sealed class Evaluator(TextureEvaluatorFlags flags, DefinedTexture<TSelf, TState> texture, TState state) : TextureEvaluator(flags) {
        public override Color4f GetColor(Point3d uvw, Vector3d duvwdx, Vector3d duvwdy) => texture.Sample(state, uvw, duvwdx, duvwdy);
    }

    private sealed class MappedEvaluator(TextureEvaluatorFlags flags, DefinedTexture<TSelf, TState> texture, TState state, Transform mapping) : TextureEvaluator(flags) {
        public override Color4f GetColor(Point3d uvw, Vector3d duvwdx, Vector3d duvwdy) => texture.Sample(state, mapping * uvw, mapping * duvwdx, mapping * duvwdy);
    }
}

public abstract class DefinedEnvironment<TSelf, TState> : RenderEnvironment
    where TSelf : DefinedEnvironment<TSelf, TState>, IDefined<ContentDefinition<TState>> where TState : notnull {
    private readonly ContentBody<TState> _body;

    protected DefinedEnvironment() => _body = new(this, TSelf.Definition);

    public TState State => _body.State();

    public IO<RenderContent> Change(Func<TState, TState> change) => _body.Changed(change);

    protected abstract IO<Unit> Simulated(TState state, SimulatedEnvironment simulation, bool isForDataOnly);

    public sealed override string TypeName => _body.TypeName;

    public sealed override string TypeDescription => _body.TypeDescription;

    public sealed override IEnumerable<string> FilesToEmbed => _body.FilesToEmbed;

    public sealed override bool VirtualIcon(Size size, out Bitmap? bitmap) => _body.Icon(size, out bitmap);

    protected sealed override void OnAddUserInterfaceSections() => _body.Sections();

    public sealed override void ConvertUnits(LengthUnit from, LengthUnit to) => _body.ConvertUnits(from, to);

    public sealed override bool IsContentTypeAcceptableAsChild(Guid type, string childSlotName) => _body.AcceptsChild(type, childSlotName).IfNone(() => base.IsContentTypeAcceptableAsChild(type, childSlotName));

    public sealed override bool IsCompatible(Guid renderEngineId) => _body.Compatible(renderEngineId).IfNone(() => base.IsCompatible(renderEngineId));

    protected sealed override bool OnGetDefaultsInteractive() => _body.Defaults();

    protected sealed override uint CalculateRenderHash2(CrcRenderHashFlags flags, string[] excludeParameterNames) => base.CalculateRenderHash2(flags, _body.Excluded(excludeParameterNames));

    public sealed override void SimulateEnvironment(ref SimulatedEnvironment simulation, bool isForDataOnly) {
        SimulatedEnvironment target = simulation;
        simulation = Session.Run(Simulated(_body.State(), target, isForDataOnly).Map(_ => Some(target)), Option<SimulatedEnvironment>.None).IfNone(() => {
            base.SimulateEnvironment(ref target, isForDataOnly);
            return target;
        });
    }
}
