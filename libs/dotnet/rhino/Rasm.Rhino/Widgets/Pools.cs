using System.Buffers;
using System.Collections.Generic;
using System.Runtime.InteropServices;
using System.Runtime.Versioning;
using AppKit;
using CommunityToolkit.HighPerformance;
using CommunityToolkit.HighPerformance.Buffers;
using Rasm.Rhino.Display;
using Rasm.Rhino.UI.Numeric;
using Rhino.DocObjects;
using Rhino.Runtime;
using Rhino.UI;
using Wacton.Unicolour;

namespace Rasm.Rhino.Widgets;

// --- [SERVICES] ------------------------------------------------------------------------

internal abstract class Pool : IDisposable {
    public abstract void Clear();

    public abstract bool Same(Pool other);

    public abstract void Dispose();

    public static bool Equal<T>(in T left, in T right) where T : unmanaged =>
        MemoryMarshal.AsBytes(new ReadOnlySpan<T>(in left)).SequenceEqual(MemoryMarshal.AsBytes(new ReadOnlySpan<T>(in right)));
}

internal sealed class Pool<T> : Pool where T : unmanaged {

    // --- [ROWS]

    private readonly ArrayPoolBufferWriter<T> rows = new();

    public ReadOnlySpan<T> Rows => rows.WrittenSpan;

    public uint Add(T row) {
        Reserve(1)[0] = row;
        return (uint)rows.WrittenCount - 1u;
    }

    public RasmRhinoRange Add(ReadOnlySpan<T> added) {
        RasmRhinoRange range = new() { first = (uint)rows.WrittenCount, count = (uint)added.Length };
        rows.Write(added);
        return range;
    }

    public RasmRhinoRange Add<TSource>(Seq<TSource> sources, Func<TSource, T> row) {
        using SpanOwner<T> lowered = SpanOwner<T>.Allocate(sources.Count, AllocationMode.Clear);
        int at = 0;
        foreach (TSource source in sources)
            lowered.Span[at++] = row(source);
        return Add(lowered.Span);
    }

    public uint Interned(T row) {
        for (int at = 0; at < rows.WrittenCount; at++)
            if (Equal(Rows[at], row))
                return (uint)at;
        return Add(row);
    }

    public Span<T> Reserve(int count) {
        Span<T> reserved = rows.GetSpan(count)[..count];
        reserved.Clear();
        rows.Advance(count);
        return reserved;
    }

    // --- [LIFECYCLE]

    public override void Clear() => rows.Clear();

    public override bool Same(Pool other) => other is Pool<T> held && MemoryMarshal.AsBytes(Rows).SequenceEqual(MemoryMarshal.AsBytes(held.Rows));

    public override void Dispose() => rows.Dispose();
}

[SupportedOSPlatform("macos27.0")]
internal sealed unsafe class DisplayPools(AtomHashMap<DisplayImage.Pixels, RasmRhinoHandle> images) : IDisposable {

    // --- [POOLS]

    public Pool<RasmRhinoComponent> Components { get; } = new();

    public Pool<double> Values { get; } = new();

    public Pool<RasmRhinoOperation> Operations { get; } = new();

    public Pool<RasmRhinoScalar> Scalars { get; } = new();

    public Pool<RasmRhinoPiece> Pieces { get; } = new();

    public Pool<RasmRhinoFormat> Formats { get; } = new();

    public Pool<RasmRhinoGraduation> Graduations { get; } = new();

    public Pool<RasmRhinoStop> Stops { get; } = new();

    public Pool<RasmRhinoGradient> Gradients { get; } = new();

    public Pool<RasmRhinoStyle> Styles { get; } = new();

    public Pool<RasmRhinoFont> Fonts { get; } = new();

    public Pool<RasmRhinoReadingRun> Readings { get; } = new();

    public Pool<RasmRhinoRail> Rails { get; } = new();

    public Pool<RasmRhinoMotion> Motions { get; } = new();

    public Pool<RasmRhinoJoin> Joins { get; } = new();

    public Pool<RasmRhinoDrag> Drags { get; } = new();

    public Pool<RasmRhinoPrimitive> Primitives { get; } = new();

    public Pool<RasmRhinoPart> Parts { get; } = new();

    public Pool<RasmRhinoCell> Cells { get; } = new();

    public Pool<RasmRhinoPanel> Panels { get; } = new();

    public Pool<RasmRhinoKeyEdit> Keys { get; } = new();

    public Pool<Guid> Objects { get; } = new();

    public Pool<RasmRhinoRange> Texts { get; } = new();

    public Pool<char> Characters { get; } = new();

    private Pool[] All =>
        field ??= [Components, Values, Operations, Scalars, Pieces, Formats, Graduations, Stops, Gradients, Styles, Fonts, Readings, Rails, Motions, Joins, Drags, Primitives, Parts, Cells, Panels, Keys, Objects, Texts, Characters];

    // --- [STATE]

    private static readonly Measure<(double First, double Second)> Cell =
        Measures.Number(new NumberRange(0d, double.MaxValue), new ValueFormat.Number()) switch {
            var side => side.Zip(side),
        };

    private readonly List<CommonObject> retired = [];
    private Lowering lowering = new();
    private RasmRhinoDisplayList header;

    private sealed class Lowering {
        public List<Declaration> Declarations { get; } = [];
        public List<LaidPart> Parts { get; } = [];
        public Dictionary<Part, uint> Indices { get; } = new(ReferenceEqualityComparer.Instance);
        public List<LaidPanel> Panels { get; } = [];
        public OrderedDictionary<(WidgetLook Look, bool Panel), Unit> Requests { get; } = new();
        public Dictionary<Primitive.Built, GeometryBase> Built { get; } = new();
        public OrderedDictionary<CommonObject, Crossing> Crossings { get; } = new(ReferenceEqualityComparer.Instance);
        public Dictionary<string, RasmRhinoRange> Strings { get; } = new(StringComparer.Ordinal);
        public Dictionary<(ValueFormat Format, int Digits), uint> Formats { get; } = new();
        public Dictionary<Rail, uint> Rails { get; } = new(ReferenceEqualityComparer.Instance);
        public List<Error> Faults { get; } = [];
    }

    private sealed record Declaration(Measure Measure, uint First);

    private sealed record LaidPart(Part Part, bool Panel, uint Style, uint Readout, uint Label);

    private sealed record LaidPanel(Panel Panel, uint Style, Seq<LaidRow> Rows);

    private sealed record LaidRow(PanelRow Row, uint Style, Seq<RasmRhinoCell> Cells);

    private sealed record Crossing(CommonObject Held, nint Pointer, Option<uint> Crc, bool Owned) {
        public bool Keeps(Crossing prior) => ReferenceEquals(Held, prior.Held) && (Owned || (Crc.IsSome && Crc == prior.Crc));
    }

    // --- [TABLES]

    private static readonly Seq<(ModifierKey Modifier, uint Mask)> Modifiers = [
        (ModifierKey.MacCommand, (uint)NSEventModifierMask.CommandKeyMask),
        (ModifierKey.Shift, (uint)NSEventModifierMask.ShiftKeyMask),
        (ModifierKey.Alt, (uint)NSEventModifierMask.AlternateKeyMask),
        (ModifierKey.MacControl, (uint)NSEventModifierMask.ControlKeyMask),
    ];

    private static readonly Seq<(Func<DragPermits, bool> Holds, RasmRhinoDragFlagBits Flag)> Permissions = [
        (static held => held.ObjectSnap, RasmRhinoDragFlagBits.ObjectSnap),
        (static held => held.Ortho, RasmRhinoDragFlagBits.Ortho),
        (static held => held.TrackingLine, RasmRhinoDragFlagBits.TrackingLine),
        (static held => held.From, RasmRhinoDragFlagBits.From),
        (static held => held.Tab, RasmRhinoDragFlagBits.Tab),
        (static held => held.CurveMarks, RasmRhinoDragFlagBits.CurveMarks),
        (static held => held.OffObject, RasmRhinoDragFlagBits.OffObject),
    ];

    private static readonly Seq<(Func<Primitive.Ruler, bool> Holds, RasmRhinoRulerFlagBits Flag)> Markings = [
        (static held => held.Labeled, RasmRhinoRulerFlagBits.Labels),
        (static held => held.Turned, RasmRhinoRulerFlagBits.Turned),
        (static held => held.Snaps, RasmRhinoRulerFlagBits.Snaps),
    ];

    private static uint Masked(ModifierKey modifier) => Modifiers.Fold(0u, (mask, row) => modifier.HasFlag(row.Modifier) ? mask | row.Mask : mask);

    // --- [LOWERING]

    public uint Declared(Measure measure) {
        uint first = lowering.Declarations is [.., var last] ? last.First + (uint)last.Measure.Components.Count : 0u;
        lowering.Declarations.Add(new Declaration(measure, first));
        return first;
    }

    public IO<Unit> Lowered(Widget widget, WidgetPresence presence, WidgetHost host, RasmRhinoPresenceFlagBits stated, double refresh) =>
        from expanded in IO.lift(() => Lay(widget, WidgetSheet.Base.Combine(widget.Sheet), presence.Sheet, panel: false))
        from built in toSeq(lowering.Parts.SelectMany(static laid => laid.Part.Primitives).OfType<Primitive.Built>().Distinct())
            .TraverseM(held => held.Build.Bind(geometry => IO.lift(() => lowering.Built[held] = geometry))).As()
        from acquired in toSeq(lowering.Parts.SelectMany(static laid => laid.Part.Primitives).OfType<Primitive.Image>().Select(static image => image.Of).OfType<DisplayImage.Pixels>().Distinct())
            .TraverseM(pixels => images.Find(pixels).Match(Some: static handle => IO.pure(handle), None: () => pixels.Acquire().Map(handle => images.FindOrAdd(pixels, handle)))).As()
        from backdrops in Looks.Backdrops(toSeq(lowering.Requests.Keys).Map(static request => request.Look))
        from tables in IO.lift(() => Resolve(backdrops))
        from written in IO.lift(() => Write(presence, host, stated, refresh, backdrops.First, tables))
        from checked in lowering.Faults.Count == 0 ? IO.pure(written) : IO.fail<Unit>(Error.Many(toSeq(lowering.Faults)))
        select checked;

    public RasmRhinoScalar Lowered(Scalar scalar) {
        if (scalar is Scalar.Constant constant)
            return new RasmRhinoScalar { constant = constant.Value };
        uint first = (uint)Operations.Rows.Length;
        Emit(scalar);
        return new RasmRhinoScalar { program = new RasmRhinoRange { first = first, count = (uint)Operations.Rows.Length - first } };
    }

    public RasmRhinoPlace Lowered(Place place) => new() { x = Lowered(place.X), y = Lowered(place.Y), z = Lowered(place.Z) };

    public RasmRhinoRange Lowered(string text) =>
        text.Length == 0 ? default
        : lowering.Strings.TryGetValue(text, out RasmRhinoRange held) ? held
        : lowering.Strings[text] = Characters.Add(text.AsSpan());

    public uint Lowered(GeometryBase geometry) => Crossed(geometry, owned: false);

    private RasmRhinoRange Lowered(Seq<Scalar> run) => Scalars.Add(run, Lowered);

    private RasmRhinoRange Lowered(Seq<Place> places) => Lowered(places.Bind(static place => Seq(place.X, place.Y, place.Z)));

    private void Emit(Scalar scalar) =>
        scalar.Switch(
            this,
            constant: static (pools, held) => pools.Operations.Add(new RasmRhinoOperation { kind = RasmRhinoOperationKind.Constant, constant = held.Value }),
            read: static (pools, held) => pools.Operations.Add(new RasmRhinoOperation { kind = held.Kind, component = held.Of.First + (uint)held.At }),
            placed: static (pools, held) => pools.Operations.Add(new RasmRhinoOperation { kind = RasmRhinoOperationKind.Placed, component = pools.Index(held.Of), axis = (uint)held.Axis }),
            state: static (pools, held) => pools.Operations.Add(new RasmRhinoOperation { kind = RasmRhinoOperationKind.State, component = pools.Index(held.Of) }),
            applied: static (pools, held) => {
                pools.Emit(held.Left);
                pools.Emit(held.Right);
                pools.Operations.Add(new RasmRhinoOperation { kind = held.Operation });
            },
            uniform: static (pools, held) => pools.Operations.Add(new RasmRhinoOperation { kind = held.Kind, component = Masked(held.Modifier) }));

    private uint Index(Part part) {
        if (lowering.Indices.TryGetValue(part, out uint at))
            return at;
        lowering.Faults.Add(Fault.Of(RhinoReason.Missing, part));
        return 0u;
    }

    // --- [LAYING]

    private void Lay(Widget widget, WidgetSheet chain, WidgetSheet over, bool panel) {
        WidgetSheet sheet = chain.Combine(over);
        foreach (Part part in widget.Parts) {
            lowering.Indices.TryAdd(part, (uint)lowering.Parts.Count);
            uint style = Requested(sheet[part.Role, part.Series].Combine(part.Look), panel);
            lowering.Parts.Add(new LaidPart(
                part,
                panel,
                style,
                part.Readout.IsSome ? Requested(sheet[WidgetRole.Readout, part.Series], panel) : style,
                part.Primitives.Exists(static primitive => primitive is Primitive.Ruler) ? Requested(sheet[WidgetRole.TickLabel, part.Series], panel) : style));
        }
        foreach (((KeyboardKey key, ModifierKey modifier), StateEdit edit) in widget.Pressed)
            Keys.Add(new RasmRhinoKeyEdit { key = (uint)key, modifiers = Masked(modifier), edit = edit.Index });
        foreach (Panel held in widget.Panels)
            lowering.Panels.Add(Lay(held, sheet, chain, over));
    }

    private LaidPanel Lay(Panel panel, WidgetSheet sheet, WidgetSheet chain, WidgetSheet over) =>
        new(panel, Requested(sheet[panel.Role, None], panel: true), panel.Rows.Map(row => Requested(sheet[row.Role, None], panel: true) switch {
            var style => new LaidRow(
                row,
                style,
                new RasmRhinoCell {
                    kind = RasmRhinoCellKind.Row,
                    caption = row.Caption.Map(Lowered).IfNone(default(RasmRhinoRange)),
                    style = Requested(sheet[row.Fields.IsEmpty ? row.Role : WidgetRole.Caption, None], panel: true),
                }
                    .Cons(row.Fields.Map((field, column) => Lay(field, chain, over) with { column = (uint)column + 1u, style = style }))),
        }));

    private RasmRhinoCell Lay(PanelField field, WidgetSheet chain, WidgetSheet over) =>
        field.Switch(
            (Pools: this, Chain: chain, Over: over),
            drawn: static (state, held) => state.Pools.Lay(held, state.Chain, state.Over),
            entry: static (state, held) => new RasmRhinoCell {
                kind = RasmRhinoCellKind.Entry,
                text = state.Pools.Lowered(held.Text),
                placeholder = state.Pools.Lowered(held.Placeholder),
                edit = held.Commit.Index,
            },
            list: static (_, held) => new RasmRhinoCell { kind = RasmRhinoCellKind.List, component = held.Of.First });

    private RasmRhinoCell Lay(PanelField.Drawn drawn, WidgetSheet chain, WidgetSheet over) {
        uint component = Declared(Cell);
        _ = Values.Reserve(Cell.Components.Count);
        Parameter<(double First, double Second)> size = new(Cell, component, string.Empty);
        Widget cell = drawn.Of(new CellSize(size[0], size[1]));
        uint first = (uint)lowering.Parts.Count;
        Lay(cell, chain.Combine(cell.Sheet), over, panel: true);
        return new RasmRhinoCell { kind = RasmRhinoCellKind.Drawn, component = component, parts = new RasmRhinoRange { first = first, count = (uint)cell.Parts.Count } };
    }

    // --- [LOOKS]

    private uint Requested(WidgetLook look, bool panel) {
        _ = lowering.Requests.TryAdd((look, panel), unit, out int at);
        return (uint)at;
    }

    private Fin<Seq<(RasmRhinoStyle First, RasmRhinoStyle Alternate)>> Resolve((Backdrop First, Backdrop Alternate) backdrops) =>
        toSeq(lowering.Requests.Keys).TraverseM(request =>
            from first in this.Style(request.Look, backdrops.First, Ground(backdrops.First, request.Panel))
            from alternate in this.Style(request.Look, backdrops.Alternate, Ground(backdrops.Alternate, request.Panel))
            select (First: first, Alternate: alternate)).As();

    private static Unicolour Ground(Backdrop backdrop, bool panel) => panel ? backdrop.Panel : backdrop.View;

    // --- [ROWS]

    private Unit Write(WidgetPresence presence, WidgetHost host, RasmRhinoPresenceFlagBits stated, double refresh, Backdrop first, Seq<(RasmRhinoStyle First, RasmRhinoStyle Alternate)> tables) {
        for (int position = 0; position < lowering.Declarations.Count; position++) {
            bool locked = presence.Locked.Exists(held => held == position);
            Components.Add(lowering.Declarations[position].Measure.Components, component => Lowered(component, locked));
        }
        bool alternates = tables.Exists(static pair => !Pool.Equal(pair.First, pair.Alternate));
        Styles.Add(tables, static pair => pair.First);
        if (alternates)
            Styles.Add(tables, static pair => pair.Alternate);
        foreach (LaidPart laid in lowering.Parts)
            Parts.Add(Lowered(laid, Ground(first, laid.Panel), first));
        foreach (LaidPanel laid in lowering.Panels)
            Lowered(laid);
        (string singular, string plural) = host.Switch(
            overlay: static _ => (string.Empty, string.Empty),
            resident: static held => (held.Singular, held.Plural),
            phantom: static held => (held.Singular, held.Plural));
        header = new RasmRhinoDisplayList {
            refresh = refresh,
            scale = double.Max(presence.Scale, 0.25d),
            singular = Lowered(singular),
            plural = Lowered(plural),
            presence = stated | (presence.Visible ? 0 : RasmRhinoPresenceFlagBits.Hidden) | (presence.Enabled ? 0 : RasmRhinoPresenceFlagBits.Disabled) | (first.Dark ? RasmRhinoPresenceFlagBits.Dark : 0),
            alternate = alternates ? (uint)tables.Count : 0u,
        };
        foreach (CommonObject held in retired.Where(held => !lowering.Crossings.ContainsKey(held)))
            held.Dispose();
        retired.Clear();
        return unit;
    }

    private RasmRhinoComponent Lowered(MeasureComponent component, bool locked) =>
        new() {
            range = new Interval(component.Range.Low, component.Range.High),
            soft = component.Visible,
            increment = component.Range.Step.IfNone(() => component.Range.Stepped(component.Range.Low, 1d) - component.Range.Low),
            origin = component.Range.Origin.IfNone(component.Range.Low),
            rest = Lowered(component.Range.Rest.Map(static rest => (Scalar)rest).ToSeq()),
            format = Lowered(component.Format, component.Range.Decimals.IfNone(-1)),
            flags = (component.Range.Scale == NumberScale.Logarithmic ? RasmRhinoComponentFlagBits.Logarithmic : 0)
                | (component.Adaptive ? RasmRhinoComponentFlagBits.Adaptive : 0)
                | (locked ? RasmRhinoComponentFlagBits.Locked : 0),
        };

    private uint Lowered(ValueFormat format, int digits) =>
        lowering.Formats.TryGetValue((format, digits), out uint at) ? at
        : lowering.Formats[(format, digits)] = Formats.Add(format.Switch(
            (Pools: this, Row: new RasmRhinoFormat { factor = 1d, dimension = 1, digits = digits }),
            length: static (state, held) => state.Row with { kind = RasmRhinoFormatKind.Length, dimension = held.Dimension },
            angle: static (state, held) => state.Row with { kind = RasmRhinoFormatKind.Angle, angle = held.Display },
            number: static (state, held) => state.Row with { kind = RasmRhinoFormatKind.Number, factor = held.Factor, suffix = state.Pools.Lowered(held.Suffix) },
            split: static (state, held) => state.Row with {
                kind = RasmRhinoFormatKind.Split,
                pieces = state.Pools.Pieces.Add(held.Pieces, piece => new RasmRhinoPiece { radix = piece.Radix, separator = state.Pools.Lowered(piece.Separator), padding = piece.Padding }),
            },
            item: static (state, held) => state.Row with { kind = RasmRhinoFormatKind.Item, items = state.Pools.Texts.Add(held.Labels, state.Pools.Lowered) }));

    private RasmRhinoRange Lowered(Reading reading) =>
        Readings.Add(reading.Runs, run => run.Switch(
            this,
            text: static (pools, held) => new RasmRhinoReadingRun { kind = RasmRhinoReadingKind.Text, text = pools.Lowered(held.Value) },
            value: static (pools, held) => new RasmRhinoReadingRun {
                kind = RasmRhinoReadingKind.Value,
                value = pools.Lowered(held.Of),
                format = pools.Lowered(held.Format, held.Of is Scalar.Read { Of: var parameter, At: var at } ? parameter.Measure.Components[at].Range.Decimals.IfNone(-1) : -1),
            },
            displacement: static (_, _) => new RasmRhinoReadingRun { kind = RasmRhinoReadingKind.Displacement }));

    // --- [PARTS]

    private RasmRhinoPart Lowered(LaidPart laid, Unicolour on, Backdrop backdrop) =>
        laid.Part switch {
            var part => Framed(part.Frame) with {
                shown = Lowered(part.Shown.IfNone(1d)),
                repeat = Lowered(part.Repeat.Map(static held => held.Count).IfNone(1d)),
                repeat_offset = Lowered(part.Repeat.Map(static held => held.Offset).IfNone(Point3d.Origin)),
                repeat_turn = Lowered(part.Repeat.Map(static held => held.Turn).IfNone(0d)),
                input = Lowered(part.Input),
                primitives = Primitives.Add(part.Primitives, primitive => Lowered(primitive, laid.Label, on, backdrop)),
                motions = Motions.Add(part.Motions, Lowered),
                readout = part.Readout.Map(Lowered).IfNone(default(RasmRhinoRange)),
                tooltip = Lowered(part.Tooltip.IfNone(() => Held(part.Input).Map(static held => held.Caption).IfNone(string.Empty))),
                step = Indexed(part.Step || Held(part.Input), static held => held.First),
                secondary = Indexed(part.Secondary, static held => held.Index),
                group = part.Group.Match(Some: Index, None: () => Index(part)),
                style = laid.Style,
                readout_style = laid.Readout,
                disabled = Convert.ToByte(!part.Enabled),
            },
        };

    private RasmRhinoPart Framed(PartFrame frame) =>
        frame.Switch(
            this,
            model: static (pools, held) => new RasmRhinoPart { frame_kind = RasmRhinoFrameKind.Model, frame = held.Plane, origin = pools.Lowered((Place)held.Plane.Origin) },
            sized: static (pools, held) => new RasmRhinoPart { frame_kind = RasmRhinoFrameKind.Sized, frame = held.Plane, origin = pools.Lowered((Place)held.Plane.Origin) },
            facing: static (pools, held) => new RasmRhinoPart { frame_kind = RasmRhinoFrameKind.Facing, frame = Plane.WorldXY, origin = pools.Lowered(held.Origin) },
            screen: static (pools, held) => new RasmRhinoPart {
                frame_kind = RasmRhinoFrameKind.Screen,
                frame = Plane.WorldXY,
                origin = pools.Lowered((Place)Point3d.Origin),
                projection = Indexed(held.Projection, pools.Crossed),
            });

    private RasmRhinoInput Lowered(PartInput input) =>
        input.Switch(
            this,
            passive: static (_, _) => new RasmRhinoInput { kind = RasmRhinoInputKind.Passive },
            press: static (_, held) => new RasmRhinoInput { kind = RasmRhinoInputKind.Press, edit = held.Run.Index },
            choose: static (_, held) => new RasmRhinoInput { kind = RasmRhinoInputKind.Choose, component = held.Of.First, choice = held.Value },
            hold: static (pools, held) => new RasmRhinoInput { kind = RasmRhinoInputKind.Hold, drag = pools.Drags.Add(pools.Lowered(held.Drag)) },
            enclose: static (pools, held) => new RasmRhinoInput {
                kind = RasmRhinoInputKind.Enclose,
                joins = pools.Joins.Add(held.Members, static member => new RasmRhinoJoin { when = new RasmRhinoScalar { constant = 1d }, component = member.Flag.First }),
                places = pools.Lowered(held.Members.Map(static member => member.At)),
            },
            carry: static (_, held) => new RasmRhinoInput { kind = RasmRhinoInputKind.Carry, edit = held.Drop.Index, onto = held.Onto });

    private static Option<Parameter> Held(PartInput input) =>
        input.Switch<Option<Parameter>>(
            passive: static _ => None,
            press: static _ => None,
            choose: static held => Some(held.Of),
            hold: static held => held.Drag.Motions.Last.Map(By),
            enclose: static _ => None,
            carry: static _ => None);

    private static Parameter By(Motion motion) =>
        motion.Switch(translate: static held => held.By, turn: static held => held.By, scale: static held => held.By, along: static held => held.By);

    private static RasmRhinoRange Run(Parameter parameter) => new() { first = parameter.First, count = (uint)parameter.Measure.Components.Count };

    private static RasmRhinoRange Indexed<T>(Option<T> held, Func<T, uint> first) => held.Map(value => new RasmRhinoRange { first = first(value), count = 1u }).IfNone(default(RasmRhinoRange));

    // --- [MOTIONS]

    private RasmRhinoMotion Lowered(Motion motion) =>
        motion.Switch(
            this,
            translate: static (_, held) => Moved(RasmRhinoMotionKind.Translate, held.By, held.Plane, held.Axes),
            turn: static (_, held) => Moved(RasmRhinoMotionKind.Turn, held.By, held.Plane, held.Axes),
            scale: static (_, held) => Moved(RasmRhinoMotionKind.Scale, held.By, held.Plane, held.Axes),
            along: static (pools, held) => new RasmRhinoMotion {
                kind = RasmRhinoMotionKind.Along,
                plane = Plane.WorldXY,
                components = Run(held.By),
                rail = pools.Lowered(held.Rail),
                turns = Convert.ToByte(held.Turns),
            })
        with { spans = Lowered(motion.Spans.Bind(static span => Seq(span.From, span.To))) };

    private static RasmRhinoMotion Moved(RasmRhinoMotionKind kind, Parameter by, Plane plane, Axes axes) =>
        new() { kind = kind, plane = plane, axes = axes.Mask, components = Run(by) };

    private uint Lowered(Rail rail) =>
        lowering.Rails.TryGetValue(rail, out uint at) ? at
        : lowering.Rails[rail] = Rails.Add(rail.Shape.Match(
                Left: curve => new RasmRhinoRail { geometry = Lowered(curve) },
                Right: path => new RasmRhinoRail { places = Lowered(path.Through), degree = path.Degree })
            with {
            from = Lowered(rail.From),
            to = Lowered(rail.To),
            flags = (rail.ByLength ? RasmRhinoRailFlagBits.ByLength : 0) | (rail.Scale == NumberScale.Logarithmic ? RasmRhinoRailFlagBits.Logarithmic : 0),
        });

    // --- [DRAGS]

    private RasmRhinoDrag Lowered(Drag drag) =>
        new() {
            constraint = drag.Constraint.Map(Lowered).IfNone(new RasmRhinoConstraint { kind = RasmRhinoConstraintKind.None }),
            base_object = drag.BaseObject.Map(static held => new RasmRhinoObject { document = Optional(held.Document).Map(static document => document.RuntimeSerialNumber).IfNone(0u), id = held.ObjectId })
                .IfNone(default(RasmRhinoObject)),
            @base = Lowered(drag.Base.ToSeq()),
            distance = Lowered(drag.Distance.Map(static distance => (Scalar)distance).ToSeq()),
            motions = Motions.Add(drag.Motions, Lowered),
            limits = Lowered(drag.Limits.Bind(static limit => Seq(limit.Low, limit.High))),
            joins = Joins.Add(drag.Joins, join => new RasmRhinoJoin { when = Lowered(join.When), component = join.Of.First }),
            snaps = Lowered(drag.Snaps),
            snap_points = Lowered(drag.SnapPoints.Map(static at => (Place)at)),
            construction_points = Lowered(drag.ConstructionPoints.Map(static at => (Place)at)),
            previews = Objects.Add([.. drag.Previews]),
            pressure = Indexed(drag.Pressure, static held => held.First),
            elevator = drag.Permits.Elevator,
            flags = Permissions.Fold(default(RasmRhinoDragFlagBits), (flags, row) => row.Holds(drag.Permits) ? flags | row.Flag : flags)
                    | drag.Constraint.Map(static held => held is DragConstraint.OnConstructionPlane plane
                        ? (plane.ThroughBase ? RasmRhinoDragFlagBits.ThroughBase : 0) | (plane.ProjectsSnaps ? RasmRhinoDragFlagBits.ProjectsSnaps : 0)
                        : default).IfNone(default(RasmRhinoDragFlagBits)),
        };

    private RasmRhinoConstraint Lowered(DragConstraint constraint) =>
        constraint.Switch(
            this,
            onLine: static (_, held) => new RasmRhinoConstraint { kind = RasmRhinoConstraintKind.Line, data = new() { line = held.Line } },
            onArc: static (_, held) => new RasmRhinoConstraint { kind = RasmRhinoConstraintKind.Arc, data = new() { arc = held.Arc } },
            onCircle: static (_, held) => new RasmRhinoConstraint { kind = RasmRhinoConstraintKind.Circle, data = new() { circle = held.Circle } },
            onPlane: static (_, held) => new RasmRhinoConstraint { kind = RasmRhinoConstraintKind.Plane, data = new() { plane = held.Plane } },
            onSphere: static (_, held) => new RasmRhinoConstraint { kind = RasmRhinoConstraintKind.Sphere, data = new() { sphere = held.Sphere } },
            onCylinder: static (_, held) => new RasmRhinoConstraint { kind = RasmRhinoConstraintKind.Cylinder, data = new() { cylinder = held.Cylinder } },
            onGeometry: static (pools, held) => new RasmRhinoConstraint {
                kind = RasmRhinoConstraintKind.Geometry,
                data = new() { geometry = pools.Lowered(held.Geometry) },
                offset = held.Offset,
                wire_density = held.WireDensity,
                face = held.Face,
            },
            onConstructionPlane: static (_, _) => new RasmRhinoConstraint { kind = RasmRhinoConstraintKind.ConstructionPlane },
            onTargetPlane: static (_, _) => new RasmRhinoConstraint { kind = RasmRhinoConstraintKind.TargetPlane },
            onVirtualPlane: static (_, held) => new RasmRhinoConstraint { kind = RasmRhinoConstraintKind.VirtualPlane, data = new() { plane = held.Plane } });

    // --- [PRIMITIVES]

    private RasmRhinoPrimitive Lowered(Primitive primitive, uint label, Unicolour on, Backdrop backdrop) =>
        primitive.Switch(
            (Pools: this, Label: label, On: on, Backdrop: backdrop),
            geometry: static (state, held) => state.Pools.Lowered(held.Value, owned: false, state.Pools.Lowered(held.Fill, state.Backdrop, state.On), held.Texture),
            built: static (state, held) => state.Pools.Lowered(state.Pools.lowering.Built[held], owned: true, default, None),
            sector: static (state, held) => new RasmRhinoPrimitive {
                kind = RasmRhinoPrimitiveKind.Sector,
                fill = state.Pools.Lowered(held.Fill, state.Backdrop, state.On),
                data = new() {
                    sector = new() {
                        plane = held.Plane,
                        inner = state.Pools.Lowered(held.Inner),
                        outer = state.Pools.Lowered(held.Outer),
                        from = state.Pools.Lowered(held.From),
                        to = state.Pools.Lowered(held.To),
                        start_arrow = held.Start,
                        end_arrow = held.End,
                    },
                },
            },
            path: static (state, held) => held.Through is [var at]
                ? state.Pools.Point(at)
                : new RasmRhinoPrimitive {
                    kind = RasmRhinoPrimitiveKind.Path,
                    fill = state.Pools.Lowered(held.Fill, state.Backdrop, state.On),
                    data = new() {
                        path = new() {
                            places = state.Pools.Lowered(held.Through),
                            degree = held.Degree,
                            start_arrow = held.Start,
                            end_arrow = held.End,
                            flags = (held.Interpolated ? RasmRhinoPathFlagBits.Interpolated : 0) | (held.Closed ? RasmRhinoPathFlagBits.Closed : 0),
                        },
                    },
                },
            samples: static (state, held) => new RasmRhinoPrimitive {
                kind = RasmRhinoPrimitiveKind.Path,
                data = new() {
                    path = new() {
                        samples = state.Pools.Lowered(held.Values.Map(static value => (Scalar)value)),
                        spans = state.Pools.Lowered(Seq(held.Across.From, held.Across.To, held.Along.From, held.Along.To)),
                        degree = 1,
                    },
                },
            },
            ruler: static (state, held) => new RasmRhinoPrimitive {
                kind = RasmRhinoPrimitiveKind.Ruler,
                data = new() {
                    ruler = Faced(held.Facing) switch {
                        var faced => faced with {
                            drawn_from = state.Pools.Lowered(held.Drawn.Map(static drawn => drawn.From).IfNone(held.Rail.From)),
                            drawn_to = state.Pools.Lowered(held.Drawn.Map(static drawn => drawn.To).IfNone(held.Rail.To)),
                            graduations = state.Pools.Graduations.Add(held.Graduations, state.Pools.Lowered),
                            rail = state.Pools.Lowered(held.Rail),
                            label_style = state.Label,
                            spacing = held.Spacing,
                            major = held.Major,
                            medium = held.Medium,
                            minor = held.Minor,
                            flags = Markings.Fold(faced.flags | held.Side.Flags, (flags, row) => row.Holds(held) ? flags | row.Flag : flags),
                        },
                    },
                },
            },
            shape: static (_, held) => new RasmRhinoPrimitive {
                kind = RasmRhinoPrimitiveKind.Shape,
                data = new() {
                    shape = new() {
                        unit = held.Unit,
                        sweep = held.Sweep.Map(static sweep => new RasmRhinoSweep {
                            horizontal = sweep.Horizontal,
                            vertical = sweep.Vertical,
                            latitudes = sweep.Latitudes,
                            longitudes = sweep.Longitudes,
                            latitude_highlight = sweep.LatitudeHighlight.IfNone(0),
                            longitude_highlight = sweep.LongitudeHighlight.IfNone(0),
                        }).IfNone(default(RasmRhinoSweep)),
                        kind = held.Form.Kind,
                        flags = held.Form.Flags,
                    },
                },
            },
            label: static (state, held) => new RasmRhinoPrimitive {
                kind = RasmRhinoPrimitiveKind.Label,
                data = new() {
                    label = new() {
                        at = state.Pools.Lowered(held.At),
                        readings = state.Pools.Lowered(held.Reading),
                        along = state.Pools.Lowered(held.Along.Map(static along => new Place(along.X, along.Y, along.Z)).ToSeq()),
                        offset = held.Offset,
                        priority = held.Priority,
                        horizontal = held.Horizontal,
                        vertical = held.Vertical,
                    },
                },
            },
            image: static (state, held) => new RasmRhinoPrimitive {
                kind = RasmRhinoPrimitiveKind.Image,
                data = new() {
                    image = held.Of.Switch(
                            state.Pools,
                            svg: static (pools, svg) => new RasmRhinoImage { svg = pools.Lowered(svg.Text) },
                            pixels: static (pools, pixels) => new RasmRhinoImage { image = pools.images[pixels] })
                        with { at = state.Pools.Lowered(held.At), size = held.Size },
                },
            },
            @object: static (_, held) => new RasmRhinoPrimitive { kind = RasmRhinoPrimitiveKind.Object, data = new() { @object = held.Id } });

    private RasmRhinoPrimitive Lowered(GeometryBase geometry, bool owned, RasmRhinoRange fill, Option<string> texture) {
        if (geometry is not Point point)
            return new RasmRhinoPrimitive {
                kind = RasmRhinoPrimitiveKind.Geometry,
                fill = fill,
                data = new() { geometry = new() { geometry = Crossed(geometry, owned), texture = texture.Map(Lowered).IfNone(default(RasmRhinoRange)) } },
            };
        if (owned)
            retired.Add(point);
        return Point(point.Location);
    }

    private RasmRhinoPrimitive Point(Place at) => new() { kind = RasmRhinoPrimitiveKind.Point, data = new() { point = Lowered(at) } };

    private RasmRhinoRange Lowered(Option<Gradient> fill, Backdrop backdrop, Unicolour on) => Gradients.Add(fill.ToSeq(), gradient => this.Fill(gradient, backdrop, on).IfFail(error => {
        lowering.Faults.Add(error);
        return default;
    }));

    private RasmRhinoGraduation Lowered(Graduation graduation) =>
        new() { step = graduation.Step, marks = Lowered(graduation.Marks), divisions = (uint)graduation.Divisions, format = Lowered(graduation.Format, -1) };

    private static RasmRhinoRuler Faced(RulerFacing facing) =>
        facing.Switch(
            view: static _ => new RasmRhinoRuler { plane = Plane.WorldXY },
            normal: static _ => new RasmRhinoRuler { plane = Plane.WorldXY, flags = RasmRhinoRulerFlagBits.FacesNormal },
            @in: static held => new RasmRhinoRuler { plane = held.Plane, flags = RasmRhinoRulerFlagBits.FacesPlane });

    // --- [PANELS]

    private void Lowered(LaidPanel laid) {
        PanelPlacement placement = laid.Panel.Placement;
        uint at = Panels.Add(new RasmRhinoPanel {
            tracked = Lowered(placement.Tracked.ToSeq()),
            dismissed = Indexed(placement.Dismissed, static edit => edit.Index),
            style = laid.Style,
            width = laid.Panel.Width,
            inset_x = placement.Inset.Width,
            inset_y = placement.Inset.Height,
            horizontal = placement.Horizontal,
            vertical = placement.Vertical,
            flags = (placement.FillsWidth ? RasmRhinoPanelFlagBits.FillsWidth : 0) | (placement.AtPointer ? RasmRhinoPanelFlagBits.AtPointer : 0),
        });
        foreach ((LaidRow row, int index) in laid.Rows.Map(static (row, index) => (row, index))) {
            RasmRhinoScalar shown = Lowered(row.Row.Shown.IfNone(1d));
            RasmRhinoScalar extent = Styles.Rows[(int)row.Style].states[(int)RasmRhinoStyleState.Idle].extent;
            if (extent.program.count != 0u)
                lowering.Faults.Add(Fault.Of(RhinoReason.Unsupported, row.Row));
            Cells.Add(row.Cells, cell => cell with { shown = shown, panel = at, row = (uint)index, extent = (float)extent.constant });
        }
    }

    // --- [GEOMETRY]

    private uint Crossed(GeometryBase geometry, bool owned) =>
        Crossed(geometry, held => new Crossing(held, Interop.NativeGeometryConstPointer(geometry), owned ? None : Digest(geometry), owned));

    private uint Crossed(ViewportInfo viewport) => Crossed(viewport, held => new Crossing(held, Interop.NativeNonConstPointer(viewport), None, Owned: false));

    private uint Crossed(CommonObject held, Func<CommonObject, Crossing> crossing) {
        if (lowering.Crossings.IndexOf(held) is var at and >= 0)
            return (uint)at;
        lowering.Crossings.Add(held, crossing(held));
        return (uint)lowering.Crossings.Count - 1u;
    }

    private static Option<uint> Digest(GeometryBase geometry) =>
        geometry is Curve or Surface or Brep or Mesh or SubD or Hatch or TextDot or NurbsCage or InstanceReferenceGeometry ? Some(geometry.DataCRC(0u)) : None;

    // --- [CROSSING]

    public bool Same(DisplayPools other) =>
        All.Zip(other.All).All(static pair => pair.First.Same(pair.Second))
        && Pool.Equal(header, other.header)
        && lowering.Crossings.Count == other.lowering.Crossings.Count
        && lowering.Crossings.Values.Zip(other.lowering.Crossings.Values).All(static pair => pair.First.Keeps(pair.Second));

    public RasmRhinoStatus Add(RasmRhinoSession* session, RasmRhinoDisplayCallbacks callbacks, RasmRhinoHandle* list) {
        nint handle = (nint)list;
        return Pinned(session, [], (native, rows) => NativeMethods.rasm_rhino_display_list_add(native, rows, callbacks, (RasmRhinoHandle*)handle));
    }

    public RasmRhinoStatus Define(RasmRhinoSession* session, RasmRhinoHandle list, DisplayPools prior) =>
        Same(prior) ? RasmRhinoStatus.Done : Pinned(session, prior.lowering.Crossings.Values, (native, rows) => NativeMethods.rasm_rhino_display_list_define(native, list, rows));

    private RasmRhinoStatus Pinned(RasmRhinoSession* session, IReadOnlyList<Crossing> kept, Entry<RasmRhinoDisplayList> entry) {
        IReadOnlyList<Crossing> crossings = lowering.Crossings.Values;
        using SpanOwner<nint> pointers = SpanOwner<nint>.Allocate(crossings.Count);
        for (int at = 0; at < crossings.Count; at++)
            pointers.Span[at] = at < kept.Count && crossings[at].Keeps(kept[at]) ? 0 : crossings[at].Pointer;
        fixed (RasmRhinoComponent* component = Components.Rows)
        fixed (double* value = Values.Rows)
        fixed (RasmRhinoOperation* operation = Operations.Rows)
        fixed (RasmRhinoScalar* scalar = Scalars.Rows)
        fixed (RasmRhinoPiece* piece = Pieces.Rows)
        fixed (RasmRhinoFormat* format = Formats.Rows)
        fixed (RasmRhinoGraduation* graduation = Graduations.Rows)
        fixed (RasmRhinoStop* stop = Stops.Rows)
        fixed (RasmRhinoGradient* gradient = Gradients.Rows)
        fixed (RasmRhinoStyle* style = Styles.Rows)
        fixed (RasmRhinoFont* font = Fonts.Rows)
        fixed (RasmRhinoReadingRun* reading = Readings.Rows)
        fixed (RasmRhinoRail* rail = Rails.Rows)
        fixed (RasmRhinoMotion* motion = Motions.Rows)
        fixed (RasmRhinoJoin* join = Joins.Rows)
        fixed (RasmRhinoDrag* drag = Drags.Rows)
        fixed (RasmRhinoPrimitive* primitive = Primitives.Rows)
        fixed (RasmRhinoPart* part = Parts.Rows)
        fixed (RasmRhinoCell* cell = Cells.Rows)
        fixed (RasmRhinoPanel* panel = Panels.Rows)
        fixed (RasmRhinoKeyEdit* key = Keys.Rows)
        fixed (Guid* id = Objects.Rows)
        fixed (RasmRhinoRange* text = Texts.Rows)
        fixed (char* character = Characters.Rows)
        fixed (nint* geometry = pointers.Span) {
            RasmRhinoDisplayList rows = header with {
                components = component,
                component_count = (nuint)Components.Rows.Length,
                values = value,
                value_count = (nuint)Values.Rows.Length,
                operations = operation,
                operation_count = (nuint)Operations.Rows.Length,
                scalars = scalar,
                scalar_count = (nuint)Scalars.Rows.Length,
                pieces = piece,
                piece_count = (nuint)Pieces.Rows.Length,
                formats = format,
                format_count = (nuint)Formats.Rows.Length,
                graduations = graduation,
                graduation_count = (nuint)Graduations.Rows.Length,
                stops = stop,
                stop_count = (nuint)Stops.Rows.Length,
                gradients = gradient,
                gradient_count = (nuint)Gradients.Rows.Length,
                styles = style,
                style_count = (nuint)Styles.Rows.Length,
                fonts = font,
                font_count = (nuint)Fonts.Rows.Length,
                readings = reading,
                reading_count = (nuint)Readings.Rows.Length,
                rails = rail,
                rail_count = (nuint)Rails.Rows.Length,
                motions = motion,
                motion_count = (nuint)Motions.Rows.Length,
                joins = join,
                join_count = (nuint)Joins.Rows.Length,
                drags = drag,
                drag_count = (nuint)Drags.Rows.Length,
                primitives = primitive,
                primitive_count = (nuint)Primitives.Rows.Length,
                parts = part,
                part_count = (nuint)Parts.Rows.Length,
                cells = cell,
                cell_count = (nuint)Cells.Rows.Length,
                panels = panel,
                panel_count = (nuint)Panels.Rows.Length,
                keys = key,
                key_count = (nuint)Keys.Rows.Length,
                objects = id,
                object_count = (nuint)Objects.Rows.Length,
                texts = text,
                text_count = (nuint)Texts.Rows.Length,
                characters = (ushort*)character,
                character_count = (nuint)Characters.Rows.Length,
                geometries = (void**)geometry,
                geometry_count = (nuint)lowering.Crossings.Count,
            };
            RasmRhinoStatus status = entry(session, &rows);
            GC.KeepAlive(lowering.Crossings);
            return status;
        }
    }

    // --- [LIFECYCLE]

    public Unit Clear() {
        foreach (Pool pool in All)
            pool.Clear();
        retired.AddRange(lowering.Crossings.Values.Where(static crossing => crossing.Owned).Select(static crossing => crossing.Held));
        lowering = new();
        header = default;
        return unit;
    }

    public void Dispose() {
        foreach (Pool pool in All)
            pool.Dispose();
        foreach (CommonObject held in retired.Concat(lowering.Crossings.Values.Where(static crossing => crossing.Owned).Select(static crossing => crossing.Held)))
            held.Dispose();
    }
}
