#pragma once

#include <cstdint>
#include <expected>
#include <memory>
#include <optional>

#include "rhino/errors.hxx"
#include "rhino/threads.hxx"
#include "rhino/widgets/drawing/styles.hxx"
#include "rhino/widgets/interaction/drags.hxx"
#include "rhino/widgets/interaction/events.hxx"
#include "rhino/widgets/interaction/holds.hxx"
#include "rhino/widgets/lists/display_lists.h"
#include "rhino/widgets/lists/display_lists.hxx"
#include "rhino/widgets/lists/rows.hxx"
#include "rhino/widgets/text/formats.hxx"
#include "rhino/widgets/text/labels.hxx"
#include "rhino/widgets/text/lettering.hxx"

#include "overlay.hxx"

namespace rhino::widgets {

// --- [TYPES] ---------------------------------------------------------------------------

class Entry final : public CRhinoUserInterfaceTextBox, public values::Protected_region::Retire_node {
public:
    Entry(std::weak_ptr<Overlay> overlay, const Held_part& part, Hold held, Field field, rhino_display_pointer port, const std::shared_ptr<Pointer_drag>& drag);
    Entry(Entry&&) = delete("an entry is a UI object Rhino holds at its address");
    auto operator=(Entry&&) -> Entry& = delete("an entry is a UI object Rhino holds at its address");
    ~Entry() override = default;

    auto authority() const noexcept -> std::shared_ptr<Authority> { return capture_; }

    auto target() const noexcept -> Part_reference { return target_; }

    auto Draw(CRhinoDisplayPipeline& pipeline) -> void override;

    auto IsMouseOver(const CRhinoMouseEventArgs& mouse) -> bool override;

    auto OnKeyDown(unsigned int key, unsigned int flags) -> bool override;

    auto OnKeyboardFocusChanged(bool focused) -> void override;

    auto OnTextChanged() -> void override;

    auto OnEditCanceled() -> void override;

    auto start(std::optional<wchar_t> typed, Clock::time_point now) -> void;

    auto refresh(Overlay& overlay, Clock::time_point now) -> void;

    auto close(Overlay& overlay, Clock::time_point now, bool keep = false) -> void;

    auto finish_pointer(Overlay& overlay, Clock::time_point now) -> void;

private:
    struct Reading {
        double value{};
        ON_wString refusal{};
    };

    struct Checkpoint {
        std::shared_ptr<const Edit_sample> values;
        std::optional<Held_snap> magnet;
        std::optional<Accepted_pointer> pointer;
        bool clamped;
        bool moved;
    };

    static auto checkpoint(const Pointer_drag& drag) -> Checkpoint;

    auto restore(Pointer_drag& drag, Clock::time_point now) -> void;

    auto notify_field(rhino_display_event_kind kind) const -> void;

    auto shown_in(const Overlay& owner, const CRhinoViewport& port) const -> std::optional<Held_part>;

    auto place(const Overlay& owner, const Held_part& held, Clock::time_point now) -> bool;

    auto read() const -> std::expected<Reading, ON_wString>;

    auto describe(double value) const -> Reading;

    auto sample(std::expected<Reading, ON_wString> input, Clock::time_point now) -> void;

    auto accept(Overlay& overlay, Clock::time_point now, bool confirm = true) -> bool;

    auto step(double steps, Clock::time_point now) -> void;

    auto advance(Overlay& owner, Part target, Direction direction, Clock::time_point now) -> bool;

    auto refusal() const noexcept -> const ON_wString& { return reading_ ? reading_->refusal : reading_.error(); }

    const Part_reference target_;
    Hold held_;
    std::weak_ptr<Pointer_drag> drag_;
    const std::shared_ptr<Authority> capture_;
    const std::shared_ptr<List> list_;
    const std::shared_ptr<const Rows> source_;
    Field field_;
    std::weak_ptr<Overlay> overlay_;
    std::expected<Reading, ON_wString> reading_;
    std::optional<Caption> refusal_caption_{};
    const rhino_display_pointer port_;
    std::optional<Checkpoint> checkpoint_;
    bool changed_{};
    bool sampling_{};
    bool reported_{};
    bool asked_{};
};

// --- [OPERATIONS] ----------------------------------------------------------------------

auto enter_value(Overlay& overlay, const CRhinoDoc& document, Part part, std::optional<wchar_t> typed, Clock::time_point now, std::optional<Field> offered = std::nullopt, unsigned int viewport = 0U)
    -> std::expected<void, values::Rhino_error>;

auto parse_value(
    const List& list, const Rows& rows, std::uint32_t component, std::uint32_t format_index, const ON_wString& text, std::optional<const CRhinoDoc&> document, ON::active_space space = ON::model_space)
    -> std::expected<double, Parse_error>;

}
