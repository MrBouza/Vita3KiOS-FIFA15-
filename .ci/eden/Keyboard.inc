// SPDX-License-Identifier: GPL-3.0-or-later
// One pending applet per session. UIKit only exchanges values. Deliver replies
// from retro_run, and invalidate stale prompts on hide, exit and teardown.
namespace {
using namespace Service::AM::Frontend;
struct Prompt {
    unsigned serial{}, id{};
    KeyboardInitializeParameters config{};
    std::u16string text, message;
    SoftwareKeyboardApplet::SubmitNormalCallback normal;
    SoftwareKeyboardApplet::SubmitInlineCallback inlined;
    bool ready{}, cancel{}, confirm{};
};
std::mutex prompt_mutex;
Prompt prompt;
std::u16string checked_text;
void reset_prompt() {
    const auto serial = prompt.serial;
    prompt = {};
    prompt.serial = serial;
}
void show_prompt(KeyboardInitializeParameters config, SoftwareKeyboardApplet::SubmitNormalCallback normal,
                 SoftwareKeyboardApplet::SubmitInlineCallback inlined, std::u16string message = {}, bool confirm = false) {
    std::lock_guard lock(prompt_mutex);
    reset_prompt();
    if (!message.empty() || confirm) config.initial_text = checked_text;
    prompt.config = std::move(config);
    prompt.normal = std::move(normal);
    prompt.inlined = std::move(inlined);
    prompt.message = std::move(message);
    prompt.confirm = confirm;
    prompt.id = ++prompt.serial;
}
}
extern "C" unsigned HKPromptID() {
    std::lock_guard lock(prompt_mutex);
    return prompt.ready ? 0 : prompt.id;
}
extern "C" unsigned HKPromptValue(unsigned id, unsigned field, unsigned short* out) {
    std::lock_guard lock(prompt_mutex);
    if (id != prompt.id || !id) return 0;
    const auto& c = prompt.config;
    if (field == 3) return c.min_text_length;
    if (field == 4) return c.max_text_length;
    if (field == 5) return c.disable_cancel_button;
    if (field == 6) return c.password_mode == SwkbdPasswordMode::Enabled;
    if (field == 7) return c.type == SwkbdType::NumberPad;
    if (field == 8) return prompt.confirm;
    const auto& value = field == 0 ? c.initial_text : field == 1 ? c.header_text :
        !prompt.message.empty() ? prompt.message : !c.guide_text.empty() ? c.guide_text : c.sub_text;
    const unsigned count = static_cast<unsigned>(std::min<size_t>(value.size(), 2048));
    if (out) std::copy_n(value.begin(), count, out);
    return count;
}
extern "C" void HKReply(unsigned id, const unsigned short* text, unsigned count, bool cancel) {
    std::lock_guard lock(prompt_mutex);
    if (!id || prompt.id != id || prompt.ready || count > 2048) return;
    if (cancel && prompt.config.disable_cancel_button) return;
    if (!cancel && (count < prompt.config.min_text_length ||
        (prompt.config.max_text_length && count > prompt.config.max_text_length))) return;
    if (count && text) prompt.text.assign(text, text + count);
    if (prompt.normal && !cancel) {
        prompt.confirm = prompt.confirm && prompt.text == checked_text;
        checked_text = prompt.text;
    }
    prompt.cancel = cancel;
    prompt.ready = true;
}
extern "C" void HKHidePrompt() {
    std::lock_guard lock(prompt_mutex);
    checked_text.clear();
    reset_prompt();
}
extern "C" void HKPumpPrompt() {
    Prompt p;
    {
        std::lock_guard lock(prompt_mutex);
        if (!prompt.ready) return;
        p = std::move(prompt);
        reset_prompt();
        prompt.serial = p.serial;
    }
    if (p.normal) {
        p.normal(p.cancel ? SwkbdResult::Cancel : SwkbdResult::Ok, p.text, p.confirm);
    } else if (p.inlined) {
        const auto cursor = static_cast<s32>(p.text.size());
        if (!p.cancel) p.inlined(SwkbdReplyType::ChangedString, p.text, cursor);
        p.inlined(p.cancel ? SwkbdReplyType::DecidedCancel : SwkbdReplyType::DecidedEnter, p.text, cursor);
    }
}
DefaultSoftwareKeyboardApplet::~DefaultSoftwareKeyboardApplet() { HKHidePrompt(); }
void DefaultSoftwareKeyboardApplet::Close() const { HKHidePrompt(); }
void DefaultSoftwareKeyboardApplet::ExitKeyboard() const { HKHidePrompt(); }
void DefaultSoftwareKeyboardApplet::HideInlineKeyboard() const { HKHidePrompt(); }
void DefaultSoftwareKeyboardApplet::InitializeKeyboard(bool, KeyboardInitializeParameters config,
    SubmitNormalCallback normal, SubmitInlineCallback inlined) {
    HKHidePrompt();
    parameters = std::move(config);
    submit_normal_callback = std::move(normal);
    submit_inline_callback = std::move(inlined);
}
void DefaultSoftwareKeyboardApplet::ShowNormalKeyboard() const {
    show_prompt(parameters, submit_normal_callback, {});
}
void DefaultSoftwareKeyboardApplet::ShowTextCheckDialog(SwkbdTextCheckResult result, std::u16string message) const {
    show_prompt(parameters, submit_normal_callback, {}, std::move(message), result == SwkbdTextCheckResult::Confirm);
}
void DefaultSoftwareKeyboardApplet::ShowInlineKeyboard(InlineAppearParameters a) const {
    auto config = parameters;
    config.min_text_length = a.min_text_length;
    config.max_text_length = a.max_text_length;
    config.disable_cancel_button = a.disable_cancel_button;
    config.type = a.type;
    show_prompt(std::move(config), {}, submit_inline_callback);
}
void DefaultSoftwareKeyboardApplet::InlineTextChanged(InlineTextParameters a) const {
    std::lock_guard lock(prompt_mutex);
    if (prompt.inlined && !prompt.ready) prompt.config.initial_text = std::move(a.input_text);
}
} // namespace Core::Frontend
