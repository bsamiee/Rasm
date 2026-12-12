#if !__has_feature(objc_arc)
#error "Objective-C++ sources compile with -fobjc-arc"
#endif

#include "rhino/interactive/hosts/overlay/cells.hpp"

#include <boost/scope/scope_exit.hpp>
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
#include <utility>
#include <variant>
#include <vector>

#include "rhino/core/boundary.hpp"
#include "rhino/core/decoding.hpp"
#include "rhino/core/main_thread.hpp"
#include "rhino/core/runtime.h"
#include "rhino/core/status.hpp"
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

struct Commit : std::variant<Cell, Part> {
    using variant::variant;
};

struct Cell_row {
    std::shared_ptr<scene::List> list;
    std::shared_ptr<const scene::Rows> rows;
    std::reference_wrapper<const rasm_rhino_cell> row;
};

struct Field_style {
    std::shared_ptr<scene::List> list;
    std::uint32_t style;
    bool refused{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto cell_row_of(const std::shared_ptr<Overlay>& overlay, Cell cell) -> std::optional<Cell_row> {
    const std::shared_ptr<scene::List> found = overlay == nullptr ? nullptr : overlay->list_of(cell.list);
    return found == nullptr || cell.cell >= found->rows->cells.size() ? std::nullopt : std::optional{Cell_row{.list = found, .rows = found->rows, .row = std::cref(found->rows->cells[cell.cell])}};
}

auto part_row_of(const std::shared_ptr<Overlay>& overlay, Part part) -> std::shared_ptr<scene::List> {
    const std::shared_ptr<scene::List> found = overlay == nullptr ? nullptr : overlay->list_of(part.list);
    return found != nullptr && part.part < found->rows->parts.size() && found->rows->parts[part.part].step.count != 0U ? found : nullptr;
}

auto state_of(const scene::List& list, bool faulted) -> rasm_rhino_style_state {
    return faulted                                                                                ? rasm_rhino_style_state_faulted
           : magic_enum::enum_flags_test(list.rows->presence, rasm_rhino_presence_flags_disabled) ? rasm_rhino_style_state_disabled
                                                                                                  : rasm_rhino_style_state_idle;
}

auto size_of(const ON_2fSize& assigned, const std::shared_ptr<Overlay>& overlay, Cell cell, scene::Clock::time_point now) -> ON_2fSize {
    const auto set = [](float side) { return side >= 1.0F; };
    const auto natural = [now](const Cell_row& found) {
        const rasm_rhino_cell& row = found.row;
        scene::List& list = *found.list;
        scene::Evaluation& evaluation = scene::viewless(list, now);
        const auto height = static_cast<float>(evaluate(scene::Reader{list, evaluation, 0U}, row.extent));
        const bool captioned = row.kind == rasm_rhino_cell_kind_row && row.caption.count != 0U
                               && std::ranges::any_of(found.rows->cells, [&row](const rasm_rhino_cell& other) { return other.panel == row.panel && other.row == row.row && other.column != 0U; });
        const auto measured_width = [&] {
            const scene::Look look = scene::style_look_of(list, evaluation, row.style, rasm_rhino_style_state_idle);
            const rasm_rhino_style& style = look.row;
            const scene::Run run = scene::measure(scene::text_of(*found.rows, row.caption), *found.rows, style, look.font_size, 1.0);
            return static_cast<float>(run.max.x - run.min.x + (2.0 * style.inset.x));
        };
        return ON_2fSize{captioned ? measured_width() : 1.0F, height};
    };
    const bool fixed = set(assigned.cx) && set(assigned.cy);
    const ON_2fSize measured = fixed ? assigned : cell_row_of(overlay, cell).transform(natural).value_or(ON_2fSize{1.0F, 0.0F});
    return ON_2fSize{set(assigned.cx) ? assigned.cx : measured.cx, set(assigned.cy) ? assigned.cy : measured.cy};
}

// --- [SERVICES] ------------------------------------------------------------------------

template <std::derived_from<CRhinoUserInterfaceControl> Control>
class Field : public Control, public Focusable {
public:
    auto Draw(CRhinoDisplayPipeline& pipeline) -> void override {
        const scene::Clock::time_point now = scene::Clock::now();
        contain([&] { draw_field(pipeline, now); });
    }

    auto enter(CRhinoDoc& document, bool, scene::Clock::time_point) -> bool override {
        return contain(false, [&] {
            this->SetKeyboardFocus(&document, CRhinoUserInterfaceObject::FocusReason::Navigation);
            return true;
        });
    }

    auto take_keyboard_focus(CRhinoDoc& document, CRhinoUserInterfaceObject::FocusReason reason) -> void override { this->SetKeyboardFocus(&document, reason); }

    auto capture_mouse(CRhinoDoc& document) -> void override { this->SetMouseCapture(&document); }

    auto release_keyboard_focus(CRhinoDoc& document) -> void override { this->ReleaseKeyboardFocus(&document); }

private:
    auto draw_field(CRhinoDisplayPipeline& pipeline, scene::Clock::time_point now) -> void {
        const std::optional<Field_style> styled = refresh();
        std::ranges::for_each(styled, [&](const Field_style& field) {
            scene::List& list = *field.list;
            const scene::Look look = scene::style_look_of(list, scene::evaluation_of(list, pipeline, now), field.style, state_of(list, field.refused));
            this->SetTextColor(scene::with_opacity(look.ink, look.opacity));
            this->SetBackgroundColor(scene::with_opacity(look.fill, look.opacity));
            this->SetTextHeight(static_cast<float>(look.font_size));
            decorate(look);
        });
        Control::Draw(pipeline);
        const bool outlined = styled && (styled->refused || (this->HasKeyboardFocus() && CRhinoUserInterfaceObject::KeyboardFocusReason() != CRhinoUserInterfaceObject::FocusReason::Pointer));
        std::ranges::for_each(outlined ? styled : std::nullopt, [&](const Field_style& field) {
            scene::List& list = *field.list;
            const scene::Look look =
                scene::style_look_of(list, scene::evaluation_of(list, pipeline, now), field.style, field.refused ? rasm_rhino_style_state_faulted : rasm_rhino_style_state_focused);
            scene::outline(pipeline, this->ComputedRect(&pipeline, false), look);
        });
    }

    virtual auto decorate(const scene::Look&) -> void {}

    virtual auto refresh() -> std::optional<Field_style> = 0;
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
        return contain([this] { return Size(); }, [&] { return size_of(Size(), overlay(), cell_, now); });
    }

    auto Draw(CRhinoDisplayPipeline& pipeline) -> void override {
        const scene::Clock::time_point now = scene::Clock::now();
        contain([&] {
            std::ranges::for_each(cell_row_of(overlay(), cell_), [&](const Cell_row& found) {
                const rasm_rhino_cell& row = found.row;
                scene::List& list = *found.list;
                const ON_4iRect port = scene::pixels_of(ComputedRect(&pipeline, false));
                const double dpi = scene::dpi_of(pipeline);
                const std::array size{port.Width() / dpi, port.Height() / dpi};
                const bool sized = row.kind != rasm_rhino_cell_kind_drawn || scene::ease(list, row.component, size, rasm_rhino_transition{}, now).has_value();
                std::ranges::for_each(borrowed(sized ? &pipeline : nullptr), [&](CRhinoDisplayPipeline& target) { Defined_user_interface_object::Draw(target); });
                std::ranges::for_each(borrowed(row.caption.count != 0U ? &row : nullptr), [&](const rasm_rhino_cell& caption) {
                    const scene::Look look = scene::style_look_of(list, scene::evaluation_of(list, pipeline, now), caption.style, state_of(list, false));
                    const rasm_rhino_style& style = look.row;
                    const scene::Run run = scene::measure(scene::text_of(*found.rows, caption.caption), *found.rows, style, look.font_size, dpi);
                    scene::write(pipeline, run, ON_2dPoint{port.left + (style.inset.x * dpi), (0.5 * (port.top + port.bottom)) + std::midpoint(run.min.y, run.max.y)}, 0.0, look);
                });
            });
        });
    }

private:
    Cell cell_;
    std::array<Target, 1U> target_{};
};

class Entry final : public Field<Typed_entry> {
public:
    Entry(std::weak_ptr<Overlay> overlay, Commit commit) noexcept
        : overlay_{std::move(overlay)}, commit_{commit} {}

    auto ComputeSize() const -> ON_2fSize override {
        const scene::Clock::time_point now = scene::Clock::now();
        return contain([this] { return Size(); },
            [&] {
                return commit_.visit(Overloaded{
                    [this, now](const Cell& cell) { return size_of(Size(), overlay_.lock(), cell, now); },
                    [this](const Part&) { return Typed_entry::ComputeSize(); },
                });
            });
    }

    auto redefined() -> void override {
        commit_.visit(Overloaded{
            [&](const Cell& cell) {
                std::ranges::for_each(cell_row_of(overlay_.lock(), cell), [&](const Cell_row& held) {
                    const auto& placeholder = scene::text_of(*held.rows, held.row.get().placeholder);
                    if (PlaceholderText() != placeholder) {
                        SetPlaceholderText(placeholder.Array());
                    }
                    const auto& text = scene::text_of(*held.rows, held.row.get().text);
                    if (!HasKeyboardFocus() && Text() != text) {
                        SetText(text.Array());
                    }
                });
            },
            [](const Part&) {},
        });
    }

    auto OnKeyboardFocusChanged(bool focused) -> void override {
        contain([&] {
            Typed_entry::OnKeyboardFocusChanged(focused);
            focused ? SelectAll() : redefined();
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
        contain([&] { commit_entry(now); });
    }

    auto OnEditCanceled() -> void override {
        contain([&] {
            Typed_entry::OnEditCanceled();
            const Protected_region region;
            const auto overlay = overlay_.lock();
            std::ranges::for_each(borrowed(overlay.get()), [&](Overlay& shown) { end(shown); });
            refused_ = false;
        });
    }

private:
    auto commit_entry(scene::Clock::time_point now) -> void {
        Typed_entry::OnTextCommitted();
        const Protected_region region;
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        const auto mouse = overlay == nullptr ? std::nullopt : mouse_at(*overlay, this->DocumentRuntimeSerialNumber());
        if (!mouse) {
            return;
        }
        const auto& event = *mouse;
        overlay->last_at = now;
        commit_.visit(Overloaded{
            [&](const Cell& cell) { std::ranges::for_each(cell_row_of(overlay, cell), [&](const Cell_row& found) { raise(*overlay, event, cell.list, found.row.get().edit, Text(), now); }); },
            [&](const Part& part) {
                const auto list = part_row_of(overlay, part);
                const auto entered = [&](const CRhinoDoc& document) {
                    const auto rows = list->rows;
                    const std::uint32_t component = rows->parts[part.part].step.first;
                    const auto value = scene::parse(*rows, rows->formats[rows->components[component].format], Text(), document);
                    return value && commit(*overlay, event, part.list, part.part, component, *value, now);
                };
                const auto outcome = list == nullptr ? std::nullopt : borrowed(event.Document()).transform(entered);
                refused_ = !outcome.value_or(true);
                if (!refused_) {
                    end(*overlay);
                }
            },
        });
    }

    auto refresh() -> std::optional<Field_style> override {
        const std::shared_ptr<Overlay> overlay = overlay_.lock();
        return commit_.visit(Overloaded{
            [&overlay](const Cell& cell) { return cell_row_of(overlay, cell).transform([](const Cell_row& held) { return Field_style{.list = held.list, .style = held.row.get().style}; }); },
            [this, &overlay](const Part& part) {
                const std::shared_ptr<scene::List> list = part_row_of(overlay, part);
                return list == nullptr ? std::nullopt : std::optional{Field_style{.list = list, .style = list->rows->parts[part.part].readout_style, .refused = refused_}};
            },
        });
    }

    auto end(Overlay& overlay) noexcept -> void {
        std::ranges::for_each(borrowed(overlay.typed.get() == this ? this : nullptr), [&](Entry& editing) {
            retire(editing);
            Protected_region::end(std::exchange(overlay.typed, nullptr));
        });
    }

    auto decorate(const scene::Look& look) -> void override {
        SetBorderColor(scene::with_opacity(look.stroke, look.opacity));
        SetSelectionColor(scene::with_opacity(look.halo, look.opacity));
    }

    std::weak_ptr<Overlay> overlay_;
    Commit commit_;
    bool refused_{};
};

class Choice final : public Field<CRhinoUserInterfaceDropDown> {
public:
    Choice(std::weak_ptr<Overlay> overlay, Cell cell) noexcept
        : overlay_{std::move(overlay)}, cell_{cell} {}

    auto ComputeSize() const -> ON_2fSize override {
        const scene::Clock::time_point now = scene::Clock::now();
        return contain([this] { return Size(); }, [&] { return size_of(Size(), overlay_.lock(), cell_, now); });
    }

    auto redefined() -> void override {
        std::ranges::for_each(cell_row_of(overlay_.lock(), cell_), [&](const Cell_row& found) {
            const auto& row = found.row.get();
            const auto items = scene::slice(found.rows->texts, found.rows->formats[found.rows->components[row.component].format].items)
                               | std::views::transform([&found](rasm_rhino_range text) -> const ON_wString& { return scene::text_of(*found.rows, text); });
            const bool changed_items = !std::ranges::equal(items, std::views::indices(ItemCount()) | std::views::transform([this](int index) { return Item(index); }));
            std::ranges::for_each(borrowed(changed_items ? this : nullptr), [&](Choice& changing) {
                const auto prior = std::exchange(changing.syncing_, true);
                const auto restored = boost::scope::make_scope_exit([&] { changing.syncing_ = prior; });
                RemoveAllItems();
                std::ranges::for_each(items, [&](const ON_wString& item) { AddItem(item.Array()); });
            });
            const auto& placeholder = scene::text_of(*found.rows, row.placeholder);
            std::ranges::for_each(borrowed(PlaceholderText() != placeholder ? &placeholder : nullptr), [&](const ON_wString& changed) { SetPlaceholderText(changed.Array()); });
        });
    }

    auto OnSelectionChanged() -> void override {
        const scene::Clock::time_point now = scene::Clock::now();
        contain([&] {
            CRhinoUserInterfaceDropDown::OnSelectionChanged();
            const Protected_region region;
            const std::shared_ptr<Overlay> overlay = overlay_.lock();
            const std::optional<Cell_row> found = cell_row_of(overlay, cell_);
            const std::optional<CRhinoMouseEventArgs> mouse = overlay == nullptr ? std::nullopt : mouse_at(*overlay, this->DocumentRuntimeSerialNumber());
            const int selected = SelectedIndex();
            const bool changed = !syncing_ && found && mouse && selected >= 0;
            std::ranges::for_each(changed ? found : std::nullopt, [&](const Cell_row& picked) {
                overlay->last_at = now;
                if (!commit(*overlay, *mouse, cell_.list, std::nullopt, picked.row.get().component, selected, now)) {
                    scene::redraw(*picked.list);
                }
            });
        });
    }

private:
    auto refresh() -> std::optional<Field_style> override {
        return cell_row_of(overlay_.lock(), cell_).transform([&](const Cell_row& found) {
            const rasm_rhino_cell& row = found.row;
            const double rounded = std::round(found.list->values[row.component].current);
            const int chosen = rounded >= 0.0 && rounded < static_cast<double>(ItemCount()) ? static_cast<int>(rounded) : -1;
            std::ranges::for_each(borrowed(!IsListOpen() && chosen != SelectedIndex() ? this : nullptr), [&](Choice& changing) {
                const auto prior = std::exchange(changing.syncing_, true);
                const auto restored = boost::scope::make_scope_exit([&] { changing.syncing_ = prior; });
                SetSelectedIndex(chosen);
            });
            return Field_style{.list = found.list, .style = row.style};
        });
    }

    std::weak_ptr<Overlay> overlay_;
    Cell cell_;
    bool syncing_{};
};

}

// --- [OPERATIONS] ----------------------------------------------------------------------

auto cell_of(const std::shared_ptr<Overlay>& overlay, rasm_rhino_handle list, std::uint32_t cell, rasm_rhino_cell_kind kind) -> Child {
    const auto child = [](const auto& made) { return Child{.control = made, .focusable = *made}; };
    switch (kind) {
    case rasm_rhino_cell_kind_row:
    case rasm_rhino_cell_kind_drawn:
        return child(std::make_shared<Label>(overlay, Cell{.list = list, .cell = cell}));
    case rasm_rhino_cell_kind_entry:
        return child(std::make_shared<Entry>(overlay, Cell{.list = list, .cell = cell}));
    case rasm_rhino_cell_kind_list:
        return child(std::make_shared<Choice>(overlay, Cell{.list = list, .cell = cell}));
    }
    unreachable_enumerator();
}

auto typed_entry_of(const std::shared_ptr<Overlay>& overlay, Part part, const ON_3dPoint& at, const ON_wString& readout) -> std::shared_ptr<Typed_entry> {
    const std::shared_ptr<Entry> entry = std::make_shared<Entry>(overlay, part);
    entry->target = part;
    entry->SetTrackingPoint(at);
    entry->SetText(readout.Array());
    return entry;
}

}
