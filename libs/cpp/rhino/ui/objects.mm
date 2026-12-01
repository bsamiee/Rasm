#include <algorithm>
#include <bit>
#include <concepts>
#include <cstddef>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <ranges>
#include <span>
#include <type_traits>
#include <utility>
#include <vector>

#include "rhino/runtime/callbacks.hpp"
#include "rhino/runtime/decoding.hpp"
#include "rhino/runtime/interop.hpp"
#include "rhino/runtime/retirement.hpp"
#include "rhino/runtime/session.hpp"
#include "rhino/runtime/status.hpp"
#include "rhino/ui/state.hpp"
#include "rhino/ui/ui.h"

namespace rasm::rhino::ui {

// --- [TYPES] ---------------------------------------------------------------------------

namespace {

template <typename Base>
concept UserInterfaceBase = std::derived_from<Base, CRhinoUserInterfaceObject>;

template <typename Base>
concept GripBase = UserInterfaceBase<Base> && std::derived_from<Base, CRhinoGripUserInterfaceObject>;

template <typename Base>
concept RotationGripBase = GripBase<Base> && std::derived_from<Base, CRhinoRotationGripUserInterfaceObject>;

template <typename Base>
concept TextBoxBase = UserInterfaceBase<Base> && std::derived_from<Base, CRhinoUserInterfaceTextBox>;

}

// --- [CONSTANTS] -----------------------------------------------------------------------

static_assert(std::cmp_equal(std::to_underlying(RasmRhinoFocusReasonUnknown), std::to_underlying(CRhinoUserInterfaceObject::FocusReason::Unknown))
              && std::cmp_equal(std::to_underlying(RasmRhinoFocusReasonPointer), std::to_underlying(CRhinoUserInterfaceObject::FocusReason::Pointer))
              && std::cmp_equal(std::to_underlying(RasmRhinoFocusReasonNavigation), std::to_underlying(CRhinoUserInterfaceObject::FocusReason::Navigation)));
static_assert(std::cmp_equal(std::to_underlying(RasmRhinoCommandStyleInteractive), std::to_underlying(CRhinoCommandContext::interactive_ui))
              && std::cmp_equal(std::to_underlying(RasmRhinoCommandStyleScript), std::to_underlying(CRhinoCommandContext::script_ui))
              && std::cmp_equal(std::to_underlying(RasmRhinoCommandStyleBatch), std::to_underlying(CRhinoCommandContext::batch_ui)));

// --- [MODELS] --------------------------------------------------------------------------

namespace {

struct Addition {
    Definition definition;
    std::vector<std::unique_ptr<CRhinoAnimatingDouble>> values;
    ON_UUID group;
    RasmRhinoUserInterfaceCallbacks callbacks;
};

}

// --- [SERVICES] ------------------------------------------------------------------------

namespace {

class UserInterfaceEngine {
public:
    // --- [LIFETIME]

    UserInterfaceEngine(
        std::weak_ptr<State> state, RasmRhinoHandle handle, std::vector<std::unique_ptr<CRhinoAnimatingDouble>> values, RasmRhinoUserInterfaceKind kind, bool wheel, bool scroll) noexcept
        : state_{std::move(state)}, values_{std::move(values)}, handle_{handle}, kind_{kind}, wheel_{wheel}, scroll_{scroll} {}

    UserInterfaceEngine(const UserInterfaceEngine&) = delete("Rhino holds an object at the address its document received");
    UserInterfaceEngine(UserInterfaceEngine&&) = delete("Rhino holds an object at the address its document received");
    auto operator=(const UserInterfaceEngine&) -> UserInterfaceEngine& = delete("Rhino holds an object at the address its document received");
    auto operator=(UserInterfaceEngine&&) -> UserInterfaceEngine& = delete("Rhino holds an object at the address its document received");

    // --- [VALUES]

    auto kind() const noexcept -> RasmRhinoUserInterfaceKind { return kind_; }

    auto value_count() const noexcept -> std::size_t { return values_.size(); }

    auto set_value(std::uint32_t value, double to) -> std::expected<void, Refusal> {
        if (value >= values_.size()) {
            return std::unexpected{Refusal::Outside};
        }
        values_[value]->SetValue(to);
        return {};
    }

    auto animate(CRhinoUserInterfaceObject& object, std::uint32_t value, double target, double duration, AnimationStyle style) -> std::expected<void, Refusal> {
        return value >= values_.size() ? std::unexpected{Refusal::Outside}
                                       : document_of(object.DocumentRuntimeSerialNumber()).transform([this, &object, value, target, duration, style](CRhinoDoc& document) {
                                             object.Animate(*values_[value], target, duration, style, &document);
                                         });
    }

protected:
    // --- [LIFETIME]

    ~UserInterfaceEngine() {
        if (const std::shared_ptr<State> state = state_.lock()) {
            state->objects.release(handle_);
        }
    }

    // --- [DISPATCH]

    auto receives(RasmRhinoUserInterfaceEventKind kind) const noexcept -> bool { return (events_ & (1U << std::to_underlying(kind))) != 0U; }

    template <std::invocable Input>
        requires std::same_as<std::invoke_result_t<Input&>, RasmRhinoUserInterfaceInput>
    auto ask(RasmRhinoUserInterfaceEventKind kind, Input input, RasmRhinoUserInterfaceAnswer& answer) const -> RasmRhinoStatus {
        return receives(kind) ? rhino::ask(state_, &State::callbacks, handle_, event_of(kind, std::invoke(input), answer)) : RasmRhinoStatusDeclined;
    }

    template <std::invocable Input>
        requires std::same_as<std::invoke_result_t<Input&>, RasmRhinoUserInterfaceInput>
    auto notify(RasmRhinoUserInterfaceEventKind kind, Input input) const -> void {
        if (receives(kind)) {
            RasmRhinoUserInterfaceAnswer answer{};
            rhino::notify(state_, &State::callbacks, handle_, event_of(kind, std::invoke(input), answer));
        }
    }

    // --- [DEFINITION]

    auto adopt(CRhinoUserInterfaceObject& object, Definition definition) -> void {
        configure(object, definition);
        events_ = definition.events;
        object.SetReceivesMouseWheelEvents(wheel_ || receives(RasmRhinoUserInterfaceEventKindMouseWheel));
        object.SetReceivesTrackpadScrollEvents(scroll_ || receives(RasmRhinoUserInterfaceEventKindTrackpadScroll));
        curves_ = std::move(definition.curves);
    }

    // --- [CURVES]

    auto draw(CRhinoDisplayPipeline& pipeline) -> void {
        for (Curve& curve : curves_) {
            pipeline.DrawCurve(*curve.curve, curve.color, static_cast<float>(values_[curve.thickness_value]->Value()), &curve.cache);
        }
    }

    auto over(const CRhinoMouseEventArgs& mouse) const -> bool {
        return std::ranges::any_of(curves_, [&mouse](const Curve& curve) {
            double parameter{};
            return mouse.IsMouseOver(*curve.curve, parameter);
        });
    }

    auto depth(const ON_Plane& camera, double base_depth) const -> double {
        return std::ranges::fold_left(curves_ | std::views::transform([&camera](const Curve& curve) {
                                          double closest{};
                                          double farthest{};
                                          return camera.GetDistanceToBoundingBox(curve.curve->BoundingBox(), &closest, &farthest) ? closest : ON_UNSET_VALUE;
                                      }),
                                      base_depth,
                                      [](double left, double right) { return ON_IsValid(left) && (!ON_IsValid(right) || left <= right) ? left : right; });
    }

private:
    auto event_of(RasmRhinoUserInterfaceEventKind kind, const RasmRhinoUserInterfaceInput& input, RasmRhinoUserInterfaceAnswer& answer) const noexcept -> RasmRhinoUserInterfaceEvent {
        return {.input = input, .answer = &answer, .object = {.handle = handle_}, .kind = kind};
    }

    std::weak_ptr<State> state_;
    std::vector<std::unique_ptr<CRhinoAnimatingDouble>> values_;
    std::vector<Curve> curves_;
    RasmRhinoHandle handle_;
    RasmRhinoUserInterfaceKind kind_;
    std::uint32_t events_{};
    bool wheel_;
    bool scroll_;
};

template <UserInterfaceBase Base>
class Dispatching : public Base, public UserInterfaceEngine {
public:
    Dispatching(std::weak_ptr<State> state, RasmRhinoHandle handle, std::vector<std::unique_ptr<CRhinoAnimatingDouble>> values, RasmRhinoUserInterfaceKind kind)
        : UserInterfaceEngine{std::move(state), handle, std::move(values), kind, this->ReceivesMouseWheelEvents(), this->ReceivesTrackpadScrollEvents()} {}

protected:
    auto encode(const CRhinoMouseEventArgs& mouse) const -> RasmRhinoMouse {
        if constexpr (std::derived_from<Base, CRhinoUserInterfaceControl>) {
            const ON_4fRect rect = this->ComputedRect(mouse.Pipeline(), true);
            return mouse_of(mouse, mouse.MousePositionClientLP(ON_4iRect{static_cast<int>(rect.left), static_cast<int>(rect.top), static_cast<int>(rect.right), static_cast<int>(rect.bottom)}));
        } else {
            return mouse_of(mouse, mouse.MousePositionLP());
        }
    }

    template <std::invocable Run, std::invocable Input>
    auto forward(RasmRhinoUserInterfaceEventKind kind, Run run, Input input) -> void {
        const ProtectedRegion region;
        std::invoke(run);
        this->notify(kind, std::move(input));
    }
};

template <UserInterfaceBase Base>
class Dragging : public Dispatching<Base> {
public:
    using Dispatching<Base>::Dispatching;
};

template <GripBase Base>
class Dragging<Base> : public Dispatching<Base> {
public:
    using Dispatching<Base>::Dispatching;

    void OnDrag(const ON_3dPoint& point, const CRhinoMouseEventArgs& mouse) override {
        const ProtectedRegion region;
        RasmRhinoUserInterfaceAnswer answer{.point = std::bit_cast<RasmRhinoPoint>(point)};
        const RasmRhinoStatus status = this->ask(
            RasmRhinoUserInterfaceEventKindDrag,
            [this, &mouse, &point] { return RasmRhinoUserInterfaceInput{.drag = {.mouse = this->encode(mouse), .point = std::bit_cast<RasmRhinoPoint>(point)}}; },
            answer);
        if (status != RasmRhinoStatusMissing) {
            Base::OnDrag(status == RasmRhinoStatusDone ? std::bit_cast<ON_3dPoint>(answer.point) : point, mouse);
        }
    }
};

template <UserInterfaceBase Base>
class Handler : public Dragging<Base> {
public:
    using Dragging<Base>::Dragging;
};

template <RotationGripBase Base>
class Handler<Base> : public Dragging<Base> {
public:
    using Dragging<Base>::Dragging;

    void OnRotationDrag(double angle, const CRhinoMouseEventArgs& mouse) override {
        const ProtectedRegion region;
        RasmRhinoUserInterfaceAnswer answer{.angle = angle};
        const RasmRhinoStatus status = this->ask(
            RasmRhinoUserInterfaceEventKindRotationDrag, [this, &mouse, angle] { return RasmRhinoUserInterfaceInput{.rotation_drag = {.mouse = this->encode(mouse), .angle = angle}}; }, answer);
        if (status != RasmRhinoStatusMissing) {
            Base::OnRotationDrag(status == RasmRhinoStatusDone ? answer.angle : angle, mouse);
        }
    }
};

template <TextBoxBase Base>
class Handler<Base> : public Dragging<Base> {
public:
    using Dragging<Base>::Dragging;

    void OnTextChanged() override {
        forward_text(RasmRhinoUserInterfaceEventKindTextChanged, [this] { Base::OnTextChanged(); });
    }

    void OnTextCommitted() override {
        forward_text(RasmRhinoUserInterfaceEventKindTextCommitted, [this] { Base::OnTextCommitted(); });
    }

    void OnEditCanceled() override {
        forward_text(RasmRhinoUserInterfaceEventKindEditCanceled, [this] { Base::OnEditCanceled(); });
    }

private:
    template <std::invocable Run>
    auto forward_text(RasmRhinoUserInterfaceEventKind kind, Run run) -> void {
        this->forward(kind, std::move(run), [this] { return RasmRhinoUserInterfaceInput{.text = {.text = &this->Text()}}; });
    }
};

}

template <typename Base>
class DefinedUserInterfaceObject final : public Handler<Base> {
public:
    // --- [LIFETIME]

    DefinedUserInterfaceObject(std::weak_ptr<State> state, RasmRhinoHandle handle, std::vector<std::unique_ptr<CRhinoAnimatingDouble>> values, Definition definition)
        : Handler<Base>{std::move(state), handle, std::move(values), definition.kind} {
        apply(std::move(definition));
    }

    // --- [DRAWING]

    void Draw(CRhinoDisplayPipeline& pipeline) override {
        Base::Draw(pipeline);
        this->draw(pipeline);
    }

    auto IsMouseOver(const CRhinoMouseEventArgs& mouse) -> bool override { return Base::IsMouseOver(mouse) || this->over(mouse); }

    auto CameraDepth(const ON_Plane& camera) const -> double override { return this->depth(camera, Base::CameraDepth(camera)); }

    // --- [MOUSE]

    void OnMouseEnter(const CRhinoMouseEventArgs& mouse) override {
        forward_mouse(RasmRhinoUserInterfaceEventKindMouseEnter, mouse, [this, &mouse] { Base::OnMouseEnter(mouse); });
    }

    void OnMouseLeave(const CRhinoMouseEventArgs& mouse) override {
        forward_mouse(RasmRhinoUserInterfaceEventKindMouseLeave, mouse, [this, &mouse] { Base::OnMouseLeave(mouse); });
    }

    void OnMouseDown(const CRhinoMouseEventArgs& mouse) override {
        forward_mouse(RasmRhinoUserInterfaceEventKindMouseDown, mouse, [this, &mouse] {
            Base::OnMouseDown(mouse);
            if (this->AcceptsKeyboardFocus() && !this->HasKeyboardFocus()) {
                this->SetKeyboardFocus(mouse.Document(), CRhinoUserInterfaceObject::FocusReason::Pointer);
            }
        });
    }

    void OnMouseMove(const CRhinoMouseEventArgs& mouse) override {
        forward_mouse(RasmRhinoUserInterfaceEventKindMouseMove, mouse, [this, &mouse] { Base::OnMouseMove(mouse); });
    }

    void OnMouseUp(const CRhinoMouseEventArgs& mouse) override {
        forward_mouse(RasmRhinoUserInterfaceEventKindMouseUp, mouse, [this, &mouse] { Base::OnMouseUp(mouse); });
    }

    void OnMouseClick(const CRhinoMouseEventArgs& mouse) override {
        forward_mouse(RasmRhinoUserInterfaceEventKindMouseClick, mouse, [this, &mouse] { Base::OnMouseClick(mouse); });
    }

    void OnMouseDoubleClick(const CRhinoMouseEventArgs& mouse) override {
        forward_mouse(RasmRhinoUserInterfaceEventKindMouseDoubleClick, mouse, [this, &mouse] { Base::OnMouseDoubleClick(mouse); });
    }

    void OnMouseWheel(const CRhinoMouseEventArgs& mouse, int delta) override {
        this->forward(
            RasmRhinoUserInterfaceEventKindMouseWheel,
            [this, &mouse, delta] { Base::OnMouseWheel(mouse, delta); },
            [this, &mouse, delta] { return RasmRhinoUserInterfaceInput{.mouse_wheel = {.mouse = this->encode(mouse), .delta = delta}}; });
    }

    void OnTrackpadScroll(const CRhinoMouseEventArgs& mouse, float horizontal, float vertical) override {
        this->forward(
            RasmRhinoUserInterfaceEventKindTrackpadScroll,
            [this, &mouse, horizontal, vertical] { Base::OnTrackpadScroll(mouse, horizontal, vertical); },
            [this, &mouse, horizontal, vertical] { return RasmRhinoUserInterfaceInput{.trackpad_scroll = {.mouse = this->encode(mouse), .horizontal = horizontal, .vertical = vertical}}; });
    }

    auto OnRunCommand(const CRhinoCommandContext& context, const CRhinoMouseEventArgs& mouse) -> CRhinoCommand::result override {
        const ProtectedRegion region;
        RasmRhinoUserInterfaceAnswer answer{.result = RasmRhinoCommandResultSuccess};
        const RasmRhinoStatus status = this->ask(
            RasmRhinoUserInterfaceEventKindRunCommand,
            [this, &context, &mouse] {
                return RasmRhinoUserInterfaceInput{.command = {.mouse = this->encode(mouse), .document = context.m_rhino_doc_sn, .style = static_cast<RasmRhinoCommandStyle>(context.m_style)}};
            },
            answer);
        return status == RasmRhinoStatusDeclined ? Base::OnRunCommand(context, mouse)
               : status == RasmRhinoStatusDone   ? command_result_of(answer.result).value_or(CRhinoCommand::failure)
                                                 : CRhinoCommand::failure;
    }

    // --- [KEYBOARD]

    auto OnKeyDown(unsigned int key, unsigned int flags) -> bool override {
        return forward_key(RasmRhinoUserInterfaceEventKindKeyDown, key, flags, [this, key, flags] { return Base::OnKeyDown(key, flags); });
    }

    auto OnCharacter(unsigned int character, unsigned int flags) -> bool override {
        return forward_key(RasmRhinoUserInterfaceEventKindCharacter, character, flags, [this, character, flags] { return Base::OnCharacter(character, flags); });
    }

    void OnKeyboardFocusChanged(bool focused) override {
        this->forward(
            focused ? RasmRhinoUserInterfaceEventKindKeyboardFocusGained : RasmRhinoUserInterfaceEventKindKeyboardFocusLost,
            [this, focused] { Base::OnKeyboardFocusChanged(focused); },
            [focused] { return focused ? RasmRhinoUserInterfaceInput{.focus = static_cast<RasmRhinoFocusReason>(CRhinoUserInterfaceObject::KeyboardFocusReason())} : RasmRhinoUserInterfaceInput{}; });
    }

    auto AcceptsKeyboardFocus() const -> bool override {
        return Base::AcceptsKeyboardFocus() || this->receives(RasmRhinoUserInterfaceEventKindKeyDown) || this->receives(RasmRhinoUserInterfaceEventKindCharacter);
    }

    // --- [FACE]

    auto define(Definition definition) -> std::expected<void, Refusal> {
        if (definition.kind != this->kind()) {
            return std::unexpected{Refusal::Mismatched};
        }
        apply(std::move(definition));
        return {};
    }

    auto focus(RasmRhinoFocusChange change) -> std::expected<void, Refusal> {
        return document_of(this->DocumentRuntimeSerialNumber()).and_then([this, change](CRhinoDoc& document) -> std::expected<void, Refusal> {
            switch (change) {
            case RasmRhinoFocusChangeTake:
                this->SetKeyboardFocus(&document, CRhinoUserInterfaceObject::FocusReason::Unknown);
                return {};
            case RasmRhinoFocusChangeRelease:
                this->ReleaseKeyboardFocus(&document);
                return {};
            case RasmRhinoFocusChangeNext:
            case RasmRhinoFocusChangePrevious:
                return this->MoveKeyboardFocusToSibling(change == RasmRhinoFocusChangeNext, &document) ? std::expected<void, Refusal>{} : std::unexpected{Refusal::Declined};
            }
            return std::unexpected{Refusal::Invalid};
        });
    }

    auto capture_mouse() -> std::expected<void, Refusal> {
        return document_of(this->DocumentRuntimeSerialNumber()).transform([this](CRhinoDoc& document) { this->SetMouseCapture(&document); });
    }

private:
    // --- [DISPATCH]

    template <std::invocable Run>
    auto forward_mouse(RasmRhinoUserInterfaceEventKind kind, const CRhinoMouseEventArgs& mouse, Run run) -> void {
        this->forward(kind, std::move(run), [this, &mouse] { return RasmRhinoUserInterfaceInput{.mouse = this->encode(mouse)}; });
    }

    template <std::invocable Run>
        requires std::same_as<std::invoke_result_t<Run&>, bool>
    auto forward_key(RasmRhinoUserInterfaceEventKind kind, unsigned int key, unsigned int flags, Run run) -> bool {
        const ProtectedRegion region;
        RasmRhinoUserInterfaceAnswer answer{};
        return std::invoke(run) || this->ask(kind, [key, flags] { return RasmRhinoUserInterfaceInput{.key = {.key = key, .flags = flags}}; }, answer) == RasmRhinoStatusDone;
    }

    // --- [DEFINITION]

    auto apply(Definition definition) -> void {
        definition.properties.visit([this](const auto& properties) {
            if constexpr (requires(Base& base) { configure(base, properties); }) {
                configure(static_cast<Base&>(*this), properties);
            }
        });
        this->adopt(*this, std::move(definition));
    }
};

State::~State() {
    for (const auto entry : objects.entries()) {
        const CRhinoUserInterfaceObject& held = entry.value.get().target.visit([](auto object) -> const CRhinoUserInterfaceObject& { return object.get(); });
        CRhinoDoc* const document = CRhinoDoc::FromRuntimeSerialNumber(held.DocumentRuntimeSerialNumber());
        if (document != nullptr) {
            document->RemoveUserInterfaceObject(held.RuntimeSerialNumber());
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

namespace {

// --- [OBJECTS]

template <typename Operation>
auto with_object(State& state, RasmRhinoUserInterfaceObjectHandle object, Operation operation) {
    const ProtectedRegion region;
    return state.objects.find(object.handle).transform([](const UserInterfaceObject& entry) { return entry.target; }).and_then([&operation](const Target& target) {
        return target.visit([&operation](auto held) { return std::invoke(operation, held.get()); });
    });
}

template <typename Base>
auto entry_of(CRhinoDoc& document, const std::shared_ptr<State>& state, RasmRhinoHandle handle, Addition addition) -> std::expected<UserInterfaceObject, Refusal> {
    auto defined = std::make_unique<DefinedUserInterfaceObject<Base>>(state, handle, std::move(addition.values), std::move(addition.definition));
    DefinedUserInterfaceObject<Base>& held = *defined;
    std::shared_ptr<CRhinoUserInterfaceObject> owner{defined.release(), [](CRhinoUserInterfaceObject* released) { ProtectedRegion::retire(std::unique_ptr<CRhinoUserInterfaceObject>{released}); }};
    return document.AddUserInterfaceObject(std::move(owner), addition.group)
               ? std::expected<UserInterfaceObject, Refusal>{UserInterfaceObject{.registration = Registration{addition.callbacks}, .target = std::ref(held)}}
               : std::unexpected{Refusal::Declined};
}

auto entry_of(CRhinoDoc& document, const std::shared_ptr<State>& state, RasmRhinoHandle handle, Addition addition) -> std::expected<UserInterfaceObject, Refusal> {
    switch (addition.definition.kind) {
    case RasmRhinoUserInterfaceKindObject:
        return entry_of<CRhinoUserInterfaceObject>(document, state, handle, std::move(addition));
    case RasmRhinoUserInterfaceKindGrip:
        return entry_of<CRhinoGripUserInterfaceObject>(document, state, handle, std::move(addition));
    case RasmRhinoUserInterfaceKindDirectionGrip:
        return entry_of<CRhinoDirectionGripUserInterfaceObject>(document, state, handle, std::move(addition));
    case RasmRhinoUserInterfaceKindRotationGrip:
        return entry_of<CRhinoRotationGripUserInterfaceObject>(document, state, handle, std::move(addition));
    case RasmRhinoUserInterfaceKindTextDot:
        return entry_of<CRhinoTextDotUserInterfaceObject>(document, state, handle, std::move(addition));
    case RasmRhinoUserInterfaceKindTextBox:
        return entry_of<CRhinoUserInterfaceTextBox>(document, state, handle, std::move(addition));
    }
    std::unreachable();
}

auto addition_of(const RasmRhinoUserInterfaceDefinition& face, std::span<const double> values, const RasmRhinoUuid& group, const RasmRhinoUserInterfaceCallbacks& callbacks)
    -> std::expected<Addition, Refusal> {
    return definition_of(face, values.size()).transform([values, &group, &callbacks](Definition definition) {
        return Addition{
            .definition = std::move(definition),
            .values = values | std::views::transform([](double value) { return std::make_unique<CRhinoAnimatingDouble>(value); }) | std::ranges::to<std::vector>(),
            .group = std::bit_cast<ON_UUID>(group),
            .callbacks = callbacks,
        };
    });
}

auto add_object(const std::shared_ptr<State>& state, std::uint32_t document, Addition addition) -> std::expected<RasmRhinoUserInterfaceObjectHandle, Refusal> {
    return document_of(document)
        .and_then(
            [&state, &addition](CRhinoDoc& found) { return state->objects.add([&found, &state, &addition](RasmRhinoHandle handle) { return entry_of(found, state, handle, std::move(addition)); }); })
        .transform([](RasmRhinoHandle handle) { return RasmRhinoUserInterfaceObjectHandle{.handle = handle}; });
}

auto define_object(State& state, RasmRhinoUserInterfaceObjectHandle object, const RasmRhinoUserInterfaceDefinition& face) -> std::expected<void, Refusal> {
    return with_object(state, object, [&face](auto& held) { return definition_of(face, held.value_count()).and_then([&held](Definition definition) { return held.define(std::move(definition)); }); });
}

auto remove_object(State& state, RasmRhinoUserInterfaceObjectHandle object) -> std::expected<void, Refusal> {
    return with_object(state,
                       object,
                       [](const CRhinoUserInterfaceObject& held) {
                           return document_of(held.DocumentRuntimeSerialNumber()).and_then([serial = held.RuntimeSerialNumber()](CRhinoDoc& document) {
                               return document.RemoveUserInterfaceObject(serial) ? std::expected<void, Refusal>{} : std::unexpected{Refusal::Declined};
                           });
                       })
        .transform([&state, object] { state.objects.release(object.handle); });
}

// --- [TEXT_BOXES]

template <std::invocable<CRhinoUserInterfaceTextBox&> Operation>
auto with_text_box(State& state, RasmRhinoUserInterfaceObjectHandle object, Operation operation) {
    return with_object(state, object, [&operation]<typename Held>(Held& held) -> std::invoke_result_t<Operation&, CRhinoUserInterfaceTextBox&> {
        if constexpr (std::derived_from<Held, CRhinoUserInterfaceTextBox>) {
            return std::invoke(operation, held);
        } else {
            return std::unexpected{Refusal::Mismatched};
        }
    });
}

auto selection_of(const CRhinoUserInterfaceTextBox& box, ON_wString& text) -> std::expected<RasmRhinoTextSelection, Refusal> {
    text = box.SelectedText();
    return RasmRhinoTextSelection{.start = box.SelectionStart(), .length = box.SelectionLength()};
}

auto edit_clipboard(CRhinoUserInterfaceTextBox& box, RasmRhinoClipboardEdit edit) -> std::expected<void, Refusal> {
    const auto changed = [](bool done) { return done ? std::expected<void, Refusal>{} : std::unexpected{Refusal::Declined}; };
    switch (edit) {
    case RasmRhinoClipboardEditCopy:
        return changed(box.CopyToClipboard());
    case RasmRhinoClipboardEditCut:
        return changed(box.CutToClipboard());
    case RasmRhinoClipboardEditPaste:
        return changed(box.PasteFromClipboard());
    }
    return std::unexpected{Refusal::Invalid};
}

}

// --- [COMPOSITION] ---------------------------------------------------------------------

extern "C" RasmRhinoStatus rasm_rhino_ui_object_add(RasmRhinoSession* _Nonnull session,
                                                    uint32_t document,
                                                    RasmRhinoUuid group,
                                                    const RasmRhinoUserInterfaceDefinition* _Nonnull definition,
                                                    const double* _Nullable values,
                                                    size_t value_count,
                                                    RasmRhinoUserInterfaceCallbacks callbacks,
                                                    RasmRhinoUserInterfaceObjectHandle* _Nonnull object) noexcept {
    const std::shared_ptr<State>& state = session->ui;
    const auto added = elements_of(values, value_count)
                           .and_then([definition, &group, &callbacks](std::span<const double> held) { return addition_of(*definition, held, group, callbacks); })
                           .and_then([&state, document](Addition addition) { return add_object(state, document, std::move(addition)); });
    return status_of(added, *object);
}

extern "C" RasmRhinoStatus
rasm_rhino_ui_object_define(RasmRhinoSession* _Nonnull session, RasmRhinoUserInterfaceObjectHandle object, const RasmRhinoUserInterfaceDefinition* _Nonnull definition) noexcept {
    return status_of(define_object(*session->ui, object, *definition));
}

extern "C" RasmRhinoStatus rasm_rhino_ui_object_remove(RasmRhinoSession* _Nonnull session, RasmRhinoUserInterfaceObjectHandle object) noexcept {
    return status_of(remove_object(*session->ui, object));
}

extern "C" RasmRhinoStatus rasm_rhino_ui_object_state_read(RasmRhinoSession* _Nonnull session, RasmRhinoUserInterfaceObjectHandle object, RasmRhinoUserInterfaceState* _Nonnull state) noexcept {
    return status_of(with_object(*session->ui, object, [](const CRhinoUserInterfaceObject& held) -> std::expected<RasmRhinoUserInterfaceState, Refusal> { return state_of(held); }), *state);
}

extern "C" RasmRhinoStatus
rasm_rhino_ui_object_animate(RasmRhinoSession* _Nonnull session, RasmRhinoUserInterfaceObjectHandle object, uint32_t value, double target, double duration, RasmRhinoAnimationStyle style) noexcept {
    State& state = *session->ui;
    return status_of(animation_style_of(style).and_then([&state, object, value, target, duration](AnimationStyle decoded) {
        return with_object(state, object, [value, target, duration, decoded](auto& held) { return held.animate(held, value, target, duration, decoded); });
    }));
}

extern "C" RasmRhinoStatus rasm_rhino_ui_object_value_set(RasmRhinoSession* _Nonnull session, RasmRhinoUserInterfaceObjectHandle object, uint32_t value, double to) noexcept {
    return status_of(with_object(*session->ui, object, [value, to](UserInterfaceEngine& held) { return held.set_value(value, to); }));
}

extern "C" RasmRhinoStatus rasm_rhino_ui_object_focus(RasmRhinoSession* _Nonnull session, RasmRhinoUserInterfaceObjectHandle object, RasmRhinoFocusChange change) noexcept {
    return status_of(with_object(*session->ui, object, [change](auto& held) { return held.focus(change); }));
}

extern "C" RasmRhinoStatus rasm_rhino_ui_object_mouse_capture_set(RasmRhinoSession* _Nonnull session, RasmRhinoUserInterfaceObjectHandle object) noexcept {
    return status_of(with_object(*session->ui, object, [](auto& held) { return held.capture_mouse(); }));
}

extern "C" RasmRhinoStatus rasm_rhino_ui_object_command_run(RasmRhinoSession* _Nonnull session, RasmRhinoUserInterfaceObjectHandle object, const void* _Nonnull arguments) noexcept {
    const auto& mouse = *static_cast<const CRhinoMouseEventArgs*>(arguments);
    return status_of(with_object(*session->ui, object, [&mouse](CRhinoUserInterfaceObject& held) -> std::expected<void, Refusal> {
        held.RunCommand(mouse);
        return {};
    }));
}

extern "C" RasmRhinoStatus
rasm_rhino_ui_text_box_selection_read(RasmRhinoSession* _Nonnull session, RasmRhinoUserInterfaceObjectHandle object, RasmRhinoTextSelection* _Nonnull selection, void* _Nonnull text) noexcept {
    return status_of(with_text_box(*session->ui, object, [text](const CRhinoUserInterfaceTextBox& box) { return selection_of(box, *static_cast<ON_wString*>(text)); }), *selection);
}

extern "C" RasmRhinoStatus rasm_rhino_ui_text_box_selection_set(RasmRhinoSession* _Nonnull session, RasmRhinoUserInterfaceObjectHandle object, RasmRhinoTextSelection selection) noexcept {
    return status_of(with_text_box(*session->ui, object, [selection](CRhinoUserInterfaceTextBox& box) -> std::expected<void, Refusal> {
        box.SetSelection(selection.start, selection.length);
        return {};
    }));
}

extern "C" RasmRhinoStatus rasm_rhino_ui_text_box_selection_clear(RasmRhinoSession* _Nonnull session, RasmRhinoUserInterfaceObjectHandle object) noexcept {
    return status_of(with_text_box(*session->ui, object, [](CRhinoUserInterfaceTextBox& box) -> std::expected<void, Refusal> {
        box.ClearSelection();
        return {};
    }));
}

extern "C" RasmRhinoStatus rasm_rhino_ui_text_box_clipboard_edit(RasmRhinoSession* _Nonnull session, RasmRhinoUserInterfaceObjectHandle object, RasmRhinoClipboardEdit edit) noexcept {
    return status_of(with_text_box(*session->ui, object, [edit](CRhinoUserInterfaceTextBox& box) { return edit_clipboard(box, edit); }));
}

}
