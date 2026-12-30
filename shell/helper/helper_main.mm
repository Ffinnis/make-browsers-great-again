#include <mach-o/dyld.h>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <map>
#include <sstream>
#include <string>

#include "include/cef_app.h"
#include "include/cef_parser.h"
#include "include/cef_render_process_handler.h"
#include "include/wrapper/cef_library_loader.h"

#if defined(CEF_USE_SANDBOX)
#include "include/cef_sandbox_mac.h"
#endif

namespace {

constexpr char kPiPObserverScript[] =
    "(function(){if(window.__mbgaPip)return;window.__mbgaPip=1;"
    "document.addEventListener('playing',function(e){"
    "var v=e&&e.target;if(v&&v.tagName==='VIDEO')v.__mbgaPlaying=1;},true);"
    "['pause','ended'].forEach(function(ev){"
    "document.addEventListener(ev,function(e){"
    "var v=e&&e.target;if(v&&v.tagName==='VIDEO'&&"
    "(ev==='ended'||document.visibilityState==='visible'))v.__mbgaPlaying=0;"
    "},true);});"
    "document.addEventListener('enterpictureinpicture',function(){"
    "console.debug('__mbga_pip:1');},true);"
    "document.addEventListener('leavepictureinpicture',function(e){"
    "var v=e&&e.target;var a=!!(v&&!v.paused&&!v.ended);"
    "setTimeout(function(){var p=!!(v&&!v.paused&&!v.ended);"
    "console.debug('__mbga_pip:'+(document.pictureInPictureElement?'1':"
    "('0:'+(a&&p?'back':'close'))));},0);},true);})();";

constexpr char kMediaObserverScript[] =
    "(function(){if(window.__mbgaMediaObs)return;window.__mbgaMediaObs=1;"
    "var last=false,t=0;"
    "function check(){t=0;var p=false;"
    "var ms=document.querySelectorAll('video,audio');"
    "for(var i=0;i<ms.length;i++){var m=ms[i];"
    "if(!m.paused&&!m.muted&&m.volume>0&&m.readyState>1){p=true;break;}}"
    "if(p!==last){last=p;console.debug('__mbga_media:'+(p?1:0));}}"
    "function kick(e){var el=e&&e.target;"
    "if(!el||!(el.tagName==='VIDEO'||el.tagName==='AUDIO'))return;"
    "if(!t)t=setTimeout(check,150);}"
    "['play','playing','pause','ended','volumechange'].forEach(function(ev){"
    "document.addEventListener(ev,kick,true);});})();";

bool IsWebScheme(const std::string& scheme) {
  return scheme == "http" || scheme == "https";
}

void EvalInContext(CefRefPtr<CefV8Context> context, const std::string& code) {
  if (code.empty() || !context) {
    return;
  }
  CefRefPtr<CefV8Value> retval;
  CefRefPtr<CefV8Exception> exception;
  context->Eval(code, "", 0, retval, exception);
}

std::string LoadBundledMediaShim() {
  uint32_t size = 0;
  _NSGetExecutablePath(nullptr, &size);
  if (size == 0) {
    return {};
  }
  std::string exe(size, '\0');
  if (_NSGetExecutablePath(exe.data(), &size) != 0) {
    return {};
  }
  std::error_code ec;
  std::filesystem::path p = std::filesystem::canonical(exe.c_str(), ec);
  if (ec) {
    p = exe.c_str();
  }
  std::filesystem::path shim =
      p.parent_path().parent_path().parent_path().parent_path().parent_path() /
      "Resources" / "media" / "shim.js";
  std::ifstream in(shim, std::ios::binary);
  if (!in) {
    return {};
  }
  std::ostringstream out;
  out << in.rdbuf();
  return out.str();
}

class HelperApp : public CefApp, public CefRenderProcessHandler {
 public:
  explicit HelperApp(std::string bundled_shim)
      : bundled_shim_(std::move(bundled_shim)) {}

  CefRefPtr<CefRenderProcessHandler> GetRenderProcessHandler() override {
    return this;
  }

  void OnBeforeCommandLineProcessing(
      const CefString& process_type,
      CefRefPtr<CefCommandLine> command_line) override {
    command_line->RemoveSwitch("remote-debugging-pipe");
  }

  void OnBrowserCreated(CefRefPtr<CefBrowser> browser,
                        CefRefPtr<CefDictionaryValue> extra_info) override {
    if (!extra_info) {
      return;
    }
    BrowserState state;
    state.convert_video = extra_info->GetBool("convert_video");
    state.doc_host = extra_info->GetString("doc_host").ToString();
    state.doc_script = extra_info->GetString("doc_script").ToString();
    if (extra_info->HasKey("low_power")) {
      low_power_ = extra_info->GetBool("low_power");
    }
    if (extra_info->HasKey("hw_video_prefix")) {
      std::string prefix = extra_info->GetString("hw_video_prefix").ToString();
      if (!prefix.empty()) {
        hw_video_prefix_ = std::move(prefix);
      }
    }
    if (extra_info->HasKey("media_shim")) {
      std::string shim = extra_info->GetString("media_shim").ToString();
      if (!shim.empty()) {
        media_shim_ = std::move(shim);
      }
    }
    browsers_[browser->GetIdentifier()] = std::move(state);
  }

  void OnBrowserDestroyed(CefRefPtr<CefBrowser> browser) override {
    browsers_.erase(browser->GetIdentifier());
  }

  bool OnProcessMessageReceived(CefRefPtr<CefBrowser> browser,
                                CefRefPtr<CefFrame> frame,
                                CefProcessId source_process,
                                CefRefPtr<CefProcessMessage> message) override {
    std::string name = message->GetName().ToString();
    CefRefPtr<CefListValue> args = message->GetArgumentList();
    if (name == "mbga.docScript" && args && args->GetSize() >= 2) {
      auto& state = browsers_[browser->GetIdentifier()];
      state.doc_host = args->GetString(0).ToString();
      state.doc_script = args->GetString(1).ToString();
      return true;
    }
    if (name == "mbga.mediaShim" && args && args->GetSize() >= 2) {
      auto& state = browsers_[browser->GetIdentifier()];
      state.convert_video = args->GetBool(0);
      std::string shim = args->GetString(1).ToString();
      if (!shim.empty()) {
        media_shim_ = std::move(shim);
      }
      return true;
    }
    if (name == "mbga.powerState" && args && args->GetSize() >= 1) {
      low_power_ = args->GetBool(0);
      if (browser) {
        std::string flag = low_power_ ? "true" : "false";
        std::string js =
            "window.__mbgaLowPower=" + flag +
            ";window.dispatchEvent(new CustomEvent('__mbga_power',{detail:{"
            "lowPower:" +
            flag + "}}));";
        std::vector<CefString> ids;
        browser->GetFrameIdentifiers(ids);
        for (const CefString& id : ids) {
          if (CefRefPtr<CefFrame> target = browser->GetFrameByIdentifier(id)) {
            target->ExecuteJavaScript(js, "", 0);
          }
        }
      }
      return true;
    }
    return false;
  }

  void OnContextCreated(CefRefPtr<CefBrowser> browser,
                        CefRefPtr<CefFrame> frame,
                        CefRefPtr<CefV8Context> context) override {
    if (!frame || !context) {
      return;
    }
    CefURLParts parts;
    if (!CefParseURL(frame->GetURL(), parts)) {
      return;
    }
    std::string scheme = CefString(&parts.scheme).ToString();
    bool web = IsWebScheme(scheme);
    bool ext = scheme == "chrome-extension";
    if (!web && !ext) {
      return;
    }
    auto it = browsers_.find(browser->GetIdentifier());
    const BrowserState* state = it != browsers_.end() ? &it->second : nullptr;
    if (web) {
      EvalInContext(context, kPiPObserverScript);
      if (frame->IsMain()) {
        EvalInContext(context, kMediaObserverScript);
      }
      if (state && state->convert_video) {
        if (low_power_) {
          EvalInContext(context, "window.__mbgaLowPower=true;");
        }
        if (!media_shim_.empty()) {
          EvalInContext(context, media_shim_);
        } else if (!bundled_shim_.empty()) {
          if (!hw_video_prefix_.empty()) {
            EvalInContext(context, hw_video_prefix_);
          }
          EvalInContext(context, bundled_shim_);
        }
      }
    }
    if (frame->IsMain() && state && !state->doc_script.empty()) {
      std::string host = CefString(&parts.host).ToString();
      if (host == state->doc_host) {
        EvalInContext(context, state->doc_script);
      }
    }
  }

 private:
  struct BrowserState {
    bool convert_video = false;
    std::string doc_host;
    std::string doc_script;
  };

  std::map<int, BrowserState> browsers_;
  std::string bundled_shim_;
  std::string hw_video_prefix_;
  std::string media_shim_;
  bool low_power_ = false;

  IMPLEMENT_REFCOUNTING(HelperApp);
};

}

int main(int argc, char* argv[]) {
#if defined(CEF_USE_SANDBOX)
  CefScopedSandboxContext sandbox_context;
  if (!sandbox_context.Initialize(argc, argv)) {
    return 1;
  }
#endif

  CefScopedLibraryLoader library_loader;
  if (!library_loader.LoadInHelper()) {
    return 1;
  }

  std::string bundled_shim;
  for (int i = 1; i < argc; i++) {
    if (std::strcmp(argv[i], "--type=renderer") == 0) {
      bundled_shim = LoadBundledMediaShim();
      break;
    }
  }

  CefMainArgs main_args(argc, argv);
  CefRefPtr<HelperApp> app(new HelperApp(std::move(bundled_shim)));
  return CefExecuteProcess(main_args, app, nullptr);
}
