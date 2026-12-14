#include "rhino/interactive/hosts/overlay/cells.hpp"

#include <boost/scope/scope_exit.hpp>
#include <magic_enum/magic_enum_flags.hpp>

#include <algorithm>
#include <array>
#include <cmath>
#include <concepts>
#include <cstdint>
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

struct Caption {
    std::shared_ptr<const scene::Rows> rows;
    std::reference_wrapper<const rasm_rhino_style> style;
    double size;
    double dpi;
    scene::Run run;
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto cell_row_of(const std::shared_ptr<Overlay>& overlay, Cell cell) -> std::optional<Held_row<rasm_rhino_cell>> {
    return row_of(overlay == nullptr ? nullptr : overlay->list_of(cell.list), &scene::Rows::cells, cell.cell);
}

auto part_row_of(const std::shared_ptr<Overlay>& overlay, Part part) -> std::optional<Held_row<rasm_rhino_part>> {
    const auto found = row_of(overlay == nullptr ? nullptr : overlay->list_of(part.list), &scene::Rows::parts, part.part);
    return found && found->row.get().step.count != 0U ? found : std::nullopt;
}

auto state_of(const scene::List& list, bool faulted) -> rasm_rhino_style_state {
    return faulted                                                                                ? rasm_rhino_style_state_faulted
           : magic_enum::enum_flags_test(list.rows->presence, rasm_rhino_presence_flags_disabled) ? rasm_rhino_style_state_disabled
                                                                                                  : rasm_rhino_style_state_idle;
}

auto size_of(const ON_2fSize& assigned,
    const std::shared_ptr<Overlay>& overlay,
    Cell cell,
    scene::Clock::time_point now,
    std::invocable<const Held_row<rasm_rhino_cell>&, scene::Evaluation&> auto width) -> ON_2fSize {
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
        std::ranges::for_each(shown == nullptr ? std::nullopt : mouse_at(*shown, this->DocumentRuntimeSerialNumber()), [&](const CRhinoMouseEventArgs& mouse) {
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
        std::ranges::for_each(styled && (styled->refused || navigated) ? styled : std::nullopt, [&](const Field_style& field) {
            scene::outline(pipeline, this->ComputedRect(&pipeline, false), look_in(field, field.refused ? rasm_rhino_style_state_faulted : rasm_rhino_style_state_focused));
        });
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
        return contain([this] { return this->Size(); },
            [&] { return size_of(this->Size(), this->overlay(), cell_, now, [](const Held_row<rasm_rhino_cell>&, scene::Evaluation&) { return 1.0F; }); });
    }

protected:
    auto found() const -> std::optional<Held_row<rasm_rhino_cell>> { return cell_row_of(this->overlay(), cell_); }

    auto show_placeholder(const Held_row<rasm_rhino_cell>& held) -> void {
        const ON_wString& placeholder = scene::text_of(*held.rows, held.row.get().placeholder);
        std::ranges::for_each(borrowed(this->PlaceholderText() == placeholder ? nullptr : &placeholder), [this](const ON_wString& changed) { this->SetPlaceholderText(changed.Array()); });
    }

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
    }

    auto targets() const -> std::span<const Target> override { return target_; }

    auto port_of(const CRhinoDisplayPipeline& pipeline) const -> std::optional<ON_4iRect> override {
        return contain(std::optional<ON_4iRect>{}, [&] -> std::optional<ON_4iRect> { return scene::pixels_of(ComputedRect(&pipeline, false)); });
    }

    auto ComputeSize() const -> ON_2fSize override {
        const scene::Clock::time_point now = scene::Clock::now();
        return contain([this] { return Size(); }, [&] {
            return size_of(Size(), overlay(), cell_, now, [this](const Held_row<rasm_rhino_cell>& found, scene::Evaluation& evaluation) {
                const rasm_rhino_cell& row = found.row;
                const bool captioned = row.kind == rasm_rhino_cell_kind_row && row.caption.count != 0U
                                       && std::ranges::any_of(found.rows->cells, [&row](const rasm_rhino_cell& other) { return other.panel == row.panel && other.row == row.row && other.column != 0U; });
                const auto width = [&] {
                    const scene::Look look = scene::style_look_of(*found.list, evaluation, row.style, rasm_rhino_style_state_idle);
                    const Caption& caption = caption_of(found, look, caption_ ? caption_->dpi : 1.0);
                    return static_cast<float>(((caption.run.max.x - caption.run.min.x) / caption.dpi) + (2.0 * look.row.get().inset.x));
                };
                return captioned ? width() : 1.0F;
            });
        });
    }

    auto Draw(CRhinoDisplayPipeline& pipeline) -> void override {
        const scene::Clock::time_point now = scene::Clock::now();
        contain([&] { std::ranges::for_each(cell_row_of(overlay(), cell_), [&](const Held_row<rasm_rhino_cell>& found) { draw_cell(found, pipeline, now); }); });
    }

private:
    auto draw_cell(const Held_row<rasm_rhino_cell>& found, CRhinoDisplayPipeline& pipeline, scene::Clock::time_point now) -> void {
        const rasm_rhino_cell& row = found.row;
        scene::List& list = *found.list;
        const ON_4iRect port = scene::pixels_of(ComputedRect(&pipeline, false));
        const double dpi = scene::dpi_of(pipeline);
        const std::array size{port.Width() / dpi, port.Height() / dpi};
        const bool sized = row.kind != rasm_rhino_cell_kind_drawn || scene::ease(list, row.component, size, rasm_rhino_transition{}, now).has_value();
        std::ranges::for_each(borrowed(sized ? &pipeline : nullptr), [&](CRhinoDisplayPipeline& shown) { draw(shown, now); });
        std::ranges::for_each(borrowed(row.caption.count == 0U ? nullptr : &pipeline), [&](const CRhinoDisplayPipeline& shown) {
            const scene::Look look = scene::style_look_of(list, scene::evaluation_of(list, shown, now), row.style, state_of(list, false));
            const scene::Run& run = caption_of(found, look, dpi).run;
            scene::write(shown, run, ON_2dPoint{port.left + (look.row.get().inset.x * dpi), (0.5 * (port.top + port.bottom)) + std::midpoint(run.min.y, run.max.y)}, 0.0, look);
        });
    }

    auto caption_of(const Held_row<rasm_rhino_cell>& found, const scene::Look& look, double dpi) const -> const Caption& {
        const bool held = caption_ && caption_->rows == found.rows && &caption_->style.get() == &look.row.get()
                          && scene::identical(std::array{caption_->size, caption_->dpi}, std::array{look.font_size, dpi});
        const auto measured = [&] {
            const ON_wString& text = scene::text_of(*found.rows, found.row.get().caption);
            return std::optional{Caption{.rows = found.rows, .style = look.row, .size = look.font_size, .dpi = dpi, .run = scene::measure(text, *found.rows, look.row, look.font_size, dpi)}};
        };
        caption_ = held ? std::move(caption_) : measured();
        return *caption_;
    }

    Cell cell_;
    std::array<Target, 1U> target_{};
    mutable std::optional<Caption> caption_{};
};

class Cell_entry final : public Cell_field<CRhinoUserInterfaceTextBox> {
public:
    using Cell_field::Cell_field;

    auto redefined() -> void override {
        std::ranges::for_each(found(), [this](const Held_row<rasm_rhino_cell>& held) {
            show_placeholder(held);
            const ON_wString& text = scene::text_of(*held.rows, held.row.get().text);
            std::ranges::for_each(borrowed(HasKeyboardFocus() || Text() == text ? nullptr : &text), [this](const ON_wString& changed) { SetText(changed.Array()); });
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
                std::ranges::for_each(found(), [&](const Held_row<rasm_rhino_cell>& held) { raise(*shown, mouse, held.list->handle, held.row.get().edit, Text(), now); });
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
            std::ranges::for_each(borrowed(focused ? this : nullptr), [](Part_entry& entered) { entered.SelectAll(); });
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
                    const auto value = scene::parse(*held.rows, held.rows->formats[held.rows->components[component].format], Text(), document);
                    return value && commit(*shown, mouse, target.list, target.part, component, *value, now);
                };
                const auto held = part_row_of(shown, target);
                const CRhinoDoc* const document = mouse.Document();
                refused_ = held && document != nullptr && !enter(*held, *document);
                std::ranges::for_each(borrowed(refused_ ? nullptr : shown.get()), [this](Overlay& committed) { committed.end_typed(*this); });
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
            std::ranges::for_each(borrowed(std::ranges::equal(items, current) ? nullptr : &items), [this](const auto& changed) {
                synced([&] {
                    RemoveAllItems();
                    std::ranges::for_each(changed, [this](const ON_wString& item) { AddItem(item.Array()); });
                });
            });
            show_placeholder(held);
        });
    }

    auto OnSelectionChanged() -> void override {
        const scene::Clock::time_point now = scene::Clock::now();
        contain([&] {
            CRhinoUserInterfaceDropDown::OnSelectionChanged();
            const int selected = SelectedIndex();
            const auto chosen = !syncing_ && selected >= 0 ? found() : std::nullopt;
            std::ranges::for_each(chosen, [&](const Held_row<rasm_rhino_cell>& held) {
                with_mouse(now, [&](const std::shared_ptr<Overlay>& shown, const CRhinoMouseEventArgs& mouse) {
                    const bool committed = commit(*shown, mouse, held.list->handle, std::nullopt, held.row.get().component, selected, now);
                    std::ranges::for_each(borrowed(committed ? nullptr : held.list.get()), [](const scene::List& list) { scene::redraw(list); });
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
            std::ranges::for_each(!IsListOpen() && chosen != SelectedIndex() ? std::optional{chosen} : std::nullopt, [this](int index) { synced([&] { SetSelectedIndex(index); }); });
            return Field_style{.list = held.list, .style = row.style};
        });
    }

    auto synced(std::invocable auto work) -> void {
        const auto restored = boost::scope::make_scope_exit([this, prior = std::exchange(syncing_, true)] noexcept { syncing_ = prior; });
        std::invoke(work);
    }

    bool syncing_{};
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto cell_of(const std::shared_ptr<Overlay>& overlay, rasm_rhino_handle list, std::uint32_t cell, rasm_rhino_cell_kind kind) -> Child {
    const auto child = [&]<typename Control>(std::type_identity<Control>) {
        const auto made = std::make_shared<Control>(overlay, Cell{.list = list, .cell = cell});
        return Child{.control = made, .focusable = *made};
    };
    return kind == rasm_rhino_cell_kind_entry  ? child(std::type_identity<Cell_entry>{})
           : kind == rasm_rhino_cell_kind_list ? child(std::type_identity<Choice>{})
                                               : child(std::type_identity<Label>{});
}

auto typed_entry_of(const std::shared_ptr<Overlay>& overlay, Part part, const ON_3dPoint& at, const ON_wString& readout) -> std::shared_ptr<Typed_entry> {
    const auto entry = std::make_shared<Part_entry>(overlay, part);
    entry->SetTrackingPoint(at);
    entry->SetText(readout.Array());
    return entry;
}

}
