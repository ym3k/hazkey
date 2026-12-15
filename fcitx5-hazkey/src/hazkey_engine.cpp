#include "hazkey_engine.h"

#include <fcitx-utils/macros.h>
#include <fcitx/statusarea.h>

#include "hazkey_server_connector.h"
#include "hazkey_state.h"
#include "hazkey_constants.h"

namespace fcitx {

std::string HazkeyModeAction::shortText(InputContext *ic) const {
    auto state = ic->propertyFor(engine_->factory());
    return state->isDirectInputMode() ? _("A") : _("あ");
}

std::string HazkeyModeAction::icon(InputContext *ic) const {
    auto state = ic->propertyFor(engine_->factory());
    return state->isDirectInputMode() ? "hazkey-mode-direct"
                                       : "hazkey-mode-hiragana";
}

void HazkeyModeAction::activate(InputContext *ic) {
    auto state = ic->propertyFor(engine_->factory());
    if (state->isDirectInputMode()) {
        state->exitDirectInputMode();
    } else {
        state->enterDirectInputMode();
    }
    ic->updateUserInterface(UserInterfaceComponent::StatusArea);
}

std::string HazkeyEngine::subModeIconImpl(const InputMethodEntry &,
                                          InputContext &ic) {
    auto state = ic.propertyFor(&factory_);
    return state->isDirectInputMode() ? "hazkey-mode-direct"
                                      : "hazkey-mode-hiragana";
}

std::string HazkeyEngine::subModeLabelImpl(const InputMethodEntry &,
                                           InputContext &ic) {
    auto state = ic.propertyFor(&factory_);
    return state->isDirectInputMode() ? _("A") : _("あ");
}

HazkeyEngine::HazkeyEngine(Instance *instance)
    : instance_(instance), factory_([this](InputContext &ic) {
          return new HazkeyState(this, &ic);
      }), modeAction_(this) {
    server_ = HazkeyServerConnector();

    instance->inputContextManager().registerProperty("hazkeyState", &factory_);
    modeAction_.registerAction("hazkey-mode", &instance->userInterfaceManager());
    reloadConfig();
}

void HazkeyEngine::keyEvent([[maybe_unused]] const InputMethodEntry &entry,
                            KeyEvent &keyEvent) {
    FCITX_DEBUG() << "keyEvent: " << keyEvent.key().toString();

    auto inputContext = keyEvent.inputContext();
    inputContext->propertyFor(&factory_)->keyEvent(keyEvent);
    inputContext->updatePreedit();
    inputContext->updateUserInterface(UserInterfaceComponent::InputPanel);
}

void HazkeyEngine::activate([[maybe_unused]] const InputMethodEntry &entry,
                            InputContextEvent &event) {
    FCITX_DEBUG() << &entry;
    FCITX_DEBUG() << "HazkeyEngine activate";
    auto inputContext = event.inputContext();
    auto state = inputContext->propertyFor(&factory_);
    state->reset();
    // Deliberately not resetting Direct Input mode here: isDirectInputMode_
    // is per-InputContext state, so this lets each window remember its own
    // Japanese/Direct mode across focus changes. A brand new InputContext
    // still starts in Japanese mode (isDirectInputMode_ defaults to false).
    // StatusGroup::InputMethod is cleared by fcitx5 right before this call,
    // so the mode indicator must be (re-)added here every time.
    inputContext->statusArea().addAction(StatusGroup::InputMethod,
                                         &modeAction_);
    inputContext->updatePreedit();
    inputContext->updateUserInterface(UserInterfaceComponent::InputPanel);
    inputContext->updateUserInterface(UserInterfaceComponent::StatusArea);
}

void HazkeyEngine::deactivate([[maybe_unused]] const InputMethodEntry &entry,
                              InputContextEvent &event) {
    FCITX_DEBUG() << "HazkeyEngine deactivate";
    auto inputContext = event.inputContext();
    auto state = inputContext->propertyFor(&factory_);
    state->commitPreedit();
    state->reset();
    inputContext->updatePreedit();
    inputContext->updateUserInterface(UserInterfaceComponent::InputPanel);
}

void HazkeyEngine::setConfig(const RawConfig &config) {
    config_.load(config, true);
    safeSaveAsIni(config_, "conf/hazkey.conf");
    reloadConfig();
}

void HazkeyEngine::reloadConfig() {
    readAsIni(config_, "conf/hazkey.conf");

    std::string lastVersion = config_.lastVersion.value();

    if (lastVersion != HAZKEY_VERSION) {
        FCITX_DEBUG() << "Update detected. restarting server..";
        server_.startHazkeyServer(true);

        config_.lastVersion.setValue(HAZKEY_VERSION);
        safeSaveAsIni(config_, "conf/hazkey.conf");
    }
}

// The `save()` function may be called after a SIGTERM signal is sent during shutdown.
// If you start the hazkey-server at this point, the SIGTERM signal is not sent to the server, causing it to survive until the timeout.
// Therefore, you must not start the hazkey-server here.
void HazkeyEngine::save() {
    server_.saveLearningData(false);
}

FCITX_ADDON_FACTORY(HazkeyEngineFactory);

}  // namespace fcitx
