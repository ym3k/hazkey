#ifndef _FCITX5_HAZKEY_HAZKEY_ENGINE_H_
#define _FCITX5_HAZKEY_HAZKEY_ENGINE_H_

#include <fcitx-config/iniparser.h>
#include <fcitx/action.h>
#include <fcitx/addonfactory.h>
#include <fcitx/addonmanager.h>
#include <fcitx/inputmethodengine.h>
#include <fcitx/instance.h>
#include <iconv.h>

#include "hazkey_config.h"
#include "hazkey_server_connector.h"
#include "hazkey_state.h"

namespace fcitx {

class HazkeyEngine;

// Status area indicator showing the current Japanese/Direct Input mode
// (like mozc's "あ"/"A" tray icon). Added to each input context's status
// area in HazkeyEngine::activate().
class HazkeyModeAction : public Action {
   public:
    HazkeyModeAction(HazkeyEngine *engine) : engine_(engine) {}

    std::string shortText(InputContext *ic) const override;
    std::string icon(InputContext *ic) const override;
    void activate(InputContext *ic) override;

   private:
    HazkeyEngine *engine_;
};

class HazkeyEngine : public InputMethodEngineV2 {
   public:
    // constructor
    HazkeyEngine(Instance *instance);

    // handle key event and pass it to HazkeyState
    void keyEvent(const InputMethodEntry &entry, KeyEvent &keyEvent) override;

    // called when input method changes to Hazkey
    void activate(const InputMethodEntry &, InputContextEvent &) override;

    // called when input method changes to another input method
    void deactivate(const InputMethodEntry &, InputContextEvent &) override;

    // icon/label shown for the current Japanese/Direct Input submode by
    // fcitx5's UI (tray icon, classicui panel), e.g. mozc's "あ"/"A". This is
    // the mechanism fcitx5 actually queries for that display, unlike
    // StatusArea actions which only appear inside the tray's dropdown menu.
    std::string subModeIconImpl(const InputMethodEntry &entry,
                                InputContext &ic) override;
    std::string subModeLabelImpl(const InputMethodEntry &entry,
                                 InputContext &ic) override;

    auto factory() const { return &factory_; }
    auto instance() const { return instance_; }

    auto server() const { return server_; }

    const Configuration *getConfig() const override { return &config_; }
    void setConfig(const RawConfig &config) override;
    void reloadConfig() override;

    void save() override;

    const HazkeyEngineConfig &config() const { return config_; }

   private:
    HazkeyEngineConfig config_;
    Instance *instance_;
    FactoryFor<HazkeyState> factory_;
    HazkeyServerConnector server_;
    iconv_t conv_;
    HazkeyModeAction modeAction_;
};

class HazkeyEngineFactory : public AddonFactory {
    AddonInstance *create(AddonManager *manager) override {
        return new HazkeyEngine(manager->instance());
    }
};

}  // namespace fcitx
#endif  // _FCITX5_HAZKEY_HAZKEY_ENGINE_H_
