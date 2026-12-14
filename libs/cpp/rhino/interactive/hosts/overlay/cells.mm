#include "rhino/interactive/hosts/overlay/cells.hpp"

#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <concepts>
#include <cstdint>
#include <expected>
#include <functional>
#include <memory>
#include <numeric>
#include <optional>
#include <ranges>
#include <span>
#include <type_traits>
#include <utility>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/main_thread.hpp"
#include "rhino/core/runtime.h"
#include "rhino/interactive/gestures/drags.hpp"
#include "rhino/interactive/hosts/overlay/interactions.hpp"
#include "rhino/interactive/hosts/overlay/overlay.hpp"
#include "rhino/interactive/lists.h"
#include "rhino/interactive/scene/cache.hpp"
#include "rhino/interactive/scene/formats.hpp"
#include "rhino/interactive/scene/model.hpp"
#include "rhino/interactive/scene/screen.hpp"

namespace rasm::rhino::ui {

// --- [TYPES] ---------------------------------------------------------------------------

Focusable::~Focusable() = default;

Typed_entry::~Typed_entry() = default;

namespace {

// --- [MODELS] --------------------------------------------------------------------------

struct Cell {
    rasm_rhino_handle list;
    std::uint32_t cell;
};

struct Field_style {
    std::shared_ptr<scene::List> list;
    std::uint32_t style;
    bool refused{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto cell_row_of(const std::shared_ptr<Overlay>& overlay, Cell cell) -> std::optional<Held_row<rasm_rhino_cell>> {
    return row_of(overlay == nullptr ? nullptr : overlay->list_of(cell.list), &scene::Rows::cells, cell.cell);
}

auto part_row_of(const std::shared_ptr<Overlay>& overlay, Part part) -> std::optional<Held_row<rasm_rhino_part>> {
    const auto found = row_of(overlay == nullptr ? nullptr : overlay->list_of(part.list), &scene::Rows::parts, part.part);
    return found && found->row.get().step.count != 0U ? found : std::nullopt;
}

auto caption_text_of(const Held_row<rasm_rhino_cell>& held) -> std::optional<const ON_wString&> {
    const rasm_rhino_range caption = held.row.get().caption;
    return caption.count == 0U ? std::nullopt : std::optional<const ON_wString&>{scene::text_of(*held.rows, caption)};
}

auto state_of(const scene::List& list, bool faulted) -> rasm_rhino_style_state {
    return faulted                                                                                ? rasm_rhino_style_state_faulted
           : magic_enum::enum_flags_test(list.rows->presence, rasm_rhino_presence_flags_disabled) ? rasm_rhino_style_state_disabled
                                                                                                  : rasm_rhino_style_state_idle;
}

auto size_of(
    const ON_2fSize& assigned, const std::shared_ptr<Overlay>& overlay, Cell cell, scene::Clock::time_point now, std::invocable<const Held_row<rasm_rhino_cell>&, scene::Evaluation&> auto width)
    -> ON_2fSize {
    const auto set = [](float side) { return side >= 1.0F; };
    const auto natural = [&](const Held_row<rasm_rhino_cell>& found) {
        scene::Evaluation& evaluation = scene::viewless(*found.list, now);
        const auto height = static_cast<float>(evaluate(scene::Reader{*found.list, evaluation, 0U}, found.row.get().extent));
        return ON_2fSize{std::invoke(width, found, evaluation), height};
    };
    const bool fixed = set(assigned.cx) && set(assigned.cy);
    const ON_2fSize measured = fixed ? assigned : cell_row_of(overlay, cell).transform(natural).value_or(ON_2fSize{1.0F, 0.0F});
    return ON_2fSize{set(assigned.cx) ? assigned.cx : measured.cx, set(assigned.cy) ? assigned.cy : measured.cy};
}

auto decorate(const CRhinoUserInterfaceControl&, const scene::Look&) -> void {}

auto decorate(CRhinoUserInterfaceTextBox& box, const scene::Look& look) -> void {
    box.SetBorderColor(scene::with_opacity(look.stroke, look.opacity));
    box.SetSelectionColor(scene::with_opacity(look.halo, look.opacity));
}

// --- [SERVICES] ------------------------------------------------------------------------

template <std::derived_from<CRhinoUserInterfaceControl> Control>
class Field : public Focusable_object<Control> {
public:
    template <typename... Given>
    explicit Field(std::weak_ptr<Overlay> overlay, Given... given) noexcept
        : Focusable_object<Control>{given...}, overlay_{std::move(overlay)} {}

    auto Draw(CRhinoDisplayPipeline& pipeline) -> void override {
        const scene::Clock::time_point now = scene::Clock::now();
        contain([&] { draw_field(pipeline, now); });
    }

    auto enter(CRhinoDoc& document, Direction, scene::Clock::time_point) -> bool override {
        return contain(false, [&] {
            this->take_keyboard_focus(document, CRhinoUserInterfaceObject::FocusReason::Navigation);
            return true;
        });
    }

protected:
    auto overlay() const -> std::shared_ptr<Overlay> { return overlay_.lock(); }

    auto with_mouse(scene::Clock::time_point now, std::invocable<const std::shared_ptr<Overlay>&, const CRhinoMouseEventArgs&> auto work) const -> void {
        const Protected_region region;
        const std::shared_ptr<Overlay> shown = overlay();
        const auto pointed = [&] { return shown == nullptr ? std::nullopt : mouse_at(*shown, this->DocumentRuntimeSerialNumber()); };
        std::ranges::for_each(pointed(), [&](const CRhinoMouseEventArgs& mouse) {
            shown->last_at = now;
            std::invoke(work, shown, mouse);
        });
    }

private:
    auto draw_field(CRhinoDisplayPipeline& pipeline, scene::Clock::time_point now) -> void {
        const std::optional<Field_style> styled = refresh();
        const auto look_in = [&](const Field_style& field, rasm_rhino_style_state state) {
            return scene::style_look_of(*field.list, scene::evaluation_of(*field.list, pipeline, now), field.style, state);
        };
        std::ranges::for_each(styled, [&](const Field_style& field) {
            const scene::Look look = look_in(field, state_of(*field.list, field.refused));
            this->SetTextColor(scene::with_opacity(look.ink, look.opacity));
            this->SetBackgroundColor(scene::with_opacity(look.fill, look.opacity));
            this->SetTextHeight(static_cast<float>(look.font_size));
            decorate(static_cast<Control&>(*this), look);
        });
        Control::Draw(pipeline);
        const bool navigated = this->HasKeyboardFocus() && CRhinoUserInterfaceObject::KeyboardFocusReason() != CRhinoUserInterfaceObject::FocusReason::Pointer;
        const auto outlined = styled.and_then([navigated](const Field_style& field) {
            return field.refused ? std::optional{rasm_rhino_style_state_faulted} : navigated ? std::optional{rasm_rhino_style_state_focused} : std::nullopt;
        });
        std::ranges::for_each(outlined, [&](rasm_rhino_style_state state) { scene::outline(pipeline, this->ComputedRect(&pipeline, false), look_in(*styled, state)); });
    }

    virtual auto refresh() -> std::optional<Field_style> = 0;

    std::weak_ptr<Overlay> overlay_;
};

template <std::derived_from<CRhinoUserInterfaceControl> Control>
class Cell_field : public Field<Control> {
public:
    Cell_field(std::weak_ptr<Overlay> overlay, Cell cell) noexcept
        : Field<Control>{std::move(overlay)}, cell_{cell} {}

    auto ComputeSize() const -> ON_2fSize override {
        const scene::Clock::time_point now = scene::Clock::now();
        return contain([this] { return this->Size(); }, [&] { return size_of(this->Size(), this->overlay(), cell_, now, [](const Held_row<rasm_rhino_cell>&, scene::Evaluation&) { return 1.0F; }); });
    }

protected:
    auto found() const -> std::optional<Held_row<rasm_rhino_cell>> { return cell_row_of(this->overlay(), cell_); }

    auto show_placeholder(const Held_row<rasm_rhino_cell>& held) -> void { this->SetPlaceholderText(scene::text_of(*held.rows, held.row.get().placeholder).Array()); }

private:
    Cell cell_;
};

class Label final : public Defined_user_interface_object<CRhinoUserInterfaceLabel> {
public:
    Label(std::weak_ptr<Overlay> overlay, Cell cell) noexcept
        : Defined_user_interface_object{std::move(overlay)}, cell_{cell} {}

    auto redefined() -> void override {
        const auto found = cell_row_of(overlay(), cell_);
        target_.front() = Target{.list = cell_.list, .parts = found ? found->row.get().parts : rasm_rhino_range{}, .cell = true};
        paired_ = found && found->row.get().kind == rasm_rhino_cell_kind_row && std::ranges::any_of(found->rows->cells, [&row = found->row.get()](const rasm_rhino_cell& other) {
            return other.panel == row.panel && other.row == row.row && other.column != 0U;
        });
    }

    auto targets() const -> std::span<const Target> override { return target_; }

    auto port_of(const CRhinoDisplayPipeline& pipeline) const -> std::optional<ON_4iRect> override {
        return contain(std::optional<ON_4iRect>{}, [&] -> std::optional<ON_4iRect> { return scene::pixels_of(ComputedRect(&pipeline, false)); });
    }

    auto ComputeSize() const -> ON_2fSize override {
        const scene::Clock::time_point now = scene::Clock::now();
        return contain([this] { return Size(); },
            [&] {
                const auto shown = overlay();
                return size_of(Size(), shown, cell_, now, [&](const Held_row<rasm_rhino_cell>& found, scene::Evaluation& evaluation) {
                    const auto width = [&](const ON_wString& text) {
                        const scene::Look look = scene::style_look_of(*found.list, evaluation, found.row.get().style, rasm_rhino_style_state_idle);
                        const double dpi = viewport_for(*shown, DocumentRuntimeSerialNumber())
                                               .and_then([](const CRhinoViewport& viewport) { return borrowed<const CRhinoDisplayPipeline>(viewport.DisplayPipeline()); })
                                               .transform(scene::dpi_of)
                                               .value_or(1.0);
                        const scene::Run& run = run_of(measured_, found.rows, text, look, dpi);
                        return static_cast<float>(((run.max.x - run.min.x) / dpi) + (2.0 * look.row.get().inset.x));
                    };
                    return paired_ ? caption_text_of(found).transform(width).value_or(1.0F) : 1.0F;
                });
            });
    }

    auto Draw(CRhinoDisplayPipeline& pipeline) -> void override {
        const scene::Clock::time_point now = scene::Clock::now();
        contain([&] { std::ranges::for_each(cell_row_of(overlay(), cell_), [&](const Held_row<rasm_rhino_cell>& found) { return draw_cell(found, pipeline, now); }); });
    }

private:
    auto draw_cell(const Held_row<rasm_rhino_cell>& found, CRhinoDisplayPipeline& pipeline, scene::Clock::time_point now) -> std::expected<void, Refusal> {
        const rasm_rhino_cell& row = found.row;
        scene::List& list = *found.list;
        const ON_4iRect port = scene::pixels_of(ComputedRect(&pipeline, false));
        const double dpi = scene::dpi_of(pipeline);
        const std::array size{port.Width() / dpi, port.Height() / dpi};
        const auto sized = row.kind == rasm_rhino_cell_kind_drawn ? scene::ease(list, row.component, size, rasm_rhino_transition{}, now) : std::expected<void, Refusal>{};
        const auto drawn = sized.transform([&] { draw(pipeline, now); });
        std::ranges::for_each(caption_text_of(found), [&](const ON_wString& text) {
            const scene::Look look = scene::style_look_of(list, scene::evaluation_of(list, pipeline, now), row.style, state_of(list, false));
            const scene::Run& run = run_of(drawn_, found.rows, text, look, dpi);
            scene::write(pipeline, run, ON_2dPoint{port.left + (look.row.get().inset.x * dpi), (0.5 * (port.top + port.bottom)) + std::midpoint(run.min.y, run.max.y)}, 0.0, look);
        });
        return drawn;
    }

    static auto run_of(std::optional<input::Caption>& held [[clang::lifetimebound]], const std::shared_ptr<const scene::Rows>& rows, const ON_wString& text, const scene::Look& look, double dpi)
        -> const scene::Run& {
        return input::measured(held, {.text = text, .rows = rows, .style = &look.row.get(), .measures = {look.font_size, dpi}});
    }

    Cell cell_;
    std::array<Target, 1U> target_{};
    bool paired_{};
    std::optional<input::Caption> drawn_{};
    mutable std::optional<input::Caption> measured_{};
};

class Cell_entry final : public Cell_field<CRhinoUserInterfaceTextBox> {
public:
    using Cell_field::Cell_field;

    auto redefined() -> void override {
        std::ranges::for_each(found(), [this](const Held_row<rasm_rhino_cell>& held) {
            show_placeholder(held);
            const auto text = [&] { return HasKeyboardFocus() ? std::nullopt : std::optional{scene::text_of(*held.rows, held.row.get().text)}; };
            std::ranges::for_each(text(), [this](const ON_wString& shown) { SetText(shown.Array()); });
        });
    }

    auto OnKeyboardFocusChanged(bool focused) -> void override {
        contain([&] {
            CRhinoUserInterfaceTextBox::OnKeyboardFocusChanged(focused);
            focused ? SelectAll() : redefined();
        });
    }

    auto OnTextCommitted() -> void override {
        const scene::Clock::time_point now = scene::Clock::now();
        contain([&] {
            CRhinoUserInterfaceTextBox::OnTextCommitted();
            with_mouse(now, [&](const std::shared_ptr<Overlay>& shown, const CRhinoMouseEventArgs& mouse) {
                std::ranges::for_each(found(), [&](const Held_row<rasm_rhino_cell>& held) { return raise(*shown, mouse, held.list->handle, held.row.get().edit, Text(), now); });
            });
        });
    }

private:
    auto refresh() -> std::optional<Field_style> override {
        return found().transform([](const Held_row<rasm_rhino_cell>& held) { return Field_style{.list = held.list, .style = held.row.get().style}; });
    }
};

class Part_entry final : public Field<Typed_entry> {
public:
    Part_entry(std::weak_ptr<Overlay> overlay, Part part) noexcept
        : Field{std::move(overlay), part} {}

    auto OnKeyboardFocusChanged(bool focused) -> void override {
        contain([&] {
            Typed_entry::OnKeyboardFocusChanged(focused);
            const auto entered = [this] { return borrowed(HasKeyboardFocus() ? this : nullptr); };
            std::ranges::for_each(entered(), [](Part_entry& entry) { entry.SelectAll(); });
        });
    }

    auto OnTextChanged() -> void override {
        contain([&] {
            Typed_entry::OnTextChanged();
            refused_ = false;
        });
    }

    auto OnTextCommitted() -> void override {
        const scene::Clock::time_point now = scene::Clock::now();
        contain([&] {
            Typed_entry::OnTextCommitted();
            with_mouse(now, [&](const std::shared_ptr<Overlay>& shown, const CRhinoMouseEventArgs& mouse) {
                const auto enter = [&](const Held_row<rasm_rhino_part>& held, const CRhinoDoc& document) {
                    const std::uint32_t component = held.row.get().step.first;
                    return scene::parse(*held.rows, held.rows->formats[held.rows->components[component].format], Text(), document)
                        .transform_error([](const auto&) { return Refusal::invalid; })
                        .and_then([&](double value) { return commit(*shown, mouse, target.list, target.part, component, value, now); });
                };
                const auto held = part_row_of(shown, target);
                const CRhinoDoc* const document = mouse.Document();
                const auto entered = require(held && document != nullptr, Refusal::missing).and_then([&] { return enter(*held, *document); });
                refused_ = !entered.has_value();
                return entered.transform([&] { shown->end_typed(*this); });
            });
        });
    }

    auto OnEditCanceled() -> void override {
        contain([&] {
            Typed_entry::OnEditCanceled();
            const Protected_region region;
            const auto shown = overlay();
            refused_ = false;
            std::ranges::for_each(borrowed(shown.get()), [this](Overlay& canceled) { canceled.end_typed(*this); });
        });
    }

private:
    auto refresh() -> std::optional<Field_style> override {
        return part_row_of(overlay(), target).transform([this](const Held_row<rasm_rhino_part>& held) {
            return Field_style{.list = held.list, .style = held.row.get().readout_style, .refused = refused_};
        });
    }

    bool refused_{};
};

class Choice final : public Cell_field<CRhinoUserInterfaceDropDown> {
public:
    using Cell_field::Cell_field;

    auto redefined() -> void override {
        std::ranges::for_each(found(), [this](const Held_row<rasm_rhino_cell>& held) {
            const auto items = scene::slice(held.rows->texts, held.rows->formats[held.rows->components[held.row.get().component].format].items)
                               | std::views::transform([&held](rasm_rhino_range text) -> const ON_wString& { return scene::text_of(*held.rows, text); });
            const auto current = std::views::indices(ItemCount()) | std::views::transform([this](int index) { return Item(index); });
            const auto [added, stale] = std::ranges::mismatch(items, current);
            std::ranges::for_each(std::views::iota(static_cast<int>(stale - current.begin()), ItemCount()) | std::views::reverse, [this](int index) { RemoveItem(index); });
            std::ranges::for_each(std::ranges::subrange{added, items.end()}, [this](const ON_wString& item) { AddItem(item.Array()); });
            show_placeholder(held);
        });
    }

    auto OnSelectionChanged() -> void override {
        const scene::Clock::time_point now = scene::Clock::now();
        contain([&] {
            CRhinoUserInterfaceDropDown::OnSelectionChanged();
            const int selected = SelectedIndex();
            const auto chosen = [&] { return selected >= 0 ? found() : std::nullopt; };
            std::ranges::for_each(chosen(), [&](const Held_row<rasm_rhino_cell>& held) {
                with_mouse(now, [&](const std::shared_ptr<Overlay>& shown, const CRhinoMouseEventArgs& mouse) {
                    return commit(*shown, mouse, held.list->handle, std::nullopt, held.row.get().component, selected, now);
                });
            });
        });
    }

private:
    auto refresh() -> std::optional<Field_style> override {
        return found().transform([this](const Held_row<rasm_rhino_cell>& held) {
            const rasm_rhino_cell& row = held.row;
            const double rounded = std::round(held.list->values[row.component].current);
            const int chosen = rounded >= 0.0 && rounded < static_cast<double>(ItemCount()) ? static_cast<int>(rounded) : -1;
            const auto changed = [&] { return !IsListOpen() && chosen != SelectedIndex() ? std::optional{chosen} : std::nullopt; };
            std::ranges::for_each(changed(), [this](int index) { SetSelectedIndex(index); });
            return Field_style{.list = held.list, .style = row.style};
        });
    }
};

// --- [CONSTANTS]

struct Cell_kind {
    rasm_rhino_cell_kind kind;
    Child (*make)(const std::shared_ptr<Overlay>&, Cell);
};

template <std::derived_from<Focusable> Control>
auto child_of(const std::shared_ptr<Overlay>& overlay, Cell cell) -> Child {
    const auto made = std::make_shared<Control>(overlay, cell);
    return Child{.control = made, .focusable = *made};
}

constexpr std::array cell_kinds{
    Cell_kind{.kind = rasm_rhino_cell_kind_row, .make = child_of<Label>},
    Cell_kind{.kind = rasm_rhino_cell_kind_drawn, .make = child_of<Label>},
    Cell_kind{.kind = rasm_rhino_cell_kind_entry, .make = child_of<Cell_entry>},
    Cell_kind{.kind = rasm_rhino_cell_kind_list, .make = child_of<Choice>},
};

static_assert(scene::indexed(cell_kinds, &Cell_kind::kind));

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto cell_of(const std::shared_ptr<Overlay>& overlay, rasm_rhino_handle list, std::uint32_t cell, rasm_rhino_cell_kind kind) -> Child {
    return cell_kinds[std::to_underlying(kind)].make(overlay, Cell{.list = list, .cell = cell});
}

auto typed_entry_of(const std::shared_ptr<Overlay>& overlay, Part part, const ON_3dPoint& at, const ON_wString& readout) -> std::shared_ptr<Typed_entry> {
    const auto entry = std::make_shared<Part_entry>(overlay, part);
    entry->SetTrackingPoint(at);
    entry->SetText(readout.Array());
    return entry;
}

}
