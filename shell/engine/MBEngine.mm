#import "MBEngine.h"

#import <CoreMedia/CoreMedia.h>
#import <VideoToolbox/VideoToolbox.h>

#include <fcntl.h>
#include <os/log.h>
#include <unistd.h>
#include <algorithm>
#include <atomic>
#include <cerrno>
#include <cmath>
#include <cstring>
#include <deque>
#include <functional>
#include <map>
#include <memory>
#include <set>
#include <string>
#include <vector>

#include "include/cef_app.h"
#include "include/cef_application_mac.h"
#include "include/cef_browser.h"
#include "include/cef_client.h"
#include "include/cef_cookie.h"
#include "include/cef_parser.h"
#include "include/cef_request_context.h"
#include "include/cef_request_context_handler.h"
#include "include/cef_resource_handler.h"
#include "include/cef_ssl_info.h"
#include "include/cef_ssl_status.h"
#include "include/cef_x509_certificate.h"
#include "include/wrapper/cef_library_loader.h"
#include "include/wrapper/cef_stream_resource_handler.h"

@interface MBPermissionPrompt : NSObject
- (instancetype)initWithMessage:(NSString*)message
                           done:(void (^)(NSModalResponse response))done;
- (void)showForView:(NSView*)view;
- (void)answer:(NSModalResponse)response;
- (void)dismiss;
@property(nonatomic, readonly) BOOL shown;
@property(nonatomic, readonly) BOOL answered;
@end

@interface MBDownload ()
- (instancetype)initWithItem:(CefRefPtr<CefDownloadItem>)item
                  identifier:(uint32_t)identifier
                       state:(MBDownloadState)state
                   ephemeral:(BOOL)ephemeral;
@end

@interface MBCertificate ()
- (instancetype)initWithCertificate:(CefRefPtr<CefX509Certificate>)certificate;
@end

@interface MBWebView ()
- (void)engineSecurityMayHaveChanged;
- (instancetype)initPopupWithTabID:(uint64_t)tabID NS_DESIGNATED_INITIALIZER;
- (CefRefPtr<CefClient>)engineClient;
- (void)enginePopupAborted;
- (void)engineAddPrompt:(MBPermissionPrompt*)prompt;
- (void)engineDidCreateBrowser:(CefRefPtr<CefBrowser>)browser;
- (void)engineWillCloseBrowser;
- (void)engineDidCloseBrowser;
- (void)engineSetMediaPlaying:(BOOL)playing;
- (void)engineSetVideoPiP:(BOOL)active backToTab:(BOOL)backToTab;
- (void)engineDidRequestFocus;
- (void)engineSetThemeColor:(NSString*)color;
- (void)engineSetCapturing:(BOOL)capturing;
- (void)engineSetBlockedCount:(NSUInteger)count;
- (void)engineSetConsoleErrors:(NSUInteger)errors warnings:(NSUInteger)warnings;
- (void)engineDidFinishLoad:(int)status duration:(NSTimeInterval)duration;
- (void)engineDidStopPicking;
- (void)engineShowDevToolsAt:(CefPoint)at;
- (void)engineDevToolsOpened:(NSWindow*)window;
- (void)engineDevToolsClosed;
- (void)engineFrameAttached:(NSString*)frame session:(NSString*)session;
- (void)engineFrameDetached:(NSString*)session;
- (void)engineNetworkEvent:(NSString*)method params:(NSDictionary*)params;
- (void)engineDevToolsEvent:(NSString*)method params:(NSDictionary*)params;
- (void)engineDidPickNode:(int)backendNodeId;
- (void)engineInspectAt:(NSPoint)point;
- (void)engineAskToLeave:(BOOL)reload reply:(void (^)(BOOL leave))reply;
- (void)engineSetLowPowerMode:(BOOL)lowPower;
@end

extern "C" bool mbga_core_should_block(const uint8_t* url,
                                       size_t url_len,
                                       const uint8_t* source,
                                       size_t source_len,
                                       const uint8_t* page,
                                       size_t page_len,
                                       const uint8_t* kind,
                                       size_t kind_len,
                                       const uint8_t* method,
                                       size_t method_len);

namespace {

CefScopedLibraryLoader* g_library_loader = nullptr;
std::map<std::string, CefRefPtr<CefRequestContext>> g_contexts;
NSMutableSet<MBWebView*>* g_views = nil;
std::vector<CefRefPtr<CefBrowser>> g_auxiliary;
int g_pipe_write = -1;
int g_pipe_read = -1;
bool g_extension_helper = false;
void (^g_pipe_handler)(NSString* message) = nil;
void (^g_relaunch_handler)(NSArray<NSString*>* urls) = nil;
int g_browser_count = 0;
bool g_quitting = false;
bool g_asking_to_quit = false;
MBCredentialsHandler g_credentials_handler = nil;
bool g_strict_site_isolation = true;
std::string g_isolated_origins;
MBRequestFilter g_request_filter = nil;
std::atomic<bool> g_request_filter_enabled{true};
std::atomic<bool> g_use_fast_filter{false};
MBPageScript g_page_script = nil;
MBEarlyScript g_early_script = nil;
MBPageReply g_page_reply = nil;
std::string g_form_script;
MBExtensionBridge g_extension_bridge = nil;
MBPageScript g_extension_script = nil;
const char kBridgeOrigin[] = "https://mbga-extension.invalid/";
bool g_reject_drops = false;
bool g_convert_video = false;
bool g_low_power_mode = false;
void (^g_download_handler)(MBDownload* download) = nil;
std::map<uint32_t, CefRefPtr<CefDownloadItemCallback>> g_downloads;
std::map<std::pair<int, uint32_t>, uint32_t> g_download_ids;
std::set<uint32_t> g_finished_downloads;
std::multiset<std::string> g_save_as_urls;
uint32_t g_last_download = 0;

constexpr char kCosmeticPrefix[] = "__mbga_cosmetic:";
constexpr char kFormPrefix[] = "__mbga_form:";
constexpr char kFormTokenPlaceholder[] = "__MBGA_TOKEN__";

const char* RequestKind(cef_resource_type_t type) {
  switch (type) {
    case RT_MAIN_FRAME:
    case RT_NAVIGATION_PRELOAD_MAIN_FRAME: return nullptr;
    case RT_SUB_FRAME:
    case RT_NAVIGATION_PRELOAD_SUB_FRAME: return "subdocument";
    case RT_STYLESHEET: return "stylesheet";
    case RT_SCRIPT:
    case RT_WORKER:
    case RT_SHARED_WORKER:
    case RT_SERVICE_WORKER: return "script";
    case RT_IMAGE:
    case RT_FAVICON: return "image";
    case RT_FONT_RESOURCE: return "font";
    case RT_OBJECT:
    case RT_PLUGIN_RESOURCE: return "object";
    case RT_MEDIA: return "media";
    case RT_XHR: return "xmlhttprequest";
    case RT_PING: return "ping";
    case RT_CSP_REPORT: return "csp_report";
    default: return "other";
  }
}

constexpr char kMediaProbePrefix[] = "__mbga_media:";
constexpr char kPiPPrefix[] = "__mbga_pip:";
constexpr char kPageReportPrefix[] = "__mbga_page:";
constexpr char kThemePrefix[] = "__mbga_theme:";
constexpr char kThemeColorScript[] =
    "(function(){try{var c='';var ms=document.querySelectorAll("
    "'meta[name=\"theme-color\"]');for(var i=0;i<ms.length;i++){var m=ms[i];"
    "if(!m.media||matchMedia(m.media).matches){c=m.content;break;}}var v='';"
    "if(c){var x=document.createElement('canvas').getContext('2d');"
    "x.fillStyle='#010203';x.fillStyle=c;v=x.fillStyle;"
    "if(v==='#010203')v='';}console.debug('__mbga_theme:'+v);}catch(e){}})();";
constexpr char kMediaProbeScript[] =
    "(function(){try{var p=false;"
    "document.querySelectorAll('video,audio').forEach(function(m){"
    "if(!m.paused&&!m.muted&&m.volume>0&&m.readyState>2)p=true;});"
    "if(document.pictureInPictureElement)p=true;"
    "if(window.documentPictureInPicture&&window.documentPictureInPicture."
    "window)p=true;"
    "var d=false;document.querySelectorAll('input,textarea').forEach("
    "function(e){if(e.type==='checkbox'||e.type==='radio'){"
    "if(e.checked!==e.defaultChecked)d=true;}else if(['hidden','submit',"
    "'button','reset','image','file','search'].indexOf(e.type)<0&&"
    "e.value!==''&&e.value!==e.defaultValue)d=true;});"
    "var a=document.activeElement;"
    "if(a&&a.isContentEditable&&a.textContent.trim())d=true;"
    "console.debug('__mbga_page:'+Math.round(scrollY)+':'+(d?1:0));"
    "console.debug('__mbga_media:'+(p?1:0));}catch(e){}})();";

constexpr char kExitPiPScript[] =
    "(function(){try{var q=[document];while(q.length){var d=q.shift();"
    "if(d.pictureInPictureElement)d.exitPictureInPicture().catch(function(){});"
    "var fs=d.querySelectorAll('iframe');for(var i=0;i<fs.length;i++){"
    "try{if(fs[i].contentDocument)q.push(fs[i].contentDocument);}catch(e){}}}"
    "}catch(e){}})();";

constexpr char kTogglePiPScript[] =
    "(async()=>{try{const docs=[];const walk=d=>{if(!d||docs.includes(d))"
    "return;docs.push(d);const visit=r=>{for(const el of "
    "r.querySelectorAll('*')){if(el.shadowRoot)visit(el.shadowRoot);"
    "if(el.tagName==='IFRAME'){try{if(el.contentDocument)"
    "walk(el.contentDocument);}catch(e){}}}};visit(d);};walk(document);"
    "for(const d of docs){if(d.pictureInPictureElement){"
    "await d.exitPictureInPicture();return 'exited';}}"
    "const videos=[];const collect=r=>{for(const el of "
    "r.querySelectorAll('video'))videos.push(el);for(const el of "
    "r.querySelectorAll('*')){if(el.shadowRoot)collect(el.shadowRoot);}};"
    "for(const d of docs)collect(d);let best=null,bestScore=-1;"
    "for(const v of videos){if(v.disablePictureInPicture||v.readyState<1||"
    "!v.videoWidth||!v.videoHeight)continue;const r=v.getBoundingClientRect();"
    "const area=Math.max(0,r.width)*Math.max(0,r.height);"
    "const playing=!v.paused&&!v.ended;const audible=!v.muted&&v.volume>0;"
    "const score=(playing?1e9:0)+(audible?1e8:0)+(area>0?Math.min(area,1e7):"
    "Math.min(v.videoWidth*v.videoHeight,1e6));if(score>bestScore){"
    "bestScore=score;best=v;}}if(!best)return 'none';"
    "if(best.getRootNode()!==best.ownerDocument&&!best.__mbgaPip){"
    "best.__mbgaPip=1;best.addEventListener('enterpictureinpicture',()=>"
    "console.debug('__mbga_pip:1'));best.addEventListener("
    "'leavepictureinpicture',()=>{const a=!best.paused&&!best.ended;"
    "setTimeout(()=>{const p=!best.paused&&!best.ended;"
    "console.debug('__mbga_pip:'+(best.ownerDocument.pictureInPictureElement?"
    "'1':('0:'+(a&&p?'back':'close'))));},0);});}"
    "await best.requestPictureInPicture();return 'entered';}catch(e){"
    "return 'none';}})()";

constexpr char kAutoPiPScript[] =
    "(async()=>{try{if(window.documentPictureInPicture&&"
    "window.documentPictureInPicture.window)return 'already';"
    "const docs=[];const walk=d=>{if(!d||docs.includes(d))return;docs.push(d);"
    "const visit=r=>{for(const el of r.querySelectorAll('*')){"
    "if(el.shadowRoot)visit(el.shadowRoot);if(el.tagName==='IFRAME'){"
    "try{if(el.contentDocument)walk(el.contentDocument);}catch(e){}}}};"
    "visit(d);};walk(document);for(const d of docs){"
    "if(d.pictureInPictureElement)return 'already';}"
    "const videos=[];const collect=r=>{for(const el of "
    "r.querySelectorAll('video'))videos.push(el);for(const el of "
    "r.querySelectorAll('*')){if(el.shadowRoot)collect(el.shadowRoot);}};"
    "for(const d of docs)collect(d);let best=null,bestScore=-1;"
    "for(const v of videos){const autoPaused=v.paused&&v.muted&&"
    "!!v.__mbgaPlaying&&v.ownerDocument.visibilityState==='hidden';"
    "if(v.disablePictureInPicture||(v.paused&&!autoPaused)||v.ended||"
    "v.readyState<1||v.videoWidth<160||v.videoHeight<90)continue;"
    "const audible=!v.muted&&v.volume>0;"
    "const shortLoop=v.loop&&isFinite(v.duration)&&v.duration<=10;"
    "if(!audible&&shortLoop)continue;"
    "const win=v.ownerDocument.defaultView;const "
    "cs=win&&win.getComputedStyle(v);"
    "if(cs&&(cs.display==='none'||cs.visibility==='hidden'))continue;"
    "const r=v.getBoundingClientRect();if(r.width<100||r.height<60)continue;"
    "if(!audible){const inView=!win||(r.bottom>0&&r.right>0&&"
    "r.top<win.innerHeight&&r.left<win.innerWidth);"
    "const longEnough=!isFinite(v.duration)||v.duration>10;"
    "if(!inView||r.width<300||r.height<180||v.videoWidth<320||"
    "v.videoHeight<180||(!v.controls&&!longEnough))continue;}"
    "const score=(audible?1e9:0)+Math.min(r.width*r.height,1e8);"
    "if(score>bestScore){bestScore=score;best=v;}}"
    "if(!best)return 'none';"
    "if(best.getRootNode()!==best.ownerDocument&&!best.__mbgaPip){"
    "best.__mbgaPip=1;best.addEventListener('enterpictureinpicture',()=>"
    "console.debug('__mbga_pip:1'));best.addEventListener("
    "'leavepictureinpicture',()=>{const a=!best.paused&&!best.ended;"
    "setTimeout(()=>{const p=!best.paused&&!best.ended;"
    "console.debug('__mbga_pip:'+(best.ownerDocument.pictureInPictureElement?"
    "'1':('0:'+(a&&p?'back':'close'))));},0);});}"
    "await best.requestPictureInPicture();"
    "if(best.paused&&best.muted&&best.__mbgaPlaying)best.play().catch(()=>{});"
    "return 'entered';}catch(e){"
    "return 'none';}})()";

constexpr char kPauseMediaScript[] =
    "(function(){document.querySelectorAll('video,audio').forEach(function(m){"
    "if(!m.paused){m.dataset.mbgaPaused='1';m.pause();}});})();";
constexpr char kResumeMediaScript[] =
    "(function(){document.querySelectorAll('[data-mbga-paused]').forEach("
    "function(m){delete m.dataset.mbgaPaused;m.play();});})();";

constexpr char kCodecRequest[] = "__mbga_codec";
constexpr char kCodecFramePrefix[] = "__mbga_codec_frame:";
constexpr char kMediaWorkersRequest[] = "__mbga_media_workers";
constexpr char kConverterWorker[] = "MBGA video converter";
constexpr char kAutoAttachFrames[] =
    "{\"autoAttach\":true,\"waitForDebuggerOnStart\":false,\"flatten\":"
    "true,\"filter\":[{\"type\":\"iframe\"}]}";
constexpr int64_t kWorkerResumeSeconds = 5;
constexpr char kAutoAttachWorkers[] =
    "{\"autoAttach\":true,\"waitForDebuggerOnStart\":true,\"flatten\":"
    "true,\"filter\":[{\"type\":\"worker\"},{\"type\":\"worklet\"}]}";

NSDictionary* ParseObject(const std::string& json) {
  NSData* data = [NSData dataWithBytes:json.data() length:json.size()];
  id object = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
  return [object isKindOfClass:NSDictionary.class] ? object : nil;
}

NSString* MediaResource(NSString* name) {
  NSString* path = [[NSBundle.mainBundle.resourcePath
      stringByAppendingPathComponent:@"media"]
      stringByAppendingPathComponent:name];
  NSData* data = [NSData dataWithContentsOfFile:path];
  return data ? [[NSString alloc] initWithData:data
                                      encoding:NSUTF8StringEncoding]
              : nil;
}

bool HasHardwareH264Encoder() {
  CFMutableDictionaryRef spec = CFDictionaryCreateMutable(
      kCFAllocatorDefault, 1, &kCFTypeDictionaryKeyCallBacks,
      &kCFTypeDictionaryValueCallBacks);
  if (!spec) {
    return false;
  }
  CFDictionarySetValue(
      spec, kVTVideoEncoderSpecification_RequireHardwareAcceleratedVideoEncoder,
      kCFBooleanTrue);
  VTCompressionSessionRef session = nullptr;
  OSStatus status = VTCompressionSessionCreate(
      kCFAllocatorDefault, 320, 180, kCMVideoCodecType_H264, spec, nullptr,
      nullptr, nullptr, nullptr, &session);
  CFRelease(spec);
  if (session) {
    VTCompressionSessionInvalidate(session);
    CFRelease(session);
  }
  return status == noErr;
}

std::string HardwareVideoCapabilitiesPrefix() {
  static const std::string prefix = [] {
    VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_VP9);
    VTRegisterSupplementalVideoDecoderIfAvailable(kCMVideoCodecType_AV1);
    bool vp9 = VTIsHardwareDecodeSupported(kCMVideoCodecType_VP9);
    bool av1 = VTIsHardwareDecodeSupported(kCMVideoCodecType_AV1);
    bool h264_enc = HasHardwareH264Encoder();
    return std::string("globalThis.__mbgaHwVideo={vp9:") +
           (vp9 ? "true" : "false") + ",av1:" + (av1 ? "true" : "false") +
           ",h264Enc:" + (h264_enc ? "true" : "false") + "};\n";
  }();
  return prefix;
}

const std::string& MediaShim() {
  static const std::string shim = [] {
    NSString* raw = MediaResource(@"shim.js");
    if (!raw || raw.length == 0) {
      return std::string();
    }
    return HardwareVideoCapabilitiesPrefix() + raw.UTF8String;
  }();
  return shim;
}

const std::string& WorkerShimParams() {
  static const std::string params = [] {
    NSString* shim = @(MediaShim().c_str());
    NSRange pages = [shim rangeOfString:@"\n  if (Media && isWindow) {\n"
                                        @"    playPlainFiles();"];
    if (pages.location != NSNotFound) {
      shim = [[shim substringToIndex:pages.location]
          stringByAppendingString:@"})();\n"];
    }
    NSMutableArray<NSString*>* lines = [NSMutableArray array];
    for (NSString* line in [shim componentsSeparatedByString:@"\n"]) {
      NSString* code =
          [line stringByTrimmingCharactersInSet:NSCharacterSet
                                                    .whitespaceCharacterSet];
      if (code.length > 0) {
        [lines addObject:code];
      }
    }
    NSData* json = [NSJSONSerialization dataWithJSONObject:@{
      @"expression" : [lines componentsJoinedByString:@"\n"]
    }
                                                   options:0
                                                     error:nil];
    return std::string(static_cast<const char*>(json.bytes), json.length);
  }();
  return params;
}

const std::string& ConverterWorkerPath() {
  static const std::string path = [] {
    char token[17];
    snprintf(token, sizeof(token), "%08x%08x", arc4random(), arc4random());
    return "/__mbga_media_worker_" + std::string(token) + ".js";
  }();
  return path;
}

std::shared_ptr<const std::string> g_codec_reply;
CFAbsoluteTime g_codec_reply_used = 0;
void ReleaseCodecReplyLater();

std::shared_ptr<const std::string> CodecReply() {
  g_codec_reply_used = CFAbsoluteTimeGetCurrent();
  if (g_codec_reply) {
    return g_codec_reply;
  }
  NSString* worker = MediaResource(@"worker.js");
  NSString* path = [NSBundle.mainBundle.resourcePath
      stringByAppendingPathComponent:@"media/mbga_media.wasm"];
  NSData* wasm = [NSData dataWithContentsOfFile:path];
  NSString* args = @"null,null";
  if (worker && wasm) {
    NSData* json = [NSJSONSerialization dataWithJSONObject:@[
      worker, [wasm base64EncodedStringWithOptions:0],
      @(ConverterWorkerPath().c_str())
    ]
                                                   options:0
                                                     error:nil];
    args = [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
    args = [args substringWithRange:NSMakeRange(1, args.length - 2)];
  }
  NSString* script = [NSString
      stringWithFormat:@"(function(f){if(typeof f==='function')f(%@)})("
                       @"globalThis.__mbgaCodecReady)",
                       args];
  g_codec_reply = std::make_shared<const std::string>(script.UTF8String);
  ReleaseCodecReplyLater();
  return g_codec_reply;
}

void ReleaseCodecReplyLater() {
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 60 * NSEC_PER_SEC),
                 dispatch_get_main_queue(), ^{
                   if (CFAbsoluteTimeGetCurrent() - g_codec_reply_used >= 59) {
                     g_codec_reply.reset();
                   } else {
                     ReleaseCodecReplyLater();
                   }
                 });
}

class CodecDelivery {
 public:
  void Requested(CefRefPtr<CefBrowser> browser) {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (now - last_probe_ < 1) {
      if (!probe_pending_) {
        probe_pending_ = true;
        std::weak_ptr<bool> alive = alive_;
        CodecDelivery* delivery = this;
        dispatch_after(
            dispatch_time(DISPATCH_TIME_NOW,
                          int64_t((1 - (now - last_probe_)) * NSEC_PER_SEC)),
            dispatch_get_main_queue(), ^{
              if (alive.lock()) {
                delivery->probe_pending_ = false;
                delivery->Probe(browser);
              }
            });
      }
      return;
    }
    Probe(browser);
  }

  void Answered(CefRefPtr<CefBrowser> browser, const std::string& answer) {
    size_t word_at = answer.rfind(':');
    if (word_at == std::string::npos || word_at == 0) {
      return;
    }
    size_t document_at = answer.rfind(':', word_at - 1);
    if (document_at == std::string::npos) {
      return;
    }
    std::string frame_id = answer.substr(0, document_at);
    auto probe = probes_.find(frame_id);
    if (probe == probes_.end() || probe->second != answer.substr(word_at + 1)) {
      return;
    }
    probes_.erase(probe);
    std::string document = answer.substr(0, word_at);
    auto sent = sent_.find(document);
    if (sent != sent_.end() && CFAbsoluteTimeGetCurrent() - sent->second < 5) {
      return;
    }
    auto queued =
        std::find_if(queue_.begin(), queue_.end(),
                     [&](const auto& item) { return item.first == frame_id; });
    if (queued != queue_.end()) {
      queued->second = document;
    } else {
      queue_.emplace_back(frame_id, document);
    }
    Serve(browser);
  }

  void Reset() {
    sent_.clear();
    queue_.clear();
    probes_.clear();
  }

 private:
  void Probe(CefRefPtr<CefBrowser> browser) {
    last_probe_ = CFAbsoluteTimeGetCurrent();
    probes_.clear();
    std::vector<CefString> frames;
    browser->GetFrameIdentifiers(frames);
    for (const CefString& id : frames) {
      CefRefPtr<CefFrame> frame = browser->GetFrameByIdentifier(id);
      if (!frame) {
        continue;
      }
      char word[17];
      snprintf(word, sizeof(word), "%08x%08x", arc4random(), arc4random());
      probes_[id.ToString()] = word;
      std::string probe =
          "typeof __mbgaCodecReady==='function'&&__mbgaCodecReady.who('" +
          std::string(kCodecFramePrefix) + id.ToString() + "','" + word + "')";
      frame->ExecuteJavaScript(probe, "", 0);
    }
  }

  void Serve(CefRefPtr<CefBrowser> browser) {
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    std::erase_if(recent_, [&](CFAbsoluteTime t) { return now - t > 10; });
    while (!queue_.empty() && recent_.size() < 8) {
      auto [frame_id, document] = queue_.front();
      queue_.pop_front();
      CefRefPtr<CefFrame> frame = browser->GetFrameByIdentifier(frame_id);
      if (!frame) {
        continue;
      }
      recent_.push_back(now);
      if (sent_.size() > 64) {
        std::erase_if(sent_,
                      [&](const auto& item) { return now - item.second > 60; });
      }
      sent_[document] = now;
      frame->ExecuteJavaScript(*CodecReply(), "", 0);
    }
    if (queue_.empty() || serve_pending_) {
      return;
    }
    serve_pending_ = true;
    double wait = std::max(0.05, 10.05 - (now - recent_.front()));
    std::weak_ptr<bool> alive = alive_;
    CodecDelivery* delivery = this;
    dispatch_after(
        dispatch_time(DISPATCH_TIME_NOW, int64_t(wait * NSEC_PER_SEC)),
        dispatch_get_main_queue(), ^{
          if (alive.lock()) {
            delivery->serve_pending_ = false;
            delivery->Serve(browser);
          }
        });
  }

  CFAbsoluteTime last_probe_ = 0;
  bool probe_pending_ = false;
  bool serve_pending_ = false;
  std::map<std::string, std::string> probes_;
  std::deque<std::pair<std::string, std::string>> queue_;
  std::map<std::string, CFAbsoluteTime> sent_;
  std::vector<CFAbsoluteTime> recent_;
  std::shared_ptr<bool> alive_ = std::make_shared<bool>(true);
};

enum MenuCommand {
  kOpenLinkInNewTab = MENU_ID_USER_FIRST,
  kOpenLinkInSplitView,
  kOpenLinkInNewWindow,
  kOpenLinkInPrivateWindow,
  kSaveLink,
  kCopyLink,
  kCopyCleanLink,
  kReloadFrame,
  kOpenFrame,
  kViewFrameSource,
  kSavePage,
  kOpenImage,
  kSaveImage,
  kCopyImage,
  kCopyImageAddress,
  kOpenMedia,
  kSaveMedia,
  kCopyMediaAddress,
  kLoopMedia,
  kShowMediaControls,
  kPictureInPicture,
  kSearchSelection,
  kLookUpSelection,
  kReload,
  kEmoji,
  kInspect,
  kFirstExtensionItem,
};

NSString* ToNS(const CefString& s) {
  return [NSString stringWithUTF8String:s.ToString().c_str()] ?: @"";
}

NSDictionary* MenuContext(CefRefPtr<CefContextMenuParams> params) {
  int flags = params->GetTypeFlags();
  NSMutableArray* contexts = [NSMutableArray arrayWithObject:@"all"];
  NSString* media = @"";
  switch (params->GetMediaType()) {
    case CM_MEDIATYPE_IMAGE: media = @"image"; break;
    case CM_MEDIATYPE_VIDEO: media = @"video"; break;
    case CM_MEDIATYPE_AUDIO: media = @"audio"; break;
    default: break;
  }
  if (flags & CM_TYPEFLAG_LINK) [contexts addObject:@"link"];
  if (flags & CM_TYPEFLAG_SELECTION) [contexts addObject:@"selection"];
  if (flags & CM_TYPEFLAG_EDITABLE) [contexts addObject:@"editable"];
  if (media.length) [contexts addObject:media];
  if (contexts.count == 1) [contexts addObject:@"page"];
  if ((flags & CM_TYPEFLAG_FRAME) &&
      params->GetFrameUrl() != params->GetPageUrl()) {
    [contexts addObject:@"frame"];
  }
  return @{
    @"contexts" : contexts,
    @"pageUrl" : ToNS(params->GetPageUrl()),
    @"frameUrl" : ToNS(params->GetFrameUrl()),
    @"linkUrl" : ToNS(params->GetLinkUrl()),
    @"srcUrl" : ToNS(params->GetSourceUrl()),
    @"mediaType" : media,
    @"selectionText" : ToNS(params->GetSelectionText()),
    @"editable" : @(params->IsEditable()),
  };
}

bool DebugEvents() {
  static const bool enabled = getenv("MBGA_DEBUG_EVENTS") != nullptr;
  return enabled;
}

void BrowserGone() {
  --g_browser_count;
  if (DebugEvents() && g_quitting) {
    NSLog(@"browser closed, %d left", g_browser_count);
  }
  if (g_browser_count == 0 && g_quitting) {
    CefQuitMessageLoop();
  }
}

class BridgeResourceHandler : public CefResourceHandler {
 public:
  BridgeResourceHandler(std::string profile_path,
                        std::string extension,
                        int browser_id)
      : profile_path_(std::move(profile_path)),
        extension_(std::move(extension)),
        browser_id_(browser_id) {}

  bool Open(CefRefPtr<CefRequest> request,
            bool& handle_request,
            CefRefPtr<CefCallback> callback) override {
    handle_request = false;
    std::string url = request->GetURL().ToString();
    NSString* path = @(url.substr(strlen(kBridgeOrigin)).c_str());
    std::string body;
    if (CefRefPtr<CefPostData> post = request->GetPostData()) {
      CefPostData::ElementVector elements;
      post->GetElements(elements);
      for (const auto& element : elements) {
        size_t size = element->GetBytesCount();
        std::string chunk(size, '\0');
        element->GetBytes(size, chunk.data());
        body += chunk;
      }
    }
    NSString* profile = @(profile_path_.c_str());
    NSString* extension = @(extension_.c_str());
    NSString* text = @(body.c_str()) ?: @"";
    int browser_id = browser_id_;
    CefRefPtr<BridgeResourceHandler> self(this);
    dispatch_async(dispatch_get_main_queue(), ^{
      if (!g_extension_bridge) {
        self->data_ = "null";
        callback->Continue();
        return;
      }
      g_extension_bridge(profile, extension, browser_id, path, text,
                         ^(NSString* json) {
                           self->data_ = json.UTF8String ?: "null";
                           callback->Continue();
                         });
    });
    return true;
  }

  void GetResponseHeaders(CefRefPtr<CefResponse> response,
                          int64_t& response_length,
                          CefString& redirect_url) override {
    response->SetStatus(200);
    response->SetMimeType("application/json");
    response->SetHeaderByName("Access-Control-Allow-Origin", "*", true);
    response_length = static_cast<int64_t>(data_.size());
  }

  bool Read(void* data_out,
            int bytes_to_read,
            int& bytes_read,
            CefRefPtr<CefResourceReadCallback> callback) override {
    size_t left = data_.size() - offset_;
    bytes_read = static_cast<int>(std::min<size_t>(left, bytes_to_read));
    memcpy(data_out, data_.data() + offset_, bytes_read);
    offset_ += bytes_read;
    return bytes_read > 0;
  }

  void Cancel() override {}

 private:
  std::string profile_path_;
  std::string extension_;
  int browser_id_;
  std::string data_;
  size_t offset_ = 0;
  IMPLEMENT_REFCOUNTING(BridgeResourceHandler);
};

class BridgeRequestHandler : public CefResourceRequestHandler {
 public:
  BridgeRequestHandler(std::string profile_path, std::string extension)
      : profile_path_(std::move(profile_path)),
        extension_(std::move(extension)) {}

  CefRefPtr<CefResourceHandler> GetResourceHandler(
      CefRefPtr<CefBrowser> browser,
      CefRefPtr<CefFrame> frame,
      CefRefPtr<CefRequest> request) override {
    return new BridgeResourceHandler(profile_path_, extension_,
                                     browser ? browser->GetIdentifier() : 0);
  }

 private:
  std::string profile_path_;
  std::string extension_;
  IMPLEMENT_REFCOUNTING(BridgeRequestHandler);
};

CefRefPtr<CefResourceRequestHandler> BridgeHandlerFor(
    const std::string& profile_path,
    CefRefPtr<CefRequest> request,
    const CefString& initiator) {
  static const std::string kExtensionScheme = "chrome-extension://";
  std::string origin = initiator.ToString();
  if (origin.rfind(kExtensionScheme, 0) != 0 ||
      request->GetURL().ToString().rfind(kBridgeOrigin, 0) != 0) {
    return nullptr;
  }
  return new BridgeRequestHandler(profile_path,
                                  origin.substr(kExtensionScheme.size()));
}

class ConverterWorkerHandler : public CefResourceRequestHandler {
 public:
  CefRefPtr<CefResourceHandler> GetResourceHandler(
      CefRefPtr<CefBrowser> browser,
      CefRefPtr<CefFrame> frame,
      CefRefPtr<CefRequest> request) override {
    static const std::string source =
        MediaResource(@"worker.js").UTF8String ?: "";
    CefResponse::HeaderMap headers;
    headers.emplace("Cache-Control", "no-store");
    return new CefStreamResourceHandler(
        200, "OK", "text/javascript", headers,
        CefStreamReader::CreateForData(const_cast<char*>(source.data()),
                                       source.size()));
  }

 private:
  IMPLEMENT_REFCOUNTING(ConverterWorkerHandler);
};

CefRefPtr<CefResourceRequestHandler> ConverterWorkerHandlerFor(
    CefRefPtr<CefRequest> request) {
  if (!g_convert_video || request->GetResourceType() != RT_WORKER) {
    return nullptr;
  }
  CefURLParts parts;
  if (!CefParseURL(request->GetURL(), parts) ||
      CefString(&parts.path).ToString() != ConverterWorkerPath() ||
      parts.query.length > 0) {
    return nullptr;
  }
  std::string scheme = CefString(&parts.scheme).ToString();
  if (scheme != "https" && scheme != "http") {
    return nullptr;
  }
  return new ConverterWorkerHandler();
}

class ContextHandler : public CefRequestContextHandler {
 public:
  explicit ContextHandler(std::string path) : path_(std::move(path)) {}

  void OnRequestContextInitialized(
      CefRefPtr<CefRequestContext> request_context) override {
    const char* key = "autofill.credit_card_enabled";
    CefRefPtr<CefValue> value = CefValue::Create();
    value->SetBool(false);
    CefString error;
    if ((!request_context->CanSetPreference(key) ||
         !request_context->SetPreference(key, value, error)) &&
        DebugEvents()) {
      NSLog(@"Could not disable %s: %@", key, ToNS(error));
    }
  }

  CefRefPtr<CefResourceRequestHandler> GetResourceRequestHandler(
      CefRefPtr<CefBrowser> browser,
      CefRefPtr<CefFrame> frame,
      CefRefPtr<CefRequest> request,
      bool is_navigation,
      bool is_download,
      const CefString& request_initiator,
      bool& disable_default_handling) override {
    if (CefRefPtr<CefResourceRequestHandler> worker =
            ConverterWorkerHandlerFor(request)) {
      return worker;
    }
    return BridgeHandlerFor(path_, request, request_initiator);
  }

 private:
  std::string path_;
  IMPLEMENT_REFCOUNTING(ContextHandler);
};

NSString* DocumentScriptFor(const std::string& url) {
  if (url.rfind("https://", 0) == 0 || url.rfind("http://", 0) == 0) {
    return g_request_filter_enabled && g_page_script
               ? g_page_script(@(url.c_str()))
               : nil;
  }
  if (url.rfind("chrome-extension://", 0) == 0) {
    return g_extension_script ? g_extension_script(@(url.c_str())) : nil;
  }
  return nil;
}

CefRefPtr<CefDictionaryValue> BrowserExtraInfo(const std::string& url) {
  CefRefPtr<CefDictionaryValue> info = CefDictionaryValue::Create();
  bool convert = g_convert_video && !MediaShim().empty();
  info->SetBool("convert_video", convert);
  info->SetBool("low_power", g_low_power_mode);
  if (convert) {
    info->SetString("hw_video_prefix", HardwareVideoCapabilitiesPrefix());
  }
  CefURLParts parts;
  if (!url.empty() && CefParseURL(url, parts)) {
    std::string scheme = CefString(&parts.scheme).ToString();
    if (scheme == "http" || scheme == "https" || scheme == "chrome-extension") {
      NSString* script = DocumentScriptFor(url);
      if (script.length > 0) {
        info->SetString("doc_host", CefString(&parts.host));
        info->SetString("doc_script", script.UTF8String);
      }
    }
  }
  return info;
}

bool IsEphemeralPath(const std::string& path) {
  return path.empty() || path[0] != '/';
}

std::string ContextKey(CefRefPtr<CefBrowser> browser) {
  if (!browser) {
    return std::string();
  }
  CefRefPtr<CefRequestContext> context =
      browser->GetHost()->GetRequestContext();
  for (const auto& [key, known] : g_contexts) {
    if (IsEphemeralPath(key) && known->IsSame(context)) {
      return key;
    }
  }
  return context->GetCachePath().ToString();
}

CefRefPtr<CefRequestContext> ContextForPath(const std::string& path) {
  auto it = g_contexts.find(path);
  if (it != g_contexts.end()) {
    return it->second;
  }
  CefRequestContextSettings settings;
  if (!IsEphemeralPath(path)) {
    CefString(&settings.cache_path) = path;
    settings.persist_session_cookies = true;
  }
  CefRefPtr<CefRequestContext> context =
      CefRequestContext::CreateContext(settings, new ContextHandler(path));
  g_contexts[path] = context;
  return context;
}

NSString* UniqueDownloadPath(NSString* suggested) {
  NSString* dir = [NSSearchPathForDirectoriesInDomains(
                      NSDownloadsDirectory, NSUserDomainMask, YES) firstObject]
                      ?: NSTemporaryDirectory();
  NSString* name = suggested.length ? suggested.lastPathComponent : @"download";
  NSString* base = name.stringByDeletingPathExtension;
  NSString* ext = name.pathExtension;
  NSString* path = [dir stringByAppendingPathComponent:name];
  NSFileManager* fm = NSFileManager.defaultManager;
  for (int i = 1; [fm fileExistsAtPath:path]; i++) {
    NSString* candidate = [NSString stringWithFormat:@"%@ (%d)", base, i];
    if (ext.length) {
      candidate = [candidate stringByAppendingPathExtension:ext];
    }
    path = [dir stringByAppendingPathComponent:candidate];
  }
  return path;
}

MBDownloadState DownloadState(CefRefPtr<CefDownloadItem> item) {
  if (item->IsComplete()) {
    return MBDownloadStateDone;
  }
  if (item->IsCanceled()) {
    return MBDownloadStateCanceled;
  }
  if (item->IsInterrupted()) {
    return MBDownloadStateFailed;
  }
  return item->IsPaused() ? MBDownloadStatePaused : MBDownloadStateRunning;
}

MBPermissionPrompt* PermissionPrompt(const CefString& origin,
                                     NSString* action,
                                     void (^done)(NSModalResponse)) {
  NSString* host = [NSURL URLWithString:ToNS(origin)].host ?: ToNS(origin);
  return [[MBPermissionPrompt alloc]
      initWithMessage:[NSString
                          stringWithFormat:@"%@ wants to %@", host, action]
                 done:done];
}

void AskPermission(CefRefPtr<CefBrowser> browser, MBPermissionPrompt* prompt) {
  NSView* browser_view =
      (__bridge NSView*)browser->GetHost()->GetWindowHandle();
  if ([browser_view.superview isKindOfClass:[MBWebView class]]) {
    [(MBWebView*)browser_view.superview engineAddPrompt:prompt];
  } else {
    [prompt showForView:browser_view];
  }
}

NSString* DescribeMedia(uint32_t permissions) {
  NSMutableArray* parts = [NSMutableArray array];
  if (permissions & CEF_MEDIA_PERMISSION_DEVICE_VIDEO_CAPTURE) {
    [parts addObject:@"use your camera"];
  }
  if (permissions & CEF_MEDIA_PERMISSION_DEVICE_AUDIO_CAPTURE) {
    [parts addObject:@"use your microphone"];
  }
  bool audio = permissions & CEF_MEDIA_PERMISSION_DESKTOP_AUDIO_CAPTURE;
  if (permissions & CEF_MEDIA_PERMISSION_DESKTOP_VIDEO_CAPTURE) {
    [parts addObject:audio ? @"share your screen and system audio"
                           : @"share your screen"];
  } else if (audio) {
    [parts addObject:@"share your system audio"];
  }
  return [parts componentsJoinedByString:@" and "];
}

std::vector<cef_content_setting_types_t> DeviceSettings(uint32_t permissions) {
  if (permissions & (CEF_MEDIA_PERMISSION_DESKTOP_VIDEO_CAPTURE |
                     CEF_MEDIA_PERMISSION_DESKTOP_AUDIO_CAPTURE)) {
    return {};
  }
  std::vector<cef_content_setting_types_t> settings;
  if (permissions & CEF_MEDIA_PERMISSION_DEVICE_AUDIO_CAPTURE) {
    settings.push_back(CEF_CONTENT_SETTING_TYPE_MEDIASTREAM_MIC);
  }
  if (permissions & CEF_MEDIA_PERMISSION_DEVICE_VIDEO_CAPTURE) {
    settings.push_back(CEF_CONTENT_SETTING_TYPE_MEDIASTREAM_CAMERA);
  }
  return settings;
}

NSString* DescribePrompt(uint32_t permissions) {
  NSMutableArray* parts = [NSMutableArray array];
  auto add = [&](uint32_t flag, NSString* action) {
    if (permissions & flag) [parts addObject:action];
  };
  add(CEF_PERMISSION_TYPE_GEOLOCATION, @"know your location");
  add(CEF_PERMISSION_TYPE_NOTIFICATIONS, @"show notifications");
  add(CEF_PERMISSION_TYPE_CAMERA_STREAM, @"use your camera");
  add(CEF_PERMISSION_TYPE_MIC_STREAM, @"use your microphone");
  add(CEF_PERMISSION_TYPE_CAMERA_PAN_TILT_ZOOM,
      @"pan, tilt and zoom your camera");
  add(CEF_PERMISSION_TYPE_CAPTURED_SURFACE_CONTROL, @"control the shared tab");
  add(CEF_PERMISSION_TYPE_CLIPBOARD, @"read your clipboard");
  add(CEF_PERMISSION_TYPE_MIDI_SYSEX,
      @"send and receive MIDI system exclusive messages");
  add(CEF_PERMISSION_TYPE_LOCAL_FONTS, @"use fonts installed on your Mac");
  add(CEF_PERMISSION_TYPE_STORAGE_ACCESS, @"access its cookies and site data");
  add(CEF_PERMISSION_TYPE_TOP_LEVEL_STORAGE_ACCESS,
      @"allow embedded sites to access their cookies and site data");
  add(CEF_PERMISSION_TYPE_DISK_QUOTA, @"store more data on your Mac");
  add(CEF_PERMISSION_TYPE_IDLE_DETECTION, @"know when you are active");
  add(CEF_PERMISSION_TYPE_MULTIPLE_DOWNLOADS, @"download multiple files");
  add(CEF_PERMISSION_TYPE_WINDOW_MANAGEMENT,
      @"manage windows across your displays");
  add(CEF_PERMISSION_TYPE_KEYBOARD_LOCK, @"capture keyboard shortcuts");
  add(CEF_PERMISSION_TYPE_POINTER_LOCK, @"lock your pointer");
  add(CEF_PERMISSION_TYPE_FILE_SYSTEM_ACCESS,
      @"access files and folders on your Mac");
  add(CEF_PERMISSION_TYPE_LOCAL_NETWORK_ACCESS_DEPRECATED |
          CEF_PERMISSION_TYPE_LOCAL_NETWORK,
      @"connect to devices on your local network");
  add(CEF_PERMISSION_TYPE_LOOPBACK_NETWORK,
      @"connect to apps running on your Mac");
  add(CEF_PERMISSION_TYPE_SENSORS, @"use your device sensors");
  add(CEF_PERMISSION_TYPE_AR_SESSION, @"use augmented reality");
  add(CEF_PERMISSION_TYPE_VR_SESSION, @"use virtual reality");
  add(CEF_PERMISSION_TYPE_HAND_TRACKING, @"track your hand movements");
  add(CEF_PERMISSION_TYPE_IDENTITY_PROVIDER, @"act as an identity provider");
  add(CEF_PERMISSION_TYPE_PROTECTED_MEDIA_IDENTIFIER,
      @"identify your device to play protected content");
  add(CEF_PERMISSION_TYPE_REGISTER_PROTOCOL_HANDLER,
      @"open links for a specific protocol");
  add(CEF_PERMISSION_TYPE_WEB_APP_INSTALLATION, @"install a web app");
  return [parts componentsJoinedByString:@" and "];
}

constexpr uint32_t kCertErrors =
    CERT_STATUS_COMMON_NAME_INVALID | CERT_STATUS_DATE_INVALID |
    CERT_STATUS_AUTHORITY_INVALID | CERT_STATUS_REVOKED | CERT_STATUS_INVALID |
    CERT_STATUS_WEAK_SIGNATURE_ALGORITHM | CERT_STATUS_NON_UNIQUE_NAME |
    CERT_STATUS_WEAK_KEY | CERT_STATUS_PINNED_KEY_MISSING |
    CERT_STATUS_NAME_CONSTRAINT_VIOLATION | CERT_STATUS_VALIDITY_TOO_LONG |
    CERT_STATUS_CT_COMPLIANCE_FAILED;

struct PageSecurity {
  MBConnectionSecurity level = MBConnectionSecurityNone;
  CefRefPtr<CefX509Certificate> certificate;
  NSString* problem = nil;
};

bool IsCertError(int code) {
  return code <= ERR_CERT_COMMON_NAME_INVALID && code > ERR_CERT_END;
}

NSString* DescribeCertProblem(int code, uint32_t status) {
  if (code == ERR_CERT_DATE_INVALID || (status & CERT_STATUS_DATE_INVALID)) {
    return @"The site's certificate has expired or isn't valid yet.";
  }
  if (code == ERR_CERT_AUTHORITY_INVALID ||
      (status & CERT_STATUS_AUTHORITY_INVALID)) {
    return @"The site's certificate isn't issued by an authority your Mac "
           @"trusts.";
  }
  if (code == ERR_CERT_COMMON_NAME_INVALID ||
      (status & CERT_STATUS_COMMON_NAME_INVALID)) {
    return @"The site's certificate belongs to a different site.";
  }
  if (code == ERR_CERT_REVOKED || (status & CERT_STATUS_REVOKED)) {
    return @"The site's certificate has been revoked.";
  }
  return @"The site's certificate isn't valid.";
}

cef_content_setting_types_t ContentSettingFor(MBSitePermission permission) {
  switch (permission) {
    case MBSitePermissionCamera:
      return CEF_CONTENT_SETTING_TYPE_MEDIASTREAM_CAMERA;
    case MBSitePermissionMicrophone:
      return CEF_CONTENT_SETTING_TYPE_MEDIASTREAM_MIC;
    case MBSitePermissionLocation: return CEF_CONTENT_SETTING_TYPE_GEOLOCATION;
    case MBSitePermissionNotifications:
      return CEF_CONTENT_SETTING_TYPE_NOTIFICATIONS;
    case MBSitePermissionPopups: return CEF_CONTENT_SETTING_TYPE_POPUPS;
  }
  return CEF_CONTENT_SETTING_TYPE_NOTIFICATIONS;
}

void ReleasePopupWait(CefRefPtr<CefBrowser> opener) {
  opener->GetHost()->ExecuteDevToolsMethod(0, "Runtime.runIfWaitingForDebugger",
                                           nullptr);
}

MBPermissionState PopupPermission(CefRefPtr<CefRequestContext> context,
                                  const std::string& origin) {
  auto setting = context->GetContentSetting(origin, origin,
                                            CEF_CONTENT_SETTING_TYPE_POPUPS);
  if (setting ==
      context->GetContentSetting("", "", CEF_CONTENT_SETTING_TYPE_POPUPS)) {
    auto exceptions =
        context->GetPreference("profile.content_settings.exceptions.popups");
    auto rules = exceptions ? exceptions->GetDictionary() : nullptr;
    std::string key = origin;
    if (key.ends_with('/')) {
      key.pop_back();
    }
    auto rule = rules ? rules->GetDictionary(key + ",*") : nullptr;
    if (!rule || !rule->HasKey("setting")) {
      return MBPermissionStateAsk;
    }
  }
  return setting == CEF_CONTENT_SETTING_VALUE_ALLOW ? MBPermissionStateAllow
                                                    : MBPermissionStateBlock;
}

bool BlocksPopups(CefRefPtr<CefBrowser> browser, bool user_gesture) {
  CefRefPtr<CefFrame> main = browser->GetMainFrame();
  if (!main) {
    return true;
  }
  CefURLParts parts;
  if (!CefParseURL(main->GetURL(), parts) || !parts.origin.length) {
    return !user_gesture;
  }
  auto state = PopupPermission(browser->GetHost()->GetRequestContext(),
                               CefString(&parts.origin).ToString());
  return state == MBPermissionStateBlock ||
         (!user_gesture && state != MBPermissionStateAllow);
}

NSDate* DateFrom(const CefBaseTime& time) {
  cef_time_t exploded;
  double seconds = 0;
  if (time.val == 0 || !cef_time_from_basetime(time, &exploded) ||
      !cef_time_to_doublet(&exploded, &seconds)) {
    return nil;
  }
  return [NSDate dateWithTimeIntervalSince1970:seconds];
}

void AppendDER(NSMutableArray<NSData*>* chain, CefRefPtr<CefBinaryValue> der) {
  if (!der || der->GetSize() == 0) {
    return;
  }
  NSMutableData* data = [NSMutableData dataWithLength:der->GetSize()];
  der->GetData(data.mutableBytes, data.length, 0);
  [chain addObject:data];
}

bool IsExtensionsPage(const std::string& url) {
  for (const char* prefix :
       {"chrome://extensions", "https://chromewebstore.google.com/",
        "https://chrome.google.com/webstore"}) {
    if (url.rfind(prefix, 0) == 0) {
      return true;
    }
  }
  return false;
}

bool IsReservedShortcut(NSEvent* event, unichar& c) {
  NSEventModifierFlags flags =
      event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask &
      (NSEventModifierFlagCommand | NSEventModifierFlagControl |
       NSEventModifierFlagOption | NSEventModifierFlagShift);
  NSString* key = event.charactersIgnoringModifiers.lowercaseString;
  if (key.length != 1) {
    return false;
  }
  c = [key characterAtIndex:0];
  if (c > 0x7F && c < 0xF700) {
    static const std::map<unsigned short, unichar> kAnsiKeys = {
        {17, 't'}, {13, 'w'}, {37, 'l'}, {12, 'q'}, {18, '1'}, {19, '2'},
        {20, '3'}, {21, '4'}, {23, '5'}, {22, '6'}, {26, '7'}, {28, '8'},
        {25, '9'}, {29, '0'}, {15, 'r'}, {3, 'f'},  {5, 'g'},  {24, '='},
        {27, '-'}, {33, '['}, {30, ']'}, {34, 'i'}, {38, 'j'}, {35, 'p'}};
    auto it = kAnsiKeys.find(event.keyCode);
    if (it == kAnsiKeys.end()) {
      return false;
    }
    c = it->second;
  }
  if (flags == NSEventModifierFlagCommand) {
    return c == 't' || c == 'w' || c == 'l' || c == 'q' || c == 'r' ||
           c == 'f' || c == 'g' || c == '+' || c == '=' || c == '-' ||
           c == '[' || c == ']' || (c >= '0' && c <= '9');
  }
  if (flags == (NSEventModifierFlagCommand | NSEventModifierFlagShift)) {
    if (c == '=') c = '+';
    return c == 'i' || c == 'j' || c == 'r' || c == 'g' || c == '+' || c == 'p';
  }
  if (!flags && c == NSF12FunctionKey) return true;
  if (flags == NSEventModifierFlagControl ||
      flags == (NSEventModifierFlagControl | NSEventModifierFlagShift)) {
    return c == '\t' || (c >= '1' && c <= '9');
  }
  if (flags == (NSEventModifierFlagCommand | NSEventModifierFlagOption)) {
    return c == NSUpArrowFunctionKey || c == NSDownArrowFunctionKey;
  }
  return false;
}

bool PerformReservedShortcut(NSEvent* event) {
  unichar c;
  if (!IsReservedShortcut(event, c)) return false;
  if ([NSApp.mainMenu performKeyEquivalent:event]) return true;
  NSString* key = [NSString stringWithCharacters:&c length:1];
  if ([key isEqualToString:event.charactersIgnoringModifiers]) return false;
  NSEvent* mapped = [NSEvent keyEventWithType:event.type
                                     location:event.locationInWindow
                                modifierFlags:event.modifierFlags
                                    timestamp:event.timestamp
                                 windowNumber:event.windowNumber
                                      context:nil
                                   characters:key
                  charactersIgnoringModifiers:key
                                    isARepeat:event.isARepeat
                                      keyCode:event.keyCode];
  return [NSApp.mainMenu performKeyEquivalent:mapped];
}

bool Omitted(const std::string& name) {
  static const std::set<std::string> omitted = [] {
    std::set<std::string> names;
    if (const char* env = getenv("MBGA_ENGINE_OMIT")) {
      for (NSString* token in [@(env) componentsSeparatedByString:@" "]) {
        if (token.length) {
          names.insert(token.UTF8String);
        }
      }
    }
    return names;
  }();
  return omitted.count(name) > 0;
}

void AppendToListSwitch(CefRefPtr<CefCommandLine> command_line,
                        const std::string& name,
                        const std::string& items) {
  std::string value = command_line->GetSwitchValue(name);
  for (NSString* item in [@(items.c_str()) componentsSeparatedByString:@","]) {
    NSString* feature = [item componentsSeparatedByString:@":"].firstObject;
    if (!Omitted(feature.UTF8String)) {
      value += (value.empty() ? "" : ",") + std::string(item.UTF8String);
    }
  }
  if (!value.empty()) {
    command_line->AppendSwitchWithValue(name, value);
  }
}

void AppendDefaultSwitch(CefRefPtr<CefCommandLine> command_line,
                         const std::string& name,
                         const std::string& value = "") {
  if (Omitted(name)) {
    return;
  }
  if (value.empty()) {
    command_line->AppendSwitch(name);
  } else {
    command_line->AppendSwitchWithValue(name, value);
  }
}

void AppendSwitchesFromEnvironment(CefRefPtr<CefCommandLine> command_line) {
  const char* env = getenv("MBGA_ENGINE_SWITCHES");
  if (!env) {
    return;
  }
  for (NSString* token in [@(env) componentsSeparatedByString:@" "]) {
    if (![token hasPrefix:@"--"]) {
      continue;
    }
    NSString* body = [token substringFromIndex:2];
    NSRange eq = [body rangeOfString:@"="];
    if (eq.location == NSNotFound) {
      command_line->AppendSwitch(body.UTF8String);
      continue;
    }
    std::string name = [body substringToIndex:eq.location].UTF8String;
    std::string value = [body substringFromIndex:eq.location + 1].UTF8String;
    if (name == "enable-features" || name == "disable-features" ||
        name == "load-extension") {
      AppendToListSwitch(command_line, name, value);
    } else if (name == "js-flags" && command_line->HasSwitch("js-flags")) {
      command_line->AppendSwitchWithValue(
          name, command_line->GetSwitchValue(name).ToString() + " " + value);
    } else {
      command_line->AppendSwitchWithValue(name, value);
    }
  }
}

NSString* ResolveLaunchArgument(const std::string& arg,
                                const std::string& cwd) {
  if (arg.empty() || arg[0] == '-') {
    return nil;
  }
  size_t scheme = arg.find("://");
  size_t slash = arg.find('/');
  if ((scheme != std::string::npos &&
       (slash == std::string::npos || scheme < slash)) ||
      arg.rfind("about:", 0) == 0 || arg.rfind("data:", 0) == 0 ||
      arg.rfind("view-source:", 0) == 0) {
    return ToNS(arg);
  }
  NSString* raw = ToNS(arg);
  NSString* expanded = raw.stringByExpandingTildeInPath;
  NSString* path = expanded;
  if (![path hasPrefix:@"/"]) {
    NSString* base = cwd.empty()
                         ? NSFileManager.defaultManager.currentDirectoryPath
                         : ToNS(cwd);
    path = [base stringByAppendingPathComponent:expanded];
  }
  if ([raw hasPrefix:@"/"] || [raw hasPrefix:@"./"] || [raw hasPrefix:@"../"] ||
      [raw hasPrefix:@"~/"] ||
      [NSFileManager.defaultManager fileExistsAtPath:path]) {
    return [NSURL fileURLWithPath:path].URLByStandardizingPath.absoluteString;
  }
  return nil;
}

class BrowserApp : public CefApp, public CefBrowserProcessHandler {
 public:
  CefRefPtr<CefBrowserProcessHandler> GetBrowserProcessHandler() override {
    return this;
  }

  bool OnAlreadyRunningAppRelaunch(
      CefRefPtr<CefCommandLine> command_line,
      const CefString& current_directory) override {
    CefCommandLine::ArgumentList args;
    if (command_line) {
      command_line->GetArguments(args);
    }
    std::string cwd = current_directory.ToString();
    NSMutableArray<NSString*>* urls = [NSMutableArray array];
    for (const CefString& item : args) {
      if (NSString* url = ResolveLaunchArgument(item.ToString(), cwd)) {
        [urls addObject:url];
      }
    }
    dispatch_async(dispatch_get_main_queue(), ^{
      if (g_relaunch_handler) {
        g_relaunch_handler(urls);
      }
    });
    return true;
  }

  void OnBeforeCommandLineProcessing(
      const CefString& process_type,
      CefRefPtr<CefCommandLine> command_line) override {
    if (!process_type.empty()) {
      return;
    }

    AppendDefaultSwitch(command_line, "process-per-site");
    if (!g_strict_site_isolation) {
      AppendToListSwitch(command_line, "disable-features", "SitePerProcess");
      AppendDefaultSwitch(command_line, "renderer-process-limit", "10");
      AppendToListSwitch(
          command_line, "enable-features",
          "AndroidWarmUpSpareRendererWithTimeout:"
          "spare_renderer_creation_timing/delayed-during-loading/"
          "spare_renderer_timeout_seconds/0");
      if (!g_isolated_origins.empty()) {
        AppendDefaultSwitch(command_line, "isolate-origins",
                            g_isolated_origins);
      }
    }

    AppendToListSwitch(command_line, "enable-features",
                       "MemoryPurgeInBackground:"
                       "memory_purge_background_min_delay/60s/"
                       "memory_purge_background_max_delay/180s");
    AppendToListSwitch(command_line, "enable-features", "MemoryPurgeOnFreeze");
    AppendToListSwitch(command_line, "enable-features",
                       "MemoryCacheStrongReference:"
                       "memory_cache_strong_ref_total_size_threshold/50331648");
    AppendToListSwitch(command_line, "enable-features",
                       "ReclaimPrepaintTilesWhenIdle,ReclaimOldPrepaintTiles");
    AppendToListSwitch(command_line, "enable-features",
                       "NetworkServiceInProcess2");
    AppendToListSwitch(command_line, "enable-blink-features",
                       "MediaSourceExtensionsForWebCodecs");
    AppendToListSwitch(
        command_line, "enable-features",
        "ThrottleUnimportantFrameTimers,ThrottleUnimportantFrameRate,"
        "ThrottleRepeatedNoDamageFrames,AlignWakeUps,TimerSlackMac,"
        "InvisibleSVGAnimationThrottling,V8SingleThreadedGCInBackground,"
        "RestrictThreadPoolInBackground,"
        "IsolatesPriorityBestEffortWhenHidden,"
        "SingleVideoFrameRateThrottling,VideoToolboxCompressedPixelFormats,"
        "VTVideoEncodeAcceleratorOpaqueSharedImageEncode,"
        "CADisplayLinkInBrowser,ClearCanvasResourcesInBackground,"
        "Canvas2DHibernation,HideDelegatedFrameHostMac,"
        "AudioOutputControllerRequestBeforeRead,"
        "SkiaGraphiteUsePersistentCache,BatterySaverModeAlignWakeUps");
    AppendDefaultSwitch(command_line, "disk-cache-size", "536870912");
    AppendDefaultSwitch(command_line, "disable-component-update");
    AppendDefaultSwitch(command_line, "disable-domain-reliability");
    AppendDefaultSwitch(command_line, "disable-breakpad");
    AppendDefaultSwitch(command_line, "metrics-recording-only");
    command_line->AppendSwitch("disable-chrome-login-prompt");
    AppendToListSwitch(
        command_line, "disable-features",
        "OptimizationHints,"
        "OptimizationGuideModelDownloading,OptimizationHintsFetching,"
        "OptimizationTargetPrediction,SegmentationPlatform,"
        "AutofillServerCommunication,MediaRouter,DialMediaRouteProvider,"
        "LiveCaption,Translate,BrowsingTopics,InterestGroupStorage,"
        "PrivacySandboxAdsAPIsOverride,AudioServiceOutOfProcess,Prerender2,"
        "WebPayments");

    if (g_pipe_write >= 0) {
      command_line->AppendSwitch("remote-debugging-pipe");
      AppendToListSwitch(command_line, "disable-features",
                         "DisableLoadExtensionCommandLineSwitch");
      if (g_extension_helper) {
        NSString* helper = [NSBundle.mainBundle.resourcePath
            stringByAppendingPathComponent:@"extension"];
        AppendToListSwitch(command_line, "load-extension", helper.UTF8String);
      }
    }
    AppendSwitchesFromEnvironment(command_line);

#if defined(MBGA_MOCK_KEYCHAIN)
    command_line->AppendSwitch("use-mock-keychain");
#endif
  }

 private:
  IMPLEMENT_REFCOUNTING(BrowserApp);
};

std::string SaveAsKey(CefRefPtr<CefBrowser> browser, const std::string& url) {
  return ContextKey(browser) + "\n" + url;
}

void StartSaveAs(CefRefPtr<CefBrowser> browser, const std::string& url) {
  g_save_as_urls.insert(SaveAsKey(browser, url));
  browser->GetHost()->StartDownload(url);
}

NSString* MediaAtPoint(CefRefPtr<CefBrowser> browser,
                       CefRefPtr<CefContextMenuParams> params,
                       const char* type) {
  double zoom = pow(1.2, browser->GetHost()->GetZoomLevel());
  return [NSString
      stringWithFormat:
          @"const find = r => { for (const e of r.elementsFromPoint(%f, %f)) "
          @"{ if (e instanceof %s) return e; const m = e.shadowRoot && "
          @"e.shadowRoot !== r && find(e.shadowRoot); if (m) return m; } }; "
          @"const m = find(document);",
          params->GetXCoord() / zoom, params->GetYCoord() / zoom, type];
}

constexpr uint32_t kKeyModifiers =
    EVENTFLAG_SHIFT_DOWN | EVENTFLAG_CONTROL_DOWN | EVENTFLAG_ALT_DOWN |
    EVENTFLAG_COMMAND_DOWN | EVENTFLAG_ALTGR_DOWN;

class BaseClient : public CefClient,
                   public CefDownloadHandler,
                   public CefPermissionHandler,
                   public CefKeyboardHandler {
 public:
  CefRefPtr<CefDownloadHandler> GetDownloadHandler() override { return this; }
  CefRefPtr<CefPermissionHandler> GetPermissionHandler() override {
    return this;
  }
  CefRefPtr<CefKeyboardHandler> GetKeyboardHandler() override { return this; }

  bool OnBeforeDownload(
      CefRefPtr<CefBrowser> browser,
      CefRefPtr<CefDownloadItem> download_item,
      const CefString& suggested_name,
      CefRefPtr<CefBeforeDownloadCallback> callback) override {
    auto pending = g_save_as_urls.find(
        SaveAsKey(browser, download_item->GetOriginalUrl().ToString()));
    bool ask = pending != g_save_as_urls.end();
    if (ask) {
      g_save_as_urls.erase(pending);
    }
    callback->Continue(UniqueDownloadPath(ToNS(suggested_name)).UTF8String,
                       ask);
    return true;
  }

  void OnDownloadUpdated(CefRefPtr<CefBrowser> browser,
                         CefRefPtr<CefDownloadItem> download_item,
                         CefRefPtr<CefDownloadItemCallback> callback) override {
    if (!browser) return;
    MBDownloadState state = DownloadState(download_item);
    std::string context = ContextKey(browser);
    bool ephemeral = IsEphemeralPath(context);
    uint32_t& identifier =
        g_download_ids[{browser->GetIdentifier(), download_item->GetId()}];
    if (!identifier) {
      if (context.empty()) return;
      identifier = ++g_last_download;
    }
    if (g_finished_downloads.count(identifier)) {
      return;
    }
    if (state == MBDownloadStateRunning || state == MBDownloadStatePaused) {
      g_downloads[identifier] = callback;
    } else {
      g_downloads.erase(identifier);
      g_finished_downloads.insert(identifier);
    }
    if (state == MBDownloadStateDone && !ephemeral) {
      [NSDistributedNotificationCenter.defaultCenter
          postNotificationName:@"com.apple.DownloadFileFinished"
                        object:ToNS(download_item->GetFullPath())];
    }
    if (g_download_handler) {
      g_download_handler([[MBDownload alloc] initWithItem:download_item
                                               identifier:identifier
                                                    state:state
                                                ephemeral:ephemeral]);
    }
  }

  bool OnRequestMediaAccessPermission(
      CefRefPtr<CefBrowser> browser,
      CefRefPtr<CefFrame> frame,
      const CefString& requesting_origin,
      uint32_t requested_permissions,
      CefRefPtr<CefMediaAccessCallback> callback) override {
    CefRefPtr<CefFrame> main = browser->GetMainFrame();
    if (!main) {
      callback->Continue(CEF_MEDIA_PERMISSION_NONE);
      return true;
    }
    CefRefPtr<CefRequestContext> context =
        browser->GetHost()->GetRequestContext();
    std::string origin = requesting_origin;
    std::string top = main->GetURL();
    std::vector<cef_content_setting_types_t> settings =
        DeviceSettings(requested_permissions);
    if (!settings.empty()) {
      bool all_allowed = true;
      for (cef_content_setting_types_t setting : settings) {
        cef_content_setting_values_t value =
            context->GetContentSetting(origin, top, setting);
        if (value == CEF_CONTENT_SETTING_VALUE_BLOCK) {
          callback->Continue(CEF_MEDIA_PERMISSION_NONE);
          return true;
        }
        all_allowed &= value == CEF_CONTENT_SETTING_VALUE_ALLOW;
      }
      if (all_allowed) {
        callback->Continue(requested_permissions);
        return true;
      }
    }
    MBPermissionPrompt* prompt = PermissionPrompt(
        requesting_origin, DescribeMedia(requested_permissions),
        ^(NSModalResponse response) {
          bool allowed = response == NSAlertFirstButtonReturn;
          if (!allowed && response != NSAlertSecondButtonReturn) {
            callback->Cancel();
            return;
          }
          for (auto setting : settings) {
            context->SetContentSetting(origin, top, setting,
                                       allowed
                                           ? CEF_CONTENT_SETTING_VALUE_ALLOW
                                           : CEF_CONTENT_SETTING_VALUE_BLOCK);
          }
          callback->Continue(allowed ? requested_permissions
                                     : CEF_MEDIA_PERMISSION_NONE);
        });
    AskPermission(browser, prompt);
    return true;
  }

  bool OnShowPermissionPrompt(
      CefRefPtr<CefBrowser> browser,
      uint64_t prompt_id,
      const CefString& requesting_origin,
      uint32_t requested_permissions,
      CefRefPtr<CefPermissionPromptCallback> callback) override {
    NSString* action = DescribePrompt(requested_permissions);
    if (!action.length) return false;
    CefRefPtr<BaseClient> self(this);
    MBPermissionPrompt* prompt = PermissionPrompt(
        requesting_origin, action, ^(NSModalResponse response) {
          self->prompts_.erase(prompt_id);
          auto result = CEF_PERMISSION_RESULT_IGNORE;
          if (response == NSAlertFirstButtonReturn)
            result = CEF_PERMISSION_RESULT_ACCEPT;
          if (response == NSAlertSecondButtonReturn)
            result = CEF_PERMISSION_RESULT_DENY;
          callback->Continue(result);
        });
    prompts_[prompt_id] = prompt;
    AskPermission(browser, prompt);
    return true;
  }

  void OnDismissPermissionPrompt(
      CefRefPtr<CefBrowser> browser,
      uint64_t prompt_id,
      cef_permission_request_result_t result) override {
    auto it = prompts_.find(prompt_id);
    if (it == prompts_.end()) return;
    MBPermissionPrompt* prompt = it->second;
    prompts_.erase(it);
    [prompt dismiss];
  }

  bool OnPreKeyEvent(CefRefPtr<CefBrowser> browser,
                     const CefKeyEvent& event,
                     CefEventHandle os_event,
                     bool* is_keyboard_shortcut) override {
    if (event.type != KEYEVENT_RAWKEYDOWN || !os_event) {
      return false;
    }
    NSEvent* ns_event = (__bridge NSEvent*)os_event;
    if (ns_event.type != NSEventTypeKeyDown) {
      return false;
    }
    if (!event.focus_on_editable_field &&
        (event.modifiers & kKeyModifiers) == EVENTFLAG_COMMAND_DOWN) {
      if (event.windows_key_code == 37 && browser->CanGoBack()) {
        browser->GoBack();
        return true;
      }
      if (event.windows_key_code == 39 && browser->CanGoForward()) {
        browser->GoForward();
        return true;
      }
    }
    return PerformReservedShortcut(ns_event);
  }

  bool OnKeyEvent(CefRefPtr<CefBrowser> browser,
                  const CefKeyEvent& event,
                  CefEventHandle os_event) override {
    if (event.type != KEYEVENT_RAWKEYDOWN || event.windows_key_code != 27 ||
        event.focus_on_editable_field || (event.modifiers & kKeyModifiers)) {
      return false;
    }
    if (browser->GetHost()->IsFullscreen()) {
      browser->GetHost()->ExitFullscreen(true);
      return true;
    }
    if (!browser->IsLoading()) return false;
    browser->StopLoad();
    return true;
  }

 private:
  std::map<uint64_t, MBPermissionPrompt*> prompts_;
};

class PopupMedia : public CefDevToolsMessageObserver {
 public:
  using Then = std::function<void(NSDictionary* result)>;

  static CefRefPtr<PopupMedia> Ensure(CefRefPtr<CefBrowser> browser) {
    if (CefRefPtr<PopupMedia> existing = For(browser)) {
      return existing;
    }
    CefRefPtr<PopupMedia> media(new PopupMedia);
    All()[browser->GetIdentifier()] = media;
    return media;
  }

  void StartWorkers(CefRefPtr<CefBrowser> browser) {
    if (workers_started_) {
      return;
    }
    workers_started_ = true;
    CefRefPtr<CefBrowserHost> host = browser->GetHost();
    registration_ = host->AddDevToolsMessageObserver(this);
    CefRefPtr<PopupMedia> media(this);
    media->Send(browser, "Target.setAutoAttach", kAutoAttachFrames, "",
                nullptr);
    media->Send(browser, "Target.getTargetInfo", "", "",
                [media, browser](NSDictionary* result) {
                  NSString* page = result[@"targetInfo"][@"targetId"];
                  if (page) {
                    media->FollowWorkers(browser, page.UTF8String);
                  }
                });
  }

  static void Stop(CefRefPtr<CefBrowser> browser) {
    if (CefRefPtr<PopupMedia> media = For(browser)) {
      media->registration_ = nullptr;
      media->then_.clear();
      All().erase(browser->GetIdentifier());
    }
  }

  static CefRefPtr<PopupMedia> For(CefRefPtr<CefBrowser> browser) {
    auto media = All().find(browser->GetIdentifier());
    return media == All().end() ? nullptr : media->second;
  }

  CodecDelivery& codec() { return codec_; }

  bool OnDevToolsMessage(CefRefPtr<CefBrowser> browser,
                         const void* message,
                         size_t message_size) override {
    static const char kSession[] = "\"sessionId\"";
    if (then_.empty() &&
        !memmem(message, message_size, kSession, strlen(kSession))) {
      return false;
    }
    NSData* data = [NSData dataWithBytesNoCopy:const_cast<void*>(message)
                                        length:message_size
                                  freeWhenDone:NO];
    NSDictionary* object = [NSJSONSerialization JSONObjectWithData:data
                                                           options:0
                                                             error:nil];
    if (![object isKindOfClass:NSDictionary.class]) {
      return false;
    }
    if (NSNumber* number = object[@"id"]) {
      auto then = then_.find(number.intValue);
      if (then == then_.end()) {
        return false;
      }
      Then done = std::move(then->second);
      then_.erase(then);
      NSDictionary* result = object[@"result"];
      done([result isKindOfClass:NSDictionary.class] ? result : nil);
      return true;
    }
    if ([object[@"method"] isEqualToString:@"Target.attachedToTarget"]) {
      Attached(browser, object[@"params"], object[@"sessionId"]);
      return true;
    }
    return false;
  }

  void OnDevToolsEvent(CefRefPtr<CefBrowser> browser,
                       const CefString& method,
                       const void* params,
                       size_t params_size) override {
    if (method != "Target.attachedToTarget") {
      return;
    }
    NSData* data = [NSData dataWithBytesNoCopy:const_cast<void*>(params)
                                        length:params_size
                                  freeWhenDone:NO];
    Attached(browser,
             [NSJSONSerialization JSONObjectWithData:data options:0 error:nil],
             nil);
  }

 private:
  static std::map<int, CefRefPtr<PopupMedia>>& All() {
    static std::map<int, CefRefPtr<PopupMedia>> all;
    return all;
  }

  void FollowWorkers(CefRefPtr<CefBrowser> browser, const std::string& target) {
    own_attaches_[target]++;
    CefRefPtr<PopupMedia> media(this);
    Send(browser, "Target.attachToTarget",
         "{\"targetId\":\"" + target + "\",\"flatten\":true}", "",
         [media, browser](NSDictionary* result) {
           if (NSString* session = result[@"sessionId"]) {
             media->Send(browser, "Target.setAutoAttach", kAutoAttachWorkers,
                         session.UTF8String, nullptr);
           }
         });
  }

  void Attached(CefRefPtr<CefBrowser> browser,
                NSDictionary* params,
                NSString* from) {
    if (![params isKindOfClass:NSDictionary.class] || !params[@"sessionId"]) {
      return;
    }
    NSDictionary* info = params[@"targetInfo"];
    std::string session = [params[@"sessionId"] UTF8String];
    std::string parent = from ? from.UTF8String : "";
    std::string target = [info[@"targetId"] UTF8String] ?: "";
    auto own = own_attaches_.find(target);
    if (own != own_attaches_.end()) {
      if (--own->second == 0) {
        own_attaches_.erase(own);
      }
      return;
    }
    if ([info[@"type"] isEqualToString:@"page"]) {
      return;
    }
    if ([info[@"type"] isEqualToString:@"iframe"]) {
      static const std::string script = [] {
        NSData* json = [NSJSONSerialization dataWithJSONObject:@{
          @"source" : @(MediaShim().c_str()),
          @"runImmediately" : @YES
        }
                                                       options:0
                                                         error:nil];
        return std::string(static_cast<const char*>(json.bytes), json.length);
      }();
      Send(browser, "Page.enable", "", session, nullptr);
      Send(browser, "Page.addScriptToEvaluateOnNewDocument", script, session,
           nullptr);
      Send(browser, "Target.setAutoAttach", kAutoAttachFrames, session,
           nullptr);
      FollowWorkers(browser, target);
      return;
    }
    bool shim = [info[@"type"] isEqualToString:@"worker"] &&
                ![info[@"title"] isEqualToString:@(kConverterWorker)];
    if (shim) {
      Send(browser, "Runtime.evaluate", WorkerShimParams(), session, nullptr);
      Send(browser, "Target.setAutoAttach", kAutoAttachWorkers, session,
           nullptr);
    }
    CefRefPtr<PopupMedia> media(this);
    auto resumed = std::make_shared<bool>(false);
    Send(
        browser, "Runtime.runIfWaitingForDebugger", "", session,
        [media, browser, session, parent, shim, resumed](NSDictionary* result) {
          *resumed = result != nil;
          if (!shim) {
            media->Send(browser, "Target.detachFromTarget",
                        "{\"sessionId\":\"" + session + "\"}", parent, nullptr);
          }
        });
    dispatch_after(
        dispatch_time(DISPATCH_TIME_NOW, kWorkerResumeSeconds * NSEC_PER_SEC),
        dispatch_get_main_queue(), ^{
          if (!*resumed) {
            media->Send(browser, "Target.detachFromTarget",
                        "{\"sessionId\":\"" + session + "\"}", parent, nullptr);
          }
        });
  }

  void Send(CefRefPtr<CefBrowser> browser,
            const std::string& method,
            const std::string& params,
            const std::string& session,
            Then then) {
    int id = next_id_++;
    std::string message =
        "{\"id\":" + std::to_string(id) + ",\"method\":\"" + method + "\"";
    if (!session.empty()) {
      message += ",\"sessionId\":\"" + session + "\"";
    }
    if (!params.empty()) {
      message += ",\"params\":" + params;
    }
    message += "}";
    if (then) {
      then_[id] = std::move(then);
    }
    dispatch_async(dispatch_get_main_queue(), ^{
      browser->GetHost()->SendDevToolsMessage(message.data(), message.size());
    });
  }

  CefRefPtr<CefRegistration> registration_;
  CodecDelivery codec_;
  std::map<int, Then> then_;
  std::map<std::string, int> own_attaches_;
  bool workers_started_ = false;
  int next_id_ = 1500000000;

  IMPLEMENT_REFCOUNTING(PopupMedia);
};

class AuxiliaryClient : public BaseClient,
                        public CefLifeSpanHandler,
                        public CefDisplayHandler,
                        public CefLoadHandler,
                        public CefRequestHandler {
 public:
  static CefRefPtr<AuxiliaryClient> Get() {
    static CefRefPtr<AuxiliaryClient> instance(new AuxiliaryClient(false));
    return instance;
  }

  static CefRefPtr<AuxiliaryClient> Popups() {
    static CefRefPtr<AuxiliaryClient> instance(new AuxiliaryClient(true));
    return instance;
  }

  CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
  CefRefPtr<CefDisplayHandler> GetDisplayHandler() override {
    return popups_ ? this : nullptr;
  }
  CefRefPtr<CefLoadHandler> GetLoadHandler() override {
    return popups_ ? this : nullptr;
  }
  CefRefPtr<CefRequestHandler> GetRequestHandler() override { return this; }

  bool GetAuthCredentials(CefRefPtr<CefBrowser> browser,
                          const CefString& origin_url,
                          bool isProxy,
                          const CefString& host,
                          int port,
                          const CefString& realm,
                          const CefString& scheme,
                          CefRefPtr<CefAuthCallback> callback) override {
    NSString* name = ToNS(host);
    NSString* area = ToNS(realm);
    dispatch_async(dispatch_get_main_queue(), ^{
      if (!g_credentials_handler) {
        callback->Cancel();
        return;
      }
      NSView* view = (__bridge NSView*)browser->GetHost()->GetWindowHandle();
      g_credentials_handler(name, area, isProxy, view.window,
                            ^(NSString* user, NSString* password) {
                              if (user) {
                                callback->Continue(user.UTF8String,
                                                   password.UTF8String ?: "");
                              } else {
                                callback->Cancel();
                              }
                            });
    });
    return true;
  }

  bool OnBeforePopup(CefRefPtr<CefBrowser> browser,
                     CefRefPtr<CefFrame> frame,
                     int popup_id,
                     const CefString& target_url,
                     const CefString& target_frame_name,
                     WindowOpenDisposition target_disposition,
                     bool user_gesture,
                     const CefPopupFeatures& popupFeatures,
                     CefWindowInfo& windowInfo,
                     CefRefPtr<CefClient>& client,
                     CefBrowserSettings& settings,
                     CefRefPtr<CefDictionaryValue>& extra_info,
                     bool* no_javascript_access) override {
    windowInfo.runtime_style = CEF_RUNTIME_STYLE_ALLOY;
    extra_info = BrowserExtraInfo(target_url.ToString());
    ReleasePopupWait(browser);
    return false;
  }

  void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
    g_browser_count++;
    g_auxiliary.push_back(browser);
  }

  void OnBeforeClose(CefRefPtr<CefBrowser> browser) override {
    PopupMedia::Stop(browser);
    std::erase_if(g_auxiliary, [&](const CefRefPtr<CefBrowser>& b) {
      return b->IsSame(browser);
    });
    BrowserGone();
  }

  bool OnConsoleMessage(CefRefPtr<CefBrowser> browser,
                        cef_log_severity_t level,
                        const CefString& message,
                        const CefString& source,
                        int line) override {
    std::string text = message.ToString();
    bool workers = text == kMediaWorkersRequest;
    bool request = text == kCodecRequest;
    if (!workers && !request && text.rfind(kCodecFramePrefix, 0) != 0) {
      return false;
    }
    if (!g_convert_video || MediaShim().empty()) {
      return true;
    }
    if (CefRefPtr<PopupMedia> media = PopupMedia::Ensure(browser)) {
      if (workers) {
        media->StartWorkers(browser);
      } else if (request) {
        media->codec().Requested(browser);
      } else {
        media->codec().Answered(browser,
                                text.substr(strlen(kCodecFramePrefix)));
      }
    }
    return true;
  }

  void OnLoadStart(CefRefPtr<CefBrowser> browser,
                   CefRefPtr<CefFrame> frame,
                   TransitionType transition_type) override {
    if (!frame->IsMain() || !PopupMedia::For(browser)) {
      return;
    }
    PopupMedia::For(browser)->codec().Reset();
  }

 private:
  explicit AuxiliaryClient(bool popups) : popups_(popups) {}

  bool popups_;

  IMPLEMENT_REFCOUNTING(AuxiliaryClient);
};

class ExtensionsClient : public BaseClient, public CefLifeSpanHandler {
 public:
  static CefRefPtr<ExtensionsClient> Get() {
    static CefRefPtr<ExtensionsClient> instance(new ExtensionsClient);
    return instance;
  }

  static void Show(const std::string& path, const std::string& url) {
    for (const CefRefPtr<CefBrowser>& browser : g_auxiliary) {
      if (Path(browser) != path ||
          browser->GetHost()->GetRuntimeStyle() != CEF_RUNTIME_STYLE_CHROME) {
        continue;
      }
      if (!url.empty()) {
        if (auto main = browser->GetMainFrame()) {
          main->LoadURL(url);
        }
      }
      NSView* view = (__bridge NSView*)browser->GetHost()->GetWindowHandle();
      [view.window makeKeyAndOrderFront:nil];
      return;
    }
    CefWindowInfo info;
    info.runtime_style = CEF_RUNTIME_STYLE_CHROME;
    CefBrowserSettings settings;
    CefBrowserHost::CreateBrowser(info, Get(),
                                  url.empty() ? "chrome://extensions/" : url,
                                  settings, nullptr, ContextForPath(path));
  }

  CefRefPtr<CefKeyboardHandler> GetKeyboardHandler() override {
    return nullptr;
  }
  CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }

  void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
    g_browser_count++;
    g_auxiliary.push_back(browser);
  }

  void OnBeforeClose(CefRefPtr<CefBrowser> browser) override {
    std::erase_if(g_auxiliary, [&](const CefRefPtr<CefBrowser>& b) {
      return b->IsSame(browser);
    });
    BrowserGone();
  }

 private:
  static std::string Path(CefRefPtr<CefBrowser> browser) {
    return ContextKey(browser);
  }

  IMPLEMENT_REFCOUNTING(ExtensionsClient);
};

double Number(CefRefPtr<CefValue> value) {
  if (!value) {
    return 0;
  }
  return value->GetType() == VTYPE_INT ? value->GetInt() : value->GetDouble();
}

void ShowDevTools(CefRefPtr<CefBrowser> browser, const CefPoint& at) {
  CefWindowInfo info;
  info.runtime_style = CEF_RUNTIME_STYLE_ALLOY;
  CefBrowserSettings settings;
  browser->GetHost()->ShowDevTools(info, AuxiliaryClient::Get(), settings, at);
}

class DevToolsClient : public BaseClient, public CefLifeSpanHandler {
 public:
  explicit DevToolsClient(MBWebView* view) : view_(view) {}

  CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }

  void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
    g_browser_count++;
    g_auxiliary.push_back(browser);
    ReportWindow(browser, 40);
  }

  void ReportWindow(CefRefPtr<CefBrowser> browser, int tries) {
    CefRefPtr<DevToolsClient> client(this);
    dispatch_after(
        dispatch_time(DISPATCH_TIME_NOW, 25 * NSEC_PER_MSEC),
        dispatch_get_main_queue(), ^{
          NSView* content =
              (__bridge NSView*)browser->GetHost()->GetWindowHandle();
          if (DebugEvents()) {
            NSLog(@"devtools window: view=%@ window=%@", content,
                  content.window);
          }
          if (content.window) {
            [client->view_ engineDevToolsOpened:content.window];
          } else if (tries > 0) {
            client->ReportWindow(browser, tries - 1);
          }
        });
  }

  void OnBeforeClose(CefRefPtr<CefBrowser> browser) override {
    std::erase_if(g_auxiliary, [&](const CefRefPtr<CefBrowser>& b) {
      return b->IsSame(browser);
    });
    [view_ engineDevToolsClosed];
    BrowserGone();
  }

 private:
  __weak MBWebView* view_;
  IMPLEMENT_REFCOUNTING(DevToolsClient);
};

class FaviconCallback : public CefDownloadImageCallback {
 public:
  FaviconCallback(MBWebView* view,
                  CefRefPtr<CefBrowser> browser,
                  std::vector<CefString> urls)
      : view_(view), browser_(browser), urls_(std::move(urls)) {}

  static void Start(MBWebView* view,
                    CefRefPtr<CefBrowser> browser,
                    const std::vector<CefString>& icon_urls) {
    std::vector<CefString> urls(icon_urls);
    std::stable_partition(urls.begin(), urls.end(), [](const CefString& url) {
      return url.ToString().find(".svg") == std::string::npos;
    });
    std::reverse(urls.begin(), urls.end());
    CefRefPtr<FaviconCallback>(new FaviconCallback(view, browser, urls))
        ->Next();
  }

  void OnDownloadImageFinished(const CefString& image_url,
                               int http_status_code,
                               CefRefPtr<CefImage> image) override {
    MBWebView* view = view_;
    if (!view || view.closing) {
      return;
    }
    int width = 0;
    int height = 0;
    CefRefPtr<CefBinaryValue> png =
        image && !image->IsEmpty() ? image->GetAsPNG(2.0f, true, width, height)
                                   : nullptr;
    if (!png || png->GetSize() == 0) {
      Next();
      return;
    }
    NSMutableData* data = [NSMutableData dataWithLength:png->GetSize()];
    png->GetData(data.mutableBytes, data.length, 0);
    [view.delegate webView:view didReceiveFavicon:data];
  }

 private:
  void Next() {
    if (urls_.empty()) {
      return;
    }
    CefString url = urls_.back();
    urls_.pop_back();
    browser_->GetHost()->DownloadImage(url, true, 32, false, this);
  }

  __weak MBWebView* view_;
  CefRefPtr<CefBrowser> browser_;
  std::vector<CefString> urls_;
  IMPLEMENT_REFCOUNTING(FaviconCallback);
};

class HistoryVisitor : public CefNavigationEntryVisitor {
 public:
  explicit HistoryVisitor(void (^visit)(NSString* url,
                                        NSString* title,
                                        bool current))
      : visit_(visit) {}

  bool Visit(CefRefPtr<CefNavigationEntry> entry,
             bool current,
             int index,
             int total) override {
    visit_(ToNS(entry->GetURL()), ToNS(entry->GetTitle()), current);
    return true;
  }

 private:
  void (^visit_)(NSString* url, NSString* title, bool current);
  IMPLEMENT_REFCOUNTING(HistoryVisitor);
};

class CopyImageCallback : public CefDownloadImageCallback {
 public:
  void OnDownloadImageFinished(const CefString& image_url,
                               int http_status_code,
                               CefRefPtr<CefImage> image) override {
    int width = 0;
    int height = 0;
    CefRefPtr<CefBinaryValue> png =
        image && !image->IsEmpty() ? image->GetAsPNG(1.0f, true, width, height)
                                   : nullptr;
    if (!png || png->GetSize() == 0) {
      NSBeep();
      return;
    }
    NSMutableData* data = [NSMutableData dataWithLength:png->GetSize()];
    png->GetData(data.mutableBytes, data.length, 0);
    NSData* tiff = [NSBitmapImageRep imageRepWithData:data].TIFFRepresentation;
    NSPasteboard* pasteboard = NSPasteboard.generalPasteboard;
    [pasteboard clearContents];
    [pasteboard declareTypes:@[ NSPasteboardTypePNG, NSPasteboardTypeTIFF ]
                       owner:nil];
    [pasteboard setData:data forType:NSPasteboardTypePNG];
    if (tiff) {
      [pasteboard setData:tiff forType:NSPasteboardTypeTIFF];
    }
  }

  IMPLEMENT_REFCOUNTING(CopyImageCallback);
};

NSString* Quoted(const CefString& text) {
  NSArray* words =
      [ToNS(text) componentsSeparatedByCharactersInSet:
                      NSCharacterSet.whitespaceAndNewlineCharacterSet];
  NSString* joined = [[words
      filteredArrayUsingPredicate:[NSPredicate
                                      predicateWithFormat:@"length > 0"]]
      componentsJoinedByString:@" "];
  if (joined.length > 30) {
    joined = [[joined substringToIndex:30] stringByAppendingString:@"…"];
  }
  return [NSString stringWithFormat:@"“%@”", joined];
}

void CopyString(const CefString& text) {
  [NSPasteboard.generalPasteboard clearContents];
  [NSPasteboard.generalPasteboard setString:ToNS(text)
                                    forType:NSPasteboardTypeString];
}

NSString* CleanLink(const CefString& link) {
  NSURLComponents* url = [NSURLComponents componentsWithString:ToNS(link)];
  NSString* scheme = url.scheme.lowercaseString;
  if (![scheme isEqualToString:@"http"] && ![scheme isEqualToString:@"https"])
    return nil;
  NSArray* query = [url.percentEncodedQuery componentsSeparatedByString:@"&"];
  if (!query.count) return nil;
  static NSSet* trackers = [NSSet setWithArray:@[
    @"fbclid", @"gclid", @"gbraid", @"wbraid", @"dclid", @"mc_cid", @"mc_eid",
    @"igshid", @"si", @"yclid", @"_hsenc", @"_hsmi", @"ref_src", @"ref_url",
    @"spm"
  ]];
  NSMutableArray* kept = [NSMutableArray array];
  for (NSString* pair in query) {
    NSString* name =
        [pair componentsSeparatedByString:@"="]
            .firstObject.stringByRemovingPercentEncoding.lowercaseString;
    if (![name hasPrefix:@"utm_"] && ![trackers containsObject:name])
      [kept addObject:pair];
  }
  if (kept.count == query.count) return nil;
  url.percentEncodedQuery =
      kept.count ? [kept componentsJoinedByString:@"&"] : nil;
  return url.string;
}

class WebClient : public BaseClient,
                  public CefLifeSpanHandler,
                  public CefFocusHandler,
                  public CefDisplayHandler,
                  public CefLoadHandler,
                  public CefRequestHandler,
                  public CefResourceRequestHandler,
                  public CefContextMenuHandler,
                  public CefDragHandler,
                  public CefFindHandler,
                  public CefJSDialogHandler,
                  public CefDevToolsMessageObserver {
 public:
  using RawReply = std::function<void(bool, const std::string&)>;

  explicit WebClient(MBWebView* view)
      : view_(view), created_(CFAbsoluteTimeGetCurrent()) {}

  CefRefPtr<CefLifeSpanHandler> GetLifeSpanHandler() override { return this; }
  CefRefPtr<CefFocusHandler> GetFocusHandler() override { return this; }
  CefRefPtr<CefDisplayHandler> GetDisplayHandler() override { return this; }
  CefRefPtr<CefLoadHandler> GetLoadHandler() override { return this; }
  CefRefPtr<CefRequestHandler> GetRequestHandler() override { return this; }
  CefRefPtr<CefContextMenuHandler> GetContextMenuHandler() override {
    return this;
  }
  CefRefPtr<CefDragHandler> GetDragHandler() override { return this; }
  CefRefPtr<CefFindHandler> GetFindHandler() override { return this; }
  CefRefPtr<CefJSDialogHandler> GetJSDialogHandler() override { return this; }

  bool OnSetFocus(CefRefPtr<CefBrowser> browser, FocusSource source) override {
    if (source == FOCUS_SOURCE_SYSTEM) {
      [view_ engineDidRequestFocus];
    }
    return false;
  }

  void OnGotFocus(CefRefPtr<CefBrowser> browser) override {
    [view_ engineDidRequestFocus];
  }

  bool OnBeforeUnloadDialog(CefRefPtr<CefBrowser> browser,
                            const CefString& message_text,
                            bool is_reload,
                            CefRefPtr<CefJSDialogCallback> callback) override {
    MBWebView* view = view_;
    if (!view) {
      return false;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
      [view engineAskToLeave:is_reload
                       reply:^(BOOL leave) {
                         callback->Continue(leave, CefString());
                       }];
    });
    return true;
  }

  void OnFindResult(CefRefPtr<CefBrowser> browser,
                    int identifier,
                    int count,
                    const CefRect& selectionRect,
                    int activeMatchOrdinal,
                    bool finalUpdate) override {
    MBWebView* view = view_;
    if ([view.delegate
            respondsToSelector:@selector(
                                   webView:didFindMatches:active:finished:)]) {
      [view.delegate webView:view
              didFindMatches:count
                      active:activeMatchOrdinal
                    finished:finalUpdate];
    }
  }

  bool OnDragEnter(CefRefPtr<CefBrowser> browser,
                   CefRefPtr<CefDragData> dragData,
                   DragOperationsMask mask) override {
    return g_reject_drops;
  }

  bool OnBeforePopup(CefRefPtr<CefBrowser> browser,
                     CefRefPtr<CefFrame> frame,
                     int popup_id,
                     const CefString& target_url,
                     const CefString& target_frame_name,
                     WindowOpenDisposition target_disposition,
                     bool user_gesture,
                     const CefPopupFeatures& popupFeatures,
                     CefWindowInfo& windowInfo,
                     CefRefPtr<CefClient>& client,
                     CefBrowserSettings& settings,
                     CefRefPtr<CefDictionaryValue>& extra_info,
                     bool* no_javascript_access) override {
    if (closed_ || !browser->IsValid()) {
      return true;
    }
    if (target_disposition == CEF_WOD_SAVE_TO_DISK ||
        target_disposition == CEF_WOD_OFF_THE_RECORD) {
      Open(browser, ToNS(target_url), target_disposition);
      return true;
    }
    if (target_disposition == CEF_WOD_NEW_PICTURE_IN_PICTURE) {
      windowInfo.runtime_style = CEF_RUNTIME_STYLE_ALLOY;
      extra_info = BrowserExtraInfo(target_url.ToString());
      ReleasePopupWait(browser);
      MBWebView* view = view_;
      if ([view.delegate
              respondsToSelector:@selector(
                                     webView:hostsPictureInPicture:size:)]) {
        MBWebView* pip = [[MBWebView alloc] initPopupWithTabID:0];
        CGFloat width = popupFeatures.width > 0 ? popupFeatures.width
                                                : windowInfo.bounds.width;
        CGFloat height = popupFeatures.height > 0 ? popupFeatures.height
                                                  : windowInfo.bounds.height;
        NSSize size = NSMakeSize(width, height);
        if ([view.delegate webView:view hostsPictureInPicture:pip size:size]) {
          NSSize frame = pip.bounds.size;
          windowInfo.SetAsChild((__bridge CefWindowHandle)pip,
                                CefRect(0, 0, frame.width, frame.height));
          client = [pip engineClient];
          std::erase_if(pending_popups_, [](const auto& entry) {
            return !entry.second || entry.second.browserIdentifier != 0;
          });
          pending_popups_[popup_id] = pip;
          return false;
        }
        [pip enginePopupAborted];
      }
      client = AuxiliaryClient::Popups();
      return false;
    }
    if (BlocksPopups(browser, user_gesture)) {
      return true;
    }
    windowInfo.runtime_style = CEF_RUNTIME_STYLE_ALLOY;
    extra_info = BrowserExtraInfo(target_url.ToString());
    ReleasePopupWait(browser);
    MBWebView* view = view_;
    bool tab = OpensElsewhere(target_disposition);
    SEL selector = tab ? @selector(webView:hostsTab:url:foreground:newWindow:)
                       : @selector(webView:hostsPopup:size:);
    if ([view.delegate respondsToSelector:selector]) {
      MBWebView* popup = [[MBWebView alloc] initPopupWithTabID:0];
      BOOL hosted;
      if (tab) {
        hosted = [view.delegate
               webView:view
              hostsTab:popup
                   url:ToNS(target_url)
            foreground:target_disposition != CEF_WOD_NEW_BACKGROUND_TAB
             newWindow:target_disposition == CEF_WOD_NEW_WINDOW];
      } else {
        NSSize size =
            NSMakeSize(popupFeatures.widthSet ? popupFeatures.width : 0,
                       popupFeatures.heightSet ? popupFeatures.height : 0);
        hosted = [view.delegate webView:view hostsPopup:popup size:size];
      }
      if (hosted) {
        NSSize frame = popup.bounds.size;
        windowInfo.SetAsChild((__bridge CefWindowHandle)popup,
                              CefRect(0, 0, frame.width, frame.height));
        client = [popup engineClient];
        std::erase_if(pending_popups_, [](const auto& entry) {
          return !entry.second || entry.second.browserIdentifier != 0;
        });
        pending_popups_[popup_id] = popup;
        return false;
      }
      [popup enginePopupAborted];
      if (tab) {
        return true;
      }
    }
    client = AuxiliaryClient::Popups();
    return false;
  }

  bool OnOpenURLFromTab(CefRefPtr<CefBrowser> browser,
                        CefRefPtr<CefFrame> frame,
                        const CefString& target_url,
                        WindowOpenDisposition target_disposition,
                        bool user_gesture) override {
    if (!user_gesture || !OpensElsewhere(target_disposition)) {
      return false;
    }
    NSString* url = ToNS(target_url);
    CefRefPtr<WebClient> client(this);
    dispatch_async(dispatch_get_main_queue(), ^{
      client->Open(browser, url, target_disposition);
    });
    return true;
  }

  static bool OpensElsewhere(WindowOpenDisposition disposition) {
    switch (disposition) {
      case CEF_WOD_NEW_FOREGROUND_TAB:
      case CEF_WOD_NEW_BACKGROUND_TAB:
      case CEF_WOD_NEW_WINDOW:
      case CEF_WOD_SINGLETON_TAB:
      case CEF_WOD_SWITCH_TO_TAB:
      case CEF_WOD_OFF_THE_RECORD:
      case CEF_WOD_SAVE_TO_DISK: return true;
      default: return false;
    }
  }

  void Open(CefRefPtr<CefBrowser> browser,
            NSString* url,
            WindowOpenDisposition disposition) {
    if (closed_) {
      return;
    }
    MBWebView* view = view_;
    if (disposition == CEF_WOD_SAVE_TO_DISK) {
      browser->GetHost()->StartDownload(url.UTF8String);
    } else if (disposition == CEF_WOD_OFF_THE_RECORD) {
      if ([view.delegate
              respondsToSelector:@selector(
                                     webView:requestsPrivateWindowWithURL:)]) {
        [view.delegate webView:view requestsPrivateWindowWithURL:url];
      }
    } else if (disposition == CEF_WOD_NEW_WINDOW &&
               [view.delegate
                   respondsToSelector:@selector(
                                          webView:requestsNewWindowWithURL:)]) {
      [view.delegate webView:view requestsNewWindowWithURL:url];
    } else {
      [view.delegate webView:view
          requestsNewTabWithURL:url
                     foreground:disposition != CEF_WOD_NEW_BACKGROUND_TAB];
    }
  }

  void OnBeforePopupAborted(CefRefPtr<CefBrowser> browser,
                            int popup_id) override {
    auto entry = pending_popups_.find(popup_id);
    if (entry == pending_popups_.end()) {
      return;
    }
    MBWebView* popup = entry->second;
    pending_popups_.erase(entry);
    [popup enginePopupAborted];
  }

  void EnsureDevTools(CefRefPtr<CefBrowser> browser) {
    if (!devtools_ && browser) {
      devtools_ = browser->GetHost()->AddDevToolsMessageObserver(this);
    }
  }

  void OnAfterCreated(CefRefPtr<CefBrowser> browser) override {
    media_shim_ = g_convert_video && !MediaShim().empty();
    [view_ engineDidCreateBrowser:browser];
  }

  bool DoClose(CefRefPtr<CefBrowser> browser) override {
    [view_ engineWillCloseBrowser];
    return true;
  }

  void OnBeforeClose(CefRefPtr<CefBrowser> browser) override {
    closed_ = true;
    DismissHangSheet();
    [view_ engineDidCloseBrowser];
    BrowserGone();
  }

  void OnAddressChange(CefRefPtr<CefBrowser> browser,
                       CefRefPtr<CefFrame> frame,
                       const CefString& url) override {
    if (frame->IsMain()) {
      MBWebView* view = view_;
      [view.delegate webView:view didChangeURL:ToNS(url)];
      [view engineSecurityMayHaveChanged];
    }
  }

  void OnTitleChange(CefRefPtr<CefBrowser> browser,
                     const CefString& title) override {
    MBWebView* view = view_;
    [view.delegate webView:view didChangeTitle:ToNS(title)];
  }

  void OnFaviconURLChange(CefRefPtr<CefBrowser> browser,
                          const std::vector<CefString>& icon_urls) override {
    std::vector<std::string> urls;
    for (const auto& url : icon_urls) {
      urls.push_back(url.ToString());
    }
    if (urls == favicon_urls_) {
      return;
    }
    favicon_urls_ = urls;
    FaviconCallback::Start(view_, browser, icon_urls);
  }

  void OnStatusMessage(CefRefPtr<CefBrowser> browser,
                       const CefString& value) override {
    MBWebView* view = view_;
    if ([view.delegate
            respondsToSelector:@selector(webView:didChangeStatus:)]) {
      [view.delegate webView:view didChangeStatus:ToNS(value)];
    }
  }

  void OnFullscreenModeChange(CefRefPtr<CefBrowser> browser,
                              bool fullscreen) override {
    MBWebView* view = view_;
    [view.delegate webView:view didChangeFullscreen:fullscreen];
  }

  bool OnConsoleMessage(CefRefPtr<CefBrowser> browser,
                        cef_log_severity_t level,
                        const CefString& message,
                        const CefString& source,
                        int line) override {
    std::string text = message.ToString();
    if (text.rfind(kCosmeticPrefix, 0) == 0) {
      CefRefPtr<CefFrame> main = browser->GetMainFrame();
      if (!main) {
        return true;
      }
      NSString* reply =
          g_page_reply ? g_page_reply(ToNS(main->GetURL()),
                                      @(text.c_str() + strlen(kCosmeticPrefix)))
                       : nil;
      if (reply.length > 0) {
        main->ExecuteJavaScript(reply.UTF8String, "", 0);
      }
      return true;
    }
    if (text == kMediaWorkersRequest) {
      if (media_shim_ && !following_workers_) {
        EnsureDevTools(browser);
        UpdateAutoAttach(browser);
        FollowWorkers(browser, "");
      }
      return true;
    }
    if (text == kCodecRequest) {
      if (media_shim_) {
        codec_.Requested(browser);
      }
      return true;
    }
    if (text.rfind(kCodecFramePrefix, 0) == 0) {
      if (media_shim_) {
        codec_.Answered(browser, text.substr(strlen(kCodecFramePrefix)));
      }
      return true;
    }
    if (text.rfind(kThemePrefix, 0) == 0) {
      [view_ engineSetThemeColor:@(text.c_str() + strlen(kThemePrefix))];
      return true;
    }
    if (text.rfind(kFormPrefix, 0) == 0) {
      ReceiveForm(browser, text.substr(strlen(kFormPrefix)));
      return true;
    }
    if (text.rfind(kPageReportPrefix, 0) == 0) {
      ReportPage(text.substr(sizeof(kPageReportPrefix) - 1));
      return true;
    }
    if (text.rfind(kPiPPrefix, 0) == 0) {
      std::string state = text.substr(sizeof(kPiPPrefix) - 1);
      bool active = !state.empty() && state[0] == '1';
      bool back = state == "0:back";
      [view_ engineSetVideoPiP:active backToTab:back];
      return true;
    }
    if (text.rfind(kMediaProbePrefix, 0) != 0) {
      CountConsoleMessage(level);
      NSInteger severity = level >= LOGSEVERITY_ERROR     ? 3
                           : level == LOGSEVERITY_WARNING ? 2
                           : level == LOGSEVERITY_INFO    ? 1
                                                          : 0;
      MBWebView* view = view_;
      [view.delegate webView:view
          didLogConsoleMessage:@(text.c_str())
                         level:severity
                        source:ToNS(source)
                          line:line];
      return false;
    }
    [view_ engineSetMediaPlaying:text.back() == '1'];
    return true;
  }

  void ReceiveForm(CefRefPtr<CefBrowser> browser,
                   const std::string& signed_text) {
    size_t colon = signed_text.find(':');
    if (colon == std::string::npos) {
      return;
    }
    std::string token = signed_text.substr(0, colon);
    CefRefPtr<CefFrame> frame;
    std::string frame_id;
    if (!form_token_.empty() && token == form_token_) {
      frame = browser->GetMainFrame();
    } else if (auto known = frame_tokens_.find(token);
               known != frame_tokens_.end()) {
      frame_id = known->second;
      frame = browser->GetFrameByIdentifier(frame_id);
    }
    if (!frame || !frame->IsValid()) {
      return;
    }
    MBWebView* view = view_;
    [view.delegate webView:view
        didReceiveFormMessage:@(signed_text.c_str() + colon + 1)
                          url:ToNS(frame->GetURL())
                        frame:@(frame_id.c_str())];
  }

  void InjectForms(CefRefPtr<CefFrame> frame, std::string& token) {
    token = NSUUID.UUID.UUIDString.UTF8String;
    std::string form = g_form_script;
    for (size_t at = form.find(kFormTokenPlaceholder); at != std::string::npos;
         at = form.find(kFormTokenPlaceholder, at)) {
      form.replace(at, strlen(kFormTokenPlaceholder), token);
    }
    frame->ExecuteJavaScript(form, "", 0);
  }

  void ReportPage(const std::string& report) {
    MBWebView* view = view_;
    size_t colon = report.find(':');
    if (colon == std::string::npos ||
        ![view.delegate
            respondsToSelector:@selector(webView:didReportScroll:editing:)]) {
      return;
    }
    double scroll = atof(report.substr(0, colon).c_str());
    [view.delegate webView:view
           didReportScroll:scroll
                   editing:report.substr(colon + 1) == "1"];
  }

  void CountConsoleMessage(cef_log_severity_t level) {
    if (level == LOGSEVERITY_ERROR || level == LOGSEVERITY_FATAL) {
      console_errors_++;
    } else if (level == LOGSEVERITY_WARNING) {
      console_warnings_++;
    } else {
      return;
    }
    ReportConsole();
  }

  void ReportConsole() {
    if (console_report_pending_) {
      return;
    }
    console_report_pending_ = true;
    CefRefPtr<WebClient> client(this);
    dispatch_async(dispatch_get_main_queue(), ^{
      client->console_report_pending_ = false;
      [client->view_ engineSetConsoleErrors:client->console_errors_
                                   warnings:client->console_warnings_];
    });
  }

  void OnMediaAccessChange(CefRefPtr<CefBrowser> browser,
                           bool has_video_access,
                           bool has_audio_access) override {
    [view_ engineSetCapturing:has_video_access || has_audio_access];
  }

  void OnLoadStart(CefRefPtr<CefBrowser> browser,
                   CefRefPtr<CefFrame> frame,
                   TransitionType transition_type) override {
    if (!frame->IsMain()) {
      std::string url = frame->GetURL().ToString();
      if (!g_form_script.empty() &&
          (url.rfind("https://", 0) == 0 || url.rfind("http://", 0) == 0)) {
        std::string token;
        InjectForms(frame, token);
        frame_tokens_[token] = frame->GetIdentifier().ToString();
      }
      return;
    }
    [view_ engineSetVideoPiP:NO backToTab:NO];
    frame_tokens_.clear();
    blocked_ = 0;
    [view_ engineSetBlockedCount:0];
    codec_.Reset();
    console_errors_ = 0;
    console_warnings_ = 0;
    ReportConsole();
    std::string url = frame->GetURL().ToString();
    if (reset_history_on_commit_ && !url.empty() && url != "about:blank") {
      reset_history_on_commit_ = false;
      Call(browser, "Page.resetNavigationHistory", nullptr);
    }
    if (DebugEvents()) {
      NSLog(@"load start %s after %.0f ms", url.c_str(),
            (CFAbsoluteTimeGetCurrent() - created_) * 1000);
    }
    if (!pending_doc_script_.empty() && pending_doc_url_ == url) {
      frame->ExecuteJavaScript(pending_doc_script_, "", 0);
      pending_doc_script_.clear();
      pending_doc_url_.clear();
    }
    bool web = url.rfind("https://", 0) == 0 || url.rfind("http://", 0) == 0;
    form_token_.clear();
    if (web && !g_form_script.empty()) {
      InjectForms(frame, form_token_);
    }
  }

  void OnLoadEnd(CefRefPtr<CefBrowser> browser,
                 CefRefPtr<CefFrame> frame,
                 int httpStatusCode) override {
    if (frame->IsMain()) {
      frame->ExecuteJavaScript(kThemeColorScript, "", 0);
      [view_
          engineDidFinishLoad:load_error_ != 0 ? load_error_ : httpStatusCode
                     duration:CFAbsoluteTimeGetCurrent() - navigation_started_];
      [view_ engineSecurityMayHaveChanged];
      if (DebugEvents()) {
        NSLog(@"load end %s (%d) after %.0f ms",
              frame->GetURL().ToString().c_str(), httpStatusCode,
              (CFAbsoluteTimeGetCurrent() - created_) * 1000);
      }
    }
  }

  void OnLoadError(CefRefPtr<CefBrowser> browser,
                   CefRefPtr<CefFrame> frame,
                   ErrorCode errorCode,
                   const CefString& errorText,
                   const CefString& failedUrl) override {
    if (frame->IsMain() && errorCode != ERR_ABORTED) {
      load_error_ = errorCode;
      if (IsCertError(errorCode) && cert_error_.url != failedUrl.ToString()) {
        cert_error_ = {failedUrl.ToString(), errorCode, nullptr};
      }
      [view_
          engineDidFinishLoad:errorCode
                     duration:CFAbsoluteTimeGetCurrent() - navigation_started_];
      [view_ engineSecurityMayHaveChanged];
    }
  }

  bool OnCertificateError(CefRefPtr<CefBrowser> browser,
                          cef_errorcode_t cert_error,
                          const CefString& request_url,
                          CefRefPtr<CefSSLInfo> ssl_info,
                          CefRefPtr<CefCallback> callback) override {
    cert_error_ = {request_url.ToString(), cert_error,
                   ssl_info ? ssl_info->GetX509Certificate() : nullptr};
    return false;
  }

  PageSecurity Security(CefRefPtr<CefBrowser> browser) {
    PageSecurity result;
    CefRefPtr<CefNavigationEntry> entry =
        browser->GetHost()->GetVisibleNavigationEntry();
    bool valid = entry && entry->IsValid();
    CefRefPtr<CefFrame> main = browser->GetMainFrame();
    if (!valid && !main) {
      return result;
    }
    std::string url =
        valid ? entry->GetURL().ToString() : main->GetURL().ToString();
    if (url.rfind("http://", 0) == 0) {
      result.level = MBConnectionSecurityInsecure;
      result.problem = @"Information you send or receive on this site, like "
                       @"passwords, can be seen by others on the network.";
      return result;
    }
    if (url.rfind("https://", 0) != 0) {
      return result;
    }
    CefRefPtr<CefSSLStatus> ssl = valid ? entry->GetSSLStatus() : nullptr;
    if (ssl) {
      result.certificate = ssl->GetX509Certificate();
    }
    uint32_t status = ssl ? ssl->GetCertStatus() : CERT_STATUS_NONE;
    bool failed = cert_error_.url == url;
    if (failed || (status & kCertErrors)) {
      result.level = MBConnectionSecurityBroken;
      if (!result.certificate && failed) {
        result.certificate = cert_error_.certificate;
      }
      result.problem = DescribeCertProblem(failed ? cert_error_.code : 0,
                                           status & kCertErrors);
      return result;
    }
    if (!ssl || !ssl->IsSecureConnection()) {
      return result;
    }
    int content = ssl->GetContentStatus();
    if (content & SSL_CONTENT_RAN_INSECURE_CONTENT) {
      result.level = MBConnectionSecurityMixed;
      result.problem = @"This page runs code loaded over an insecure "
                       @"connection, so others on the network could change it.";
    } else if (content & SSL_CONTENT_DISPLAYED_INSECURE_CONTENT) {
      result.level = MBConnectionSecurityMixed;
      result.problem = @"Parts of this page, like images, load over an "
                       @"insecure connection.";
    } else {
      result.level = MBConnectionSecuritySecure;
    }
    return result;
  }

  void OnLoadingProgressChange(CefRefPtr<CefBrowser> browser,
                               double progress) override {
    MBWebView* view = view_;
    if ([view.delegate
            respondsToSelector:@selector(webView:didChangeProgress:)]) {
      [view.delegate webView:view didChangeProgress:progress];
    }
  }

  void OnLoadingStateChange(CefRefPtr<CefBrowser> browser,
                            bool isLoading,
                            bool canGoBack,
                            bool canGoForward) override {
    MBWebView* view = view_;
    [view.delegate webView:view
          didChangeLoading:isLoading
                 canGoBack:reset_history_on_commit_ ? NO : canGoBack
              canGoForward:canGoForward];
    [view engineSecurityMayHaveChanged];
  }

  bool OnBeforeBrowse(CefRefPtr<CefBrowser> browser,
                      CefRefPtr<CefFrame> frame,
                      CefRefPtr<CefRequest> request,
                      bool user_gesture,
                      bool is_redirect) override {
    if (OpenExternally(browser, request->GetURL())) {
      return true;
    }
    if (frame->IsMain() && IsExtensionsPage(request->GetURL().ToString())) {
      static CFAbsoluteTime last_shown = 0;
      CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
      std::string current = frame->GetURL().ToString();
      bool fresh_tab = current.empty() || current == "about:blank";
      if ((user_gesture || is_redirect || fresh_tab) && now - last_shown > 2) {
        last_shown = now;
        MBWebView* view = view_;
        NSString* url = ToNS(request->GetURL());
        NSString* page = ToNS(frame->GetURL());
        dispatch_async(dispatch_get_main_queue(), ^{
          [view.delegate webView:view opensExtensionsPage:url fromPage:page];
        });
      }
      return true;
    }
    if (frame->IsMain()) {
      navigation_started_ = CFAbsoluteTimeGetCurrent();
      load_error_ = 0;
      cert_error_ = {};
      SyncMediaShim(browser);
      std::string url = request->GetURL().ToString();
      PrepareDocScript(browser, url);
    }
    return false;
  }

  void MarkSpareNavigation() { reset_history_on_commit_ = true; }

  void PrepareDocScript(CefRefPtr<CefBrowser> browser, const std::string& url) {
    pending_doc_url_.clear();
    pending_doc_script_.clear();
    CefURLParts parts;
    if (!CefParseURL(url, parts)) {
      return;
    }
    std::string scheme = CefString(&parts.scheme).ToString();
    if (scheme != "http" && scheme != "https" && scheme != "chrome-extension") {
      return;
    }
    NSString* script = DocumentScriptFor(url);
    std::string code = script.length > 0 ? script.UTF8String : "";
    std::string host = CefString(&parts.host).ToString();
    if (CefRefPtr<CefFrame> main = browser->GetMainFrame()) {
      CefRefPtr<CefProcessMessage> msg =
          CefProcessMessage::Create("mbga.docScript");
      CefRefPtr<CefListValue> args = msg->GetArgumentList();
      args->SetString(0, host);
      args->SetString(1, code);
      main->SendProcessMessage(PID_RENDERER, msg);
    }
    if (!code.empty()) {
      pending_doc_url_ = url;
      pending_doc_script_ = std::move(code);
    }
  }

  bool OpenExternally(CefRefPtr<CefBrowser> browser, const CefString& url) {
    NSURL* target = [NSURL URLWithString:ToNS(url)];
    NSString* scheme = target.scheme.lowercaseString;
    static NSSet<NSString*>* web = [NSSet setWithArray:@[
      @"http", @"https", @"file", @"about", @"data", @"blob", @"javascript",
      @"filesystem", @"ws", @"wss", @"chrome", @"chrome-extension", @"devtools",
      @"view-source"
    ]];
    if (!scheme || [web containsObject:scheme]) {
      return false;
    }
    NSURL* app =
        [NSWorkspace.sharedWorkspace URLForApplicationToOpenURL:target];
    if (!app) {
      return false;
    }
    NSString* name = [NSFileManager.defaultManager displayNameAtPath:app.path]
                         .stringByDeletingPathExtension;
    CefRefPtr<CefFrame> main = browser->GetMainFrame();
    if (!main) {
      return true;
    }
    MBPermissionPrompt* prompt = PermissionPrompt(
        main->GetURL(), [NSString stringWithFormat:@"open %@", name],
        ^(NSModalResponse response) {
          if (response == NSAlertFirstButtonReturn) {
            [NSWorkspace.sharedWorkspace openURL:target];
          }
        });
    AskPermission(browser, prompt);
    return true;
  }

  void OnDevToolsMethodResult(CefRefPtr<CefBrowser> browser,
                              int message_id,
                              bool success,
                              const void* result,
                              size_t result_size) override {
    auto raw = raw_replies_.find(message_id);
    if (raw != raw_replies_.end()) {
      RawReply done = std::move(raw->second);
      raw_replies_.erase(raw);
      done(success, std::string(static_cast<const char*>(result), result_size));
      return;
    }
    auto reply = replies_.find(message_id);
    if (reply != replies_.end()) {
      Reply done = std::move(reply->second);
      replies_.erase(reply);
      CefRefPtr<CefValue> value =
          success ? CefParseJSON(result, result_size, JSON_PARSER_RFC)
                  : nullptr;
      done(value && value->GetType() == VTYPE_DICTIONARY
               ? value->GetDictionary()
               : nullptr);
      return;
    }
  }

  bool OnDevToolsMessage(CefRefPtr<CefBrowser> browser,
                         const void* message,
                         size_t message_size) override {
    static const char kAttached[] = "Target.attachedToTarget";
    if (session_replies_.empty() && !following_frames_ && !following_workers_ &&
        shim_workers_.empty() &&
        !memmem(message, message_size, kAttached, strlen(kAttached))) {
      return false;
    }
    static const char kSession[] = "\"sessionId\"";
    if (session_replies_.empty() &&
        !memmem(message, message_size, kSession, strlen(kSession))) {
      return false;
    }
    NSData* data = [NSData dataWithBytesNoCopy:const_cast<void*>(message)
                                        length:message_size
                                  freeWhenDone:NO];
    NSDictionary* object = [NSJSONSerialization JSONObjectWithData:data
                                                           options:0
                                                             error:nil];
    if (![object isKindOfClass:NSDictionary.class]) {
      return false;
    }
    if (NSNumber* number = object[@"id"]) {
      auto reply = session_replies_.find(number.intValue);
      if (reply == session_replies_.end()) {
        return false;
      }
      RawReply done = std::move(reply->second);
      session_replies_.erase(reply);
      id payload = object[@"error"] ?: object[@"result"] ?: @{};
      NSData* json = [NSJSONSerialization dataWithJSONObject:payload
                                                     options:0
                                                       error:nil];
      done(object[@"error"] == nil,
           std::string(static_cast<const char*>(json.bytes), json.length));
      return true;
    }
    NSString* session = object[@"sessionId"];
    NSString* method = object[@"method"];
    if (session && method) {
      HandleEvent(browser, method, object[@"params"], session);
      return true;
    }
    return false;
  }

  void HandleEvent(CefRefPtr<CefBrowser> browser,
                   NSString* method,
                   NSDictionary* params,
                   NSString* from = nil) {
    if (![params isKindOfClass:NSDictionary.class]) {
      return;
    }
    if ([method isEqualToString:@"Target.attachedToTarget"]) {
      NSDictionary* info = params[@"targetInfo"];
      NSString* session = params[@"sessionId"];
      if (!session) {
        return;
      }
      auto ignore = [](bool, const std::string&) {};
      bool waiting = [params[@"waitingForDebugger"] boolValue];
      std::string target = [info[@"targetId"] UTF8String] ?: "";
      auto own = own_attaches_.find(target);
      if (own != own_attaches_.end()) {
        if (--own->second == 0) {
          own_attaches_.erase(own);
        }
        return;
      }
      if ([info[@"type"] isEqualToString:@"page"]) {
        if (waiting) {
          std::string child = session.UTF8String;
          std::string parent = from ? from.UTF8String : "";
          CefRefPtr<WebClient> client(this);
          SendInSession(
              browser, "Runtime.runIfWaitingForDebugger", "", child,
              [client, browser, child, parent](bool, const std::string&) {
                client->Detach(browser, child, parent);
              });
        }
        return;
      }
      if (![info[@"type"] isEqualToString:@"iframe"]) {
        bool shim = [info[@"type"] isEqualToString:@"worker"] && media_shim_ &&
                    ![info[@"title"] isEqualToString:@(kConverterWorker)];
        std::string child = session.UTF8String;
        std::string parent = from ? from.UTF8String : "";
        if (shim) {
          shim_workers_[child] = parent;
          SendInSession(browser, "Runtime.evaluate", WorkerShimParams(), child,
                        ignore);
          SendInSession(browser, "Target.setAutoAttach", kAutoAttachWorkers,
                        child, ignore);
        }
        CefRefPtr<WebClient> client(this);
        auto resumed = std::make_shared<bool>(false);
        SendInSession(browser, "Runtime.runIfWaitingForDebugger", "", child,
                      [client, browser, child, parent, shim, resumed](
                          bool ok, const std::string&) {
                        *resumed = ok;
                        if (!shim) {
                          client->Detach(browser, child, parent);
                        }
                      });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     kWorkerResumeSeconds * NSEC_PER_SEC),
                       dispatch_get_main_queue(), ^{
                         if (!*resumed) {
                           client->shim_workers_.erase(child);
                           client->Detach(browser, child, parent);
                         }
                       });
        return;
      }
      [view_ engineFrameAttached:info[@"targetId"] session:session];
      if (media_shim_ && !MediaShim().empty()) {
        AddMediaShim(browser, session.UTF8String);
        FollowWorkers(browser, target);
      }
      SendInSession(browser, "Target.setAutoAttach", kAutoAttachFrames,
                    session.UTF8String, ignore);
      if (waiting) {
        SendInSession(browser, "Runtime.runIfWaitingForDebugger", "",
                      session.UTF8String, ignore);
      }
    } else if ([method isEqualToString:@"Target.detachedFromTarget"]) {
      if (NSString* session = params[@"sessionId"]) {
        [view_ engineFrameDetached:session];
        std::erase(worker_sessions_, std::string(session.UTF8String));
        shim_workers_.erase(session.UTF8String);
      }
    } else if (recording_network_ && [method hasPrefix:@"Network."]) {
      [view_ engineNetworkEvent:method params:params];
    }
  }

  void FollowFrames(CefRefPtr<CefBrowser> browser) {
    if (following_frames_) {
      return;
    }
    EnsureDevTools(browser);
    following_frames_ = true;
    UpdateAutoAttach(browser);
  }

  void UpdateAutoAttach(CefRefPtr<CefBrowser> browser) {
    bool attach = following_frames_ || following_workers_;
    if (!attach && !auto_attached_) {
      return;
    }
    if (attach) {
      EnsureDevTools(browser);
    }
    auto_attached_ = attach;
    CallRaw(browser, "Target.setAutoAttach",
            attach ? kAutoAttachFrames
                   : "{\"autoAttach\":false,\"waitForDebuggerOnStart\":false}",
            [](bool, const std::string&) {});
  }

  void FollowWorkers(CefRefPtr<CefBrowser> browser, const std::string& target) {
    EnsureDevTools(browser);
    CefRefPtr<WebClient> client(this);
    if (target.empty()) {
      if (following_workers_) {
        return;
      }
      following_workers_ = true;
      SendInSession(browser, "Target.getTargetInfo", "", "",
                    [client, browser](bool ok, const std::string& json) {
                      NSDictionary* result = ok ? ParseObject(json) : nil;
                      NSString* page = result[@"targetInfo"][@"targetId"];
                      if (page && client->media_shim_) {
                        client->FollowWorkers(browser, page.UTF8String);
                      }
                    });
      return;
    }
    own_attaches_[target]++;
    std::string params = "{\"targetId\":\"" + target + "\",\"flatten\":true}";
    SendInSession(browser, "Target.attachToTarget", params, "",
                  [client, browser](bool ok, const std::string& json) {
                    NSString* session =
                        ok ? ParseObject(json)[@"sessionId"] : nil;
                    if (!session) {
                      return;
                    }
                    client->worker_sessions_.push_back(session.UTF8String);
                    client->SendInSession(
                        browser, "Target.setAutoAttach", kAutoAttachWorkers,
                        session.UTF8String, [](bool, const std::string&) {});
                  });
  }

  void UnfollowWorkers(CefRefPtr<CefBrowser> browser) {
    following_workers_ = false;
    for (const auto& [session, parent] : shim_workers_) {
      Detach(browser, session, parent);
    }
    shim_workers_.clear();
    for (const std::string& session : worker_sessions_) {
      SendInSession(browser, "Target.detachFromTarget",
                    "{\"sessionId\":\"" + session + "\"}", "",
                    [](bool, const std::string&) {});
    }
    worker_sessions_.clear();
  }

  void SyncMediaShim(CefRefPtr<CefBrowser> browser) {
    bool wanted = g_convert_video && !MediaShim().empty();
    if (wanted == media_shim_) {
      return;
    }
    media_shim_ = wanted;
    if (CefRefPtr<CefFrame> main = browser->GetMainFrame()) {
      CefRefPtr<CefProcessMessage> msg =
          CefProcessMessage::Create("mbga.mediaShim");
      CefRefPtr<CefListValue> args = msg->GetArgumentList();
      args->SetBool(0, wanted);
      args->SetString(1, wanted ? MediaShim() : "");
      main->SendProcessMessage(PID_RENDERER, msg);
    }
    if (!wanted) {
      UnfollowWorkers(browser);
      UpdateAutoAttach(browser);
    }
  }

  void AddMediaShim(CefRefPtr<CefBrowser> browser, const std::string& session) {
    static const std::string script = [] {
      NSData* json = [NSJSONSerialization dataWithJSONObject:@{
        @"source" : @(MediaShim().c_str()),
        @"runImmediately" : @YES
      }
                                                     options:0
                                                       error:nil];
      return std::string(static_cast<const char*>(json.bytes), json.length);
    }();
    auto ignore = [](bool, const std::string&) {};
    SendInSession(browser, "Page.enable", "", session, ignore);
    SendInSession(browser, "Page.addScriptToEvaluateOnNewDocument", script,
                  session, ignore);
  }

  void Detach(CefRefPtr<CefBrowser> browser,
              const std::string& session,
              const std::string& parent) {
    std::string params = "{\"sessionId\":\"" + session + "\"}";
    auto ignore = [](bool, const std::string&) {};
    SendInSession(browser, "Target.detachFromTarget", params, parent, ignore);
  }

  void SendInSession(CefRefPtr<CefBrowser> browser,
                     const std::string& method,
                     const std::string& params,
                     const std::string& session,
                     RawReply done) {
    EnsureDevTools(browser);
    int message_id = next_session_message_++;
    std::string message = "{\"id\":" + std::to_string(message_id) +
                          ",\"method\":\"" + method + "\"";
    if (!session.empty()) {
      message += ",\"sessionId\":\"" + session + "\"";
    }
    if (!params.empty()) {
      message += ",\"params\":" + params;
    }
    message += "}";
    session_replies_[message_id] = std::move(done);
    CefRefPtr<WebClient> client(this);
    dispatch_async(dispatch_get_main_queue(), ^{
      if (browser->GetHost()->SendDevToolsMessage(message.data(),
                                                  message.size())) {
        return;
      }
      auto reply = client->session_replies_.find(message_id);
      if (reply != client->session_replies_.end()) {
        RawReply failed = std::move(reply->second);
        client->session_replies_.erase(reply);
        failed(false, "{\"message\":\"the command could not be sent\"}");
      }
    });
  }

  void CallInSession(CefRefPtr<CefBrowser> browser,
                     const std::string& method,
                     const std::string& params,
                     const std::string& session,
                     RawReply done) {
    EnsureDevTools(browser);
    int message_id = next_session_message_++;
    NSMutableDictionary* message = [@{
      @"id" : @(message_id),
      @"method" : @(method.c_str()),
      @"sessionId" : @(session.c_str())
    } mutableCopy];
    if (!params.empty()) {
      NSData* data = [NSData dataWithBytes:params.data() length:params.size()];
      id object = [NSJSONSerialization JSONObjectWithData:data
                                                  options:0
                                                    error:nil];
      if (![object isKindOfClass:NSDictionary.class]) {
        done(false, "{\"message\":\"params must be a JSON object\"}");
        return;
      }
      message[@"params"] = object;
    }
    NSData* json = [NSJSONSerialization dataWithJSONObject:message
                                                   options:0
                                                     error:nil];
    session_replies_[message_id] = std::move(done);
    if (!browser->GetHost()->SendDevToolsMessage(json.bytes, json.length)) {
      RawReply failed = std::move(session_replies_[message_id]);
      session_replies_.erase(message_id);
      failed(false, "{\"message\":\"the command could not be sent\"}");
    }
  }

  void SetRecordingNetwork(bool recording) { recording_network_ = recording; }
  void SetForwardingEvents(bool forwarding) { forwarding_ = forwarding; }
  void SetPicksForInspector(bool picks) { inspector_picks_ = picks; }

  void OnDevToolsEvent(CefRefPtr<CefBrowser> browser,
                       const CefString& method,
                       const void* params,
                       size_t params_size) override {
    std::string name = method.ToString();
    if (forwarding_) {
      NSData* data = [NSData dataWithBytesNoCopy:const_cast<void*>(params)
                                          length:params_size
                                    freeWhenDone:NO];
      id object = [NSJSONSerialization JSONObjectWithData:data
                                                  options:0
                                                    error:nil];
      [view_
          engineDevToolsEvent:@(name.c_str())
                       params:[object isKindOfClass:NSDictionary.class] ? object
                                                                        : @{}];
    }
    if (name.rfind("Target.", 0) == 0 ||
        (recording_network_ && name.rfind("Network.", 0) == 0)) {
      NSData* data = [NSData dataWithBytesNoCopy:const_cast<void*>(params)
                                          length:params_size
                                    freeWhenDone:NO];
      HandleEvent(browser, @(name.c_str()),
                  [NSJSONSerialization JSONObjectWithData:data
                                                  options:0
                                                    error:nil]);
      return;
    }
    if (name == "Overlay.inspectNodeRequested" && picking_) {
      CefRefPtr<CefValue> value =
          CefParseJSON(params, params_size, JSON_PARSER_RFC);
      if (!value || value->GetType() != VTYPE_DICTIONARY) {
        return;
      }
      CefRefPtr<CefDictionaryValue> args = CefDictionaryValue::Create();
      args->SetInt(
          "backendNodeId",
          int(Number(value->GetDictionary()->GetValue("backendNodeId"))));
      SetPicking(browser, false);
      if (inspector_picks_) {
        [view_ engineDidPickNode:args->GetInt("backendNodeId")];
        return;
      }
      __weak MBWebView* weak_view = view_;
      Call(browser, "DOM.getBoxModel", args,
           [browser, weak_view](CefRefPtr<CefDictionaryValue> result) {
             CefPoint at;
             CefRefPtr<CefListValue> quad =
                 result && result->GetDictionary("model")
                     ? result->GetDictionary("model")->GetList("border")
                     : nullptr;
             if (quad && quad->GetSize() == 8) {
               double zoom = pow(1.2, browser->GetHost()->GetZoomLevel());
               auto corner = [&](size_t i) {
                 return Number(quad->GetValue(i));
               };
               at = CefPoint(int((corner(0) + corner(4)) / 2 * zoom),
                             int((corner(1) + corner(5)) / 2 * zoom));
             }
             [weak_view engineShowDevToolsAt:at];
           });
    } else if (name == "Overlay.inspectModeCanceled" && picking_) {
      SetPicking(browser, false);
    }
  }

  using Reply = std::function<void(CefRefPtr<CefDictionaryValue>)>;

  void Call(CefRefPtr<CefBrowser> browser,
            const std::string& method,
            CefRefPtr<CefDictionaryValue> params,
            Reply done = nullptr) {
    EnsureDevTools(browser);
    int id = browser->GetHost()->ExecuteDevToolsMethod(0, method, params);
    if (id == 0) {
      if (done) {
        done(nullptr);
      }
    } else if (done) {
      replies_[id] = std::move(done);
    }
  }

  void CallRaw(CefRefPtr<CefBrowser> browser,
               const std::string& method,
               const std::string& params,
               RawReply done) {
    EnsureDevTools(browser);
    CefRefPtr<CefDictionaryValue> args;
    if (!params.empty()) {
      CefRefPtr<CefValue> value = CefParseJSON(params, JSON_PARSER_RFC);
      if (!value || value->GetType() != VTYPE_DICTIONARY) {
        done(false, "{\"message\":\"params must be a JSON object\"}");
        return;
      }
      args = value->GetDictionary();
    }
    int id = browser->GetHost()->ExecuteDevToolsMethod(0, method, args);
    if (id == 0) {
      done(false, "{\"message\":\"the command could not be sent\"}");
    } else {
      raw_replies_[id] = std::move(done);
    }
  }

  void SetPicking(CefRefPtr<CefBrowser> browser, bool picking) {
    if (picking == picking_) {
      return;
    }
    picking_ = picking;
    if (picking) {
      Call(browser, "DOM.enable", nullptr);
      Call(browser, "Overlay.enable", nullptr);
    }
    CefRefPtr<CefDictionaryValue> args = CefDictionaryValue::Create();
    args->SetString("mode", picking ? "searchForNode" : "none");
    if (picking) {
      auto rgba = [](int r, int g, int b, double a) {
        CefRefPtr<CefDictionaryValue> c = CefDictionaryValue::Create();
        c->SetInt("r", r);
        c->SetInt("g", g);
        c->SetInt("b", b);
        c->SetDouble("a", a);
        return c;
      };
      CefRefPtr<CefDictionaryValue> highlight = CefDictionaryValue::Create();
      highlight->SetBool("showInfo", true);
      highlight->SetBool("showStyles", true);
      highlight->SetBool("showAccessibilityInfo", true);
      highlight->SetDictionary("contentColor", rgba(111, 168, 220, 0.66));
      highlight->SetDictionary("paddingColor", rgba(147, 196, 125, 0.55));
      highlight->SetDictionary("borderColor", rgba(255, 229, 153, 0.66));
      highlight->SetDictionary("marginColor", rgba(246, 178, 107, 0.66));
      args->SetDictionary("highlightConfig", highlight);
    }
    Call(browser, "Overlay.setInspectMode", args);
    if (!picking) {
      if (!forwarding_) {
        Call(browser, "Overlay.disable", nullptr);
        Call(browser, "DOM.disable", nullptr);
      }
      [view_ engineDidStopPicking];
    }
  }

  void SetNetworkOverrides(CefRefPtr<CefBrowser> browser,
                           bool cache_disabled,
                           double latency,
                           double throughput) {
    bool needed = cache_disabled || latency != 0 || throughput != 0 ||
                  recording_network_ || forwarding_;
    if (needed && !network_enabled_) {
      Call(browser, "Network.enable", nullptr);
    }
    CefRefPtr<CefDictionaryValue> cache = CefDictionaryValue::Create();
    cache->SetBool("cacheDisabled", cache_disabled);
    Call(browser, "Network.setCacheDisabled", cache);
    CefRefPtr<CefDictionaryValue> conditions = CefDictionaryValue::Create();
    conditions->SetBool("offline", throughput < 0);
    conditions->SetDouble("latency", std::max(latency, 0.0));
    conditions->SetDouble("downloadThroughput",
                          throughput > 0 ? throughput : -1);
    conditions->SetDouble("uploadThroughput", throughput > 0 ? throughput : -1);
    Call(browser, "Network.emulateNetworkConditions", conditions);
    if (!needed && network_enabled_) {
      Call(browser, "Network.disable", nullptr);
    }
    network_enabled_ = needed;
  }

  void CaptureFullPage(CefRefPtr<CefBrowser> browser,
                       void (^completion)(NSData*)) {
    CefRefPtr<WebClient> client(this);
    Call(browser, "Page.getLayoutMetrics", nullptr,
         [client, browser, completion](CefRefPtr<CefDictionaryValue> metrics) {
           CefRefPtr<CefDictionaryValue> size =
               metrics ? metrics->GetDictionary("cssContentSize") : nullptr;
           if (!size) {
             completion(nil);
             return;
           }
           CefRefPtr<CefDictionaryValue> clip = CefDictionaryValue::Create();
           clip->SetDouble("x", 0);
           clip->SetDouble("y", 0);
           clip->SetDouble("width", Number(size->GetValue("width")));
           clip->SetDouble("height",
                           std::min(Number(size->GetValue("height")), 16384.0));
           clip->SetDouble("scale", 1);
           CefRefPtr<CefDictionaryValue> args = CefDictionaryValue::Create();
           args->SetString("format", "png");
           args->SetBool("captureBeyondViewport", true);
           args->SetDictionary("clip", clip);
           client->Call(browser, "Page.captureScreenshot", args,
                        [completion](CefRefPtr<CefDictionaryValue> shot) {
                          CefRefPtr<CefBinaryValue> png =
                              shot ? CefBase64Decode(shot->GetString("data"))
                                   : nullptr;
                          if (!png || png->GetSize() == 0) {
                            completion(nil);
                            return;
                          }
                          NSMutableData* data =
                              [NSMutableData dataWithLength:png->GetSize()];
                          png->GetData(data.mutableBytes, data.length, 0);
                          completion(data);
                        });
         });
  }

  CefRefPtr<CefResourceRequestHandler> GetResourceRequestHandler(
      CefRefPtr<CefBrowser> browser,
      CefRefPtr<CefFrame> frame,
      CefRefPtr<CefRequest> request,
      bool is_navigation,
      bool is_download,
      const CefString& request_initiator,
      bool& disable_default_handling) override {
    if (closed_ || !browser || !browser->IsValid()) {
      return nullptr;
    }
    if (g_extension_bridge &&
        request->GetURL().ToString().rfind(kBridgeOrigin, 0) == 0) {
      return BridgeHandlerFor(ContextKey(browser), request, request_initiator);
    }
    if (CefRefPtr<CefResourceRequestHandler> worker =
            ConverterWorkerHandlerFor(request)) {
      return worker;
    }
    if (!g_request_filter_enabled || is_download) {
      return nullptr;
    }
    const char* kind = RequestKind(request->GetResourceType());
    CefRefPtr<CefFrame> main = browser->GetMainFrame();
    if (!kind || !main) {
      return nullptr;
    }
    if (g_use_fast_filter.load(std::memory_order_relaxed)) {
      std::string url = request->GetURL().ToString();
      std::string page = main->GetURL().ToString();
      std::string source = frame && frame->IsValid() && !frame->IsMain()
                               ? frame->GetURL().ToString()
                               : std::string();
      if (source.empty()) {
        source =
            request_initiator.empty() ? page : request_initiator.ToString();
      }
      std::string method = request->GetMethod().ToString();
      return mbga_core_should_block(
                 reinterpret_cast<const uint8_t*>(url.data()), url.size(),
                 reinterpret_cast<const uint8_t*>(source.data()), source.size(),
                 reinterpret_cast<const uint8_t*>(page.data()), page.size(),
                 reinterpret_cast<const uint8_t*>(kind), strlen(kind),
                 reinterpret_cast<const uint8_t*>(method.data()), method.size())
                 ? this
                 : nullptr;
    }
    if (!g_request_filter) {
      return nullptr;
    }
    NSString* page = ToNS(main->GetURL());
    NSString* source = frame && frame->IsValid() ? ToNS(frame->GetURL()) : nil;
    if (!source.length) {
      source = request_initiator.empty() ? page : ToNS(request_initiator);
    }
    return g_request_filter(ToNS(request->GetURL()), source, page, @(kind),
                            ToNS(request->GetMethod()))
               ? this
               : nullptr;
  }

  ReturnValue OnBeforeResourceLoad(CefRefPtr<CefBrowser> browser,
                                   CefRefPtr<CefFrame> frame,
                                   CefRefPtr<CefRequest> request,
                                   CefRefPtr<CefCallback> callback) override {
    if (closed_ || !browser || !browser->IsValid() ||
        !browser->GetMainFrame()) {
      return RV_CONTINUE;
    }
    blocked_++;
    if (!report_pending_.exchange(true)) {
      __weak MBWebView* view = view_;
      CefRefPtr<WebClient> client(this);
      dispatch_async(dispatch_get_main_queue(), ^{
        client->report_pending_ = false;
        [view engineSetBlockedCount:client->blocked_];
      });
    }
    return RV_CANCEL;
  }

  bool GetAuthCredentials(CefRefPtr<CefBrowser> browser,
                          const CefString& origin_url,
                          bool isProxy,
                          const CefString& host,
                          int port,
                          const CefString& realm,
                          const CefString& scheme,
                          CefRefPtr<CefAuthCallback> callback) override {
    __weak MBWebView* weak_view = view_;
    NSString* name = ToNS(host);
    NSString* area = ToNS(realm);
    dispatch_async(dispatch_get_main_queue(), ^{
      MBWebView* view = weak_view;
      void (^reply)(NSString*, NSString*) =
          ^(NSString* user, NSString* password) {
            if (user) {
              callback->Continue(user.UTF8String, password.UTF8String ?: "");
            } else {
              callback->Cancel();
            }
          };
      if ([view.delegate
              respondsToSelector:@selector(webView:requestsCredentialsForHost:
                                           realm:proxy:reply:)]) {
        [view.delegate webView:view
            requestsCredentialsForHost:name
                                 realm:area
                                 proxy:isProxy
                                 reply:reply];
      } else if (g_credentials_handler) {
        g_credentials_handler(name, area, isProxy, view.window, reply);
      } else {
        callback->Cancel();
      }
    });
    return true;
  }

  bool OnRenderProcessUnresponsive(
      CefRefPtr<CefBrowser> browser,
      CefRefPtr<CefUnresponsiveProcessCallback> callback) override {
    MBWebView* view = view_;
    NSWindow* window = view.window;
    if (!window.isVisible || window.isMiniaturized || window.attachedSheet ||
        view.isHiddenOrHasHiddenAncestor || NSIsEmptyRect(view.visibleRect) ||
        view.closing || MBEngine.isQuitting || hang_sheet_) {
      callback->Wait();
      return true;
    }
    NSAlert* alert = [[NSAlert alloc] init];
    alert.messageText = @"Page Unresponsive";
    alert.informativeText =
        @"You can wait for it to become responsive or reload the page.";
    [alert addButtonWithTitle:@"Wait"];
    [alert addButtonWithTitle:@"Reload"];
    hang_sheet_ = alert.window;
    hang_callback_ = callback;
    CefRefPtr<WebClient> client(this);
    __weak NSWindow* sheet = hang_sheet_;
    [alert beginSheetModalForWindow:window
                  completionHandler:^(NSModalResponse response) {
                    if (!client->hang_sheet_ || client->hang_sheet_ != sheet) {
                      return;
                    }
                    auto pending = client->hang_callback_;
                    client->hang_callback_ = nullptr;
                    client->hang_sheet_ = nil;
                    if (response == NSAlertFirstButtonReturn) {
                      pending->Wait();
                    } else if (response == NSAlertSecondButtonReturn) {
                      pending->Terminate();
                    }
                  }];
    return true;
  }

  void DismissHangSheet() {
    NSWindow* sheet = hang_sheet_;
    hang_sheet_ = nil;
    hang_callback_ = nullptr;
    [sheet.sheetParent endSheet:sheet returnCode:NSModalResponseAbort];
  }

  void OnRenderProcessResponsive(CefRefPtr<CefBrowser> browser) override {
    DismissHangSheet();
  }

  void OnRenderProcessTerminated(CefRefPtr<CefBrowser> browser,
                                 TerminationStatus status,
                                 int error_code,
                                 const CefString& error_string) override {
    DismissHangSheet();
    MBWebView* view = view_;
    os_log_error(OS_LOG_DEFAULT,
                 "Renderer terminated: tab=%{public}llu status=%{public}d "
                 "code=%{public}d error=%{private}@",
                 view.tabID, static_cast<int>(status), error_code,
                 ToNS(error_string));
    [view.delegate webViewRendererDidTerminate:view];
  }

  void OnBeforeContextMenu(CefRefPtr<CefBrowser> browser,
                           CefRefPtr<CefFrame> frame,
                           CefRefPtr<CefContextMenuParams> params,
                           CefRefPtr<CefMenuModel> model) override {
    int flags = params->GetTypeFlags();
    bool link = !params->GetLinkUrl().empty();
    bool image = params->GetMediaType() == CM_MEDIATYPE_IMAGE;
    bool media = params->GetMediaType() == CM_MEDIATYPE_VIDEO ||
                 params->GetMediaType() == CM_MEDIATYPE_AUDIO;
    bool selection = (flags & CM_TYPEFLAG_SELECTION) != 0;
    bool editable = (flags & CM_TYPEFLAG_EDITABLE) != 0;
    if ((link || image || media) && !selection && !editable) {
      model->Clear();
    }
    int at = 0;
    auto add = [&](int command, const char* title) {
      model->InsertItemAt(at++, command, title);
    };
    auto group = [&]() {
      if (at > 0) {
        model->InsertSeparatorAt(at++);
      }
    };
    if (link) {
      add(kOpenLinkInNewTab, "Open Link in New Tab");
      add(kOpenLinkInSplitView, "Open Link in Split View");
      add(kOpenLinkInNewWindow, "Open Link in New Window");
      add(kOpenLinkInPrivateWindow, "Open Link in Private Window");
      group();
      add(kSaveLink, "Save Link As…");
      add(kCopyLink, "Copy Link Address");
      if (CleanLink(params->GetLinkUrl()))
        add(kCopyCleanLink, "Copy Clean Link");
    }
    if (image) {
      group();
      add(kOpenImage, "Open Image in New Tab");
      add(kSaveImage, "Save Image As…");
      add(kCopyImage, "Copy Image");
      add(kCopyImageAddress, "Copy Image Address");
      model->SetEnabled(kCopyImage, params->HasImageContents());
    }
    if (media) {
      AddMediaItems(params, model, at);
    }
    if (at > 0 && model->GetCount() > (size_t)at) {
      model->InsertSeparatorAt(at);
    }
    if (selection && !editable) {
      AddSelectionItems(params, model);
    }
    int forward = model->GetIndexOf(MENU_ID_FORWARD);
    if (forward >= 0) {
      model->InsertItemAt(forward + 1, kReload, "Reload");
    }
    if (!link && !image && !media && !selection && !editable) {
      model->AddItem(kSavePage, "Save Page As…");
      if (model->GetIndexOf(MENU_ID_VIEW_SOURCE) < 0) {
        model->AddItem(MENU_ID_VIEW_SOURCE, "View Page Source");
      } else {
        model->SetLabel(MENU_ID_VIEW_SOURCE, "View Page Source");
      }
    }
    if ((flags & CM_TYPEFLAG_FRAME) && !params->GetFrameUrl().empty() &&
        params->GetFrameUrl() != params->GetPageUrl()) {
      if (model->GetCount()) model->AddSeparator();
      model->AddItem(kReloadFrame, "Reload Frame");
      model->AddItem(kOpenFrame, "Open Frame in New Tab");
      model->AddItem(kViewFrameSource, "View Frame Source");
    }
    if (editable) {
      model->AddSeparator();
      model->AddItem(kEmoji, "Emoji & Symbols");
    }
    if (model->GetCount() > 0) {
      model->AddSeparator();
    }
    AddExtensionItems(params, model);
    model->AddItem(kInspect, "Inspect");
  }

  void AddMediaItems(CefRefPtr<CefContextMenuParams> params,
                     CefRefPtr<CefMenuModel> model,
                     int& at) {
    bool video = params->GetMediaType() == CM_MEDIATYPE_VIDEO;
    int state = params->GetMediaStateFlags();
    bool streamed = params->GetSourceUrl().ToString().rfind("blob:", 0) == 0;
    if (at > 0) {
      model->InsertSeparatorAt(at++);
    }
    model->InsertCheckItemAt(at++, kLoopMedia, "Loop");
    model->SetChecked(kLoopMedia, (state & CM_MEDIAFLAG_LOOP) != 0);
    model->SetEnabled(kLoopMedia, (state & CM_MEDIAFLAG_CAN_LOOP) != 0);
    model->InsertCheckItemAt(at++, kShowMediaControls, "Show Controls");
    model->SetChecked(kShowMediaControls, (state & CM_MEDIAFLAG_CONTROLS) != 0);
    model->SetEnabled(kShowMediaControls,
                      (state & CM_MEDIAFLAG_CAN_TOGGLE_CONTROLS) != 0);
    if (video) {
      model->InsertCheckItemAt(at++, kPictureInPicture, "Picture in Picture");
      model->SetChecked(kPictureInPicture,
                        (state & CM_MEDIAFLAG_PICTURE_IN_PICTURE) != 0);
      model->SetEnabled(kPictureInPicture,
                        (state & CM_MEDIAFLAG_CAN_PICTURE_IN_PICTURE) != 0);
    }
    if (streamed || params->GetSourceUrl().empty()) {
      return;
    }
    if (at > 0) {
      model->InsertSeparatorAt(at++);
    }
    model->InsertItemAt(
        at++, kOpenMedia,
        video ? "Open Video in New Tab" : "Open Audio in New Tab");
    model->InsertItemAt(at++, kSaveMedia,
                        video ? "Save Video As…" : "Save Audio As…");
    model->SetEnabled(kSaveMedia, (state & CM_MEDIAFLAG_CAN_SAVE) != 0);
    model->InsertItemAt(at++, kCopyMediaAddress,
                        video ? "Copy Video Address" : "Copy Audio Address");
  }

  void AddSelectionItems(CefRefPtr<CefContextMenuParams> params,
                         CefRefPtr<CefMenuModel> model) {
    MBWebView* view = view_;
    NSString* quoted = Quoted(params->GetSelectionText());
    int copy = model->GetIndexOf(MENU_ID_COPY);
    int at = copy >= 0 ? copy + 1 : (int)model->GetCount();
    if ([view.delegate
            respondsToSelector:@selector(searchEngineNameForWebView:)]) {
      NSString* engine = [view.delegate searchEngineNameForWebView:view];
      NSString* title =
          engine.length
              ? [NSString stringWithFormat:@"Search %@ for %@", engine, quoted]
              : [NSString stringWithFormat:@"Search the Web for %@", quoted];
      model->InsertItemAt(at++, kSearchSelection, title.UTF8String);
    }
    model->InsertItemAt(
        at, kLookUpSelection,
        [NSString stringWithFormat:@"Look Up %@", quoted].UTF8String);
  }

  static void SaveAs(CefRefPtr<CefBrowser> browser, const CefString& url) {
    StartSaveAs(browser, url.ToString());
  }

  void TogglePictureInPicture(CefRefPtr<CefBrowser> browser,
                              CefRefPtr<CefFrame> frame,
                              CefRefPtr<CefContextMenuParams> params) {
    if (frame && !frame->IsMain()) {
      [view_ togglePictureInPicture:nil];
      return;
    }
    NSString* script = [NSString
        stringWithFormat:@"(() => { %@ if (!m) return %s; "
                         @"return document.pictureInPictureElement === m ? "
                         @"document.exitPictureInPicture() : "
                         @"m.requestPictureInPicture().catch(() => {}); })()",
                         MediaAtPoint(browser, params, "HTMLVideoElement"),
                         kTogglePiPScript];
    CefRefPtr<CefDictionaryValue> args = CefDictionaryValue::Create();
    args->SetString("expression", script.UTF8String);
    args->SetBool("userGesture", true);
    browser->GetHost()->ExecuteDevToolsMethod(0, "Runtime.evaluate", args);
  }

  static void ToggleMedia(CefRefPtr<CefBrowser> browser,
                          CefRefPtr<CefFrame> frame,
                          CefRefPtr<CefContextMenuParams> params,
                          const char* property) {
    CefRefPtr<CefFrame> target =
        frame && frame->IsValid() ? frame : browser->GetMainFrame();
    if (!target) {
      return;
    }
    NSString* script;
    if (target->IsMain()) {
      script = [NSString
          stringWithFormat:@"(() => { %@ if (m) m.%s = !m.%s; })()",
                           MediaAtPoint(browser, params, "HTMLMediaElement"),
                           property, property];
    } else {
      script = [NSString
          stringWithFormat:
              @"(() => { const m = document.querySelector('video,audio'); "
              @"if (m) m.%s = !m.%s; })()",
              property, property];
    }
    target->ExecuteJavaScript(script.UTF8String, "", 0);
  }

  void AddExtensionItems(CefRefPtr<CefContextMenuParams> params,
                         CefRefPtr<CefMenuModel> model) {
    MBWebView* view = view_;
    extension_items_.clear();
    menu_context_ = nil;
    if (![view.delegate
            respondsToSelector:@selector(webView:contextMenuItemsFor:)]) {
      return;
    }
    NSDictionary* context = MenuContext(params);
    NSArray<NSDictionary*>* items = [view.delegate webView:view
                                       contextMenuItemsFor:context];
    if (items.count == 0) {
      return;
    }
    menu_context_ = context;
    AddItems(items, model);
    model->AddSeparator();
  }

  void AddItems(NSArray<NSDictionary*>* items, CefRefPtr<CefMenuModel> model) {
    int group = 0;
    NSString* last_type = nil;
    for (NSDictionary* item in items) {
      NSString* type = item[@"type"] ?: @"normal";
      if ([type isEqualToString:@"separator"]) {
        model->AddSeparator();
        last_type = type;
        continue;
      }
      int command = kFirstExtensionItem + (int)extension_items_.size();
      extension_items_.push_back([item[@"id"] UTF8String] ?: "");
      std::string title = [item[@"title"] UTF8String] ?: "";
      NSArray* children = item[@"children"];
      if (children.count) {
        AddItems(children, model->AddSubMenu(command, title));
      } else if ([type isEqualToString:@"checkbox"]) {
        model->AddCheckItem(command, title);
        model->SetChecked(command, [item[@"checked"] boolValue]);
      } else if ([type isEqualToString:@"radio"]) {
        if (![last_type isEqualToString:@"radio"]) {
          group++;
        }
        model->AddRadioItem(command, title, group);
        model->SetChecked(command, [item[@"checked"] boolValue]);
      } else {
        model->AddItem(command, title);
      }
      if (item[@"enabled"] && ![item[@"enabled"] boolValue]) {
        model->SetEnabled(command, false);
      }
      last_type = type;
    }
  }

  bool OnContextMenuCommand(CefRefPtr<CefBrowser> browser,
                            CefRefPtr<CefFrame> frame,
                            CefRefPtr<CefContextMenuParams> params,
                            int command_id,
                            EventFlags event_flags) override {
    MBWebView* view = view_;
    switch (command_id) {
      case kOpenLinkInNewTab:
        Open(browser, ToNS(params->GetLinkUrl()), CEF_WOD_NEW_BACKGROUND_TAB);
        return true;
      case kOpenLinkInSplitView:
        if ([view.delegate
                respondsToSelector:@selector(
                                       webView:requestsSplitTabWithURL:)]) {
          [view.delegate webView:view
              requestsSplitTabWithURL:ToNS(params->GetLinkUrl())];
        } else {
          Open(browser, ToNS(params->GetLinkUrl()), CEF_WOD_NEW_FOREGROUND_TAB);
        }
        return true;
      case kOpenLinkInNewWindow:
        Open(browser, ToNS(params->GetLinkUrl()), CEF_WOD_NEW_WINDOW);
        return true;
      case kOpenLinkInPrivateWindow:
        Open(browser, ToNS(params->GetLinkUrl()), CEF_WOD_OFF_THE_RECORD);
        return true;
      case kReloadFrame:
        if (frame && frame->IsValid()) {
          frame->ExecuteJavaScript("location.reload()", params->GetFrameUrl(),
                                   0);
        }
        return true;
      case kOpenFrame:
        Open(browser, ToNS(params->GetFrameUrl()), CEF_WOD_NEW_BACKGROUND_TAB);
        return true;
      case kOpenImage:
      case kOpenMedia:
        Open(browser, ToNS(params->GetSourceUrl()), CEF_WOD_NEW_BACKGROUND_TAB);
        return true;
      case kSaveLink: SaveAs(browser, params->GetLinkUrl()); return true;
      case kSavePage: SaveAs(browser, params->GetPageUrl()); return true;
      case kSaveImage:
      case kSaveMedia: SaveAs(browser, params->GetSourceUrl()); return true;
      case kCopyLink: CopyString(params->GetLinkUrl()); return true;
      case kCopyCleanLink: {
        NSString* clean = CleanLink(params->GetLinkUrl());
        CopyString(clean ? CefString(clean.UTF8String) : params->GetLinkUrl());
        return true;
      }
      case kCopyImageAddress:
      case kCopyMediaAddress: CopyString(params->GetSourceUrl()); return true;
      case kCopyImage:
        browser->GetHost()->DownloadImage(params->GetSourceUrl(), false, 0,
                                          false, new CopyImageCallback());
        return true;
      case kLoopMedia:
      case kShowMediaControls:
        ToggleMedia(browser, frame, params,
                    command_id == kLoopMedia ? "loop" : "controls");
        return true;
      case kPictureInPicture:
        TogglePictureInPicture(browser, frame, params);
        return true;
      case kSearchSelection:
        if ([view.delegate
                respondsToSelector:@selector(webView:searchesFor:)]) {
          [view.delegate webView:view
                     searchesFor:ToNS(params->GetSelectionText())];
        }
        return true;
      case kLookUpSelection: {
        NSAttributedString* text = [[NSAttributedString alloc]
            initWithString:ToNS(params->GetSelectionText())];
        NSPoint point = NSMakePoint(params->GetXCoord(), params->GetYCoord());
        dispatch_async(dispatch_get_main_queue(), ^{
          [view showDefinitionForAttributedString:text atPoint:point];
        });
        return true;
      }
      case kReload: browser->Reload(); return true;
      case kEmoji: [NSApp orderFrontCharacterPalette:nil]; return true;
      case kViewFrameSource:
      case MENU_ID_VIEW_SOURCE:
        Open(browser,
             [@"view-source:"
                 stringByAppendingString:ToNS(command_id == kViewFrameSource
                                                  ? params->GetFrameUrl()
                                                  : params->GetPageUrl())],
             CEF_WOD_NEW_FOREGROUND_TAB);
        return true;
      case kInspect:
        if (inspector_picks_) {
          double zoom = pow(1.2, browser->GetHost()->GetZoomLevel());
          [view engineInspectAt:NSMakePoint(params->GetXCoord() / zoom,
                                            params->GetYCoord() / zoom)];
          return true;
        }
        [view engineShowDevToolsAt:CefPoint(params->GetXCoord(),
                                            params->GetYCoord())];
        return true;
      default: {
        size_t index = command_id - kFirstExtensionItem;
        if (command_id < kFirstExtensionItem ||
            index >= extension_items_.size() || !menu_context_) {
          return false;
        }
        [view.delegate webView:view
            choseContextMenuItem:@(extension_items_[index].c_str())
                         context:menu_context_];
        return true;
      }
    }
  }

 private:
  __weak MBWebView* view_;
  NSWindow* hang_sheet_ = nil;
  CefRefPtr<CefUnresponsiveProcessCallback> hang_callback_;
  std::vector<std::string> extension_items_;
  NSDictionary* menu_context_ = nil;
  CefRefPtr<CefRegistration> devtools_;
  std::atomic<bool> closed_{false};
  std::vector<std::string> favicon_urls_;
  std::map<int, __weak MBWebView*> pending_popups_;
  CFAbsoluteTime created_;
  std::atomic<NSUInteger> blocked_{0};
  std::atomic<bool> report_pending_{false};
  NSUInteger console_errors_ = 0;
  NSUInteger console_warnings_ = 0;
  bool console_report_pending_ = false;
  std::string form_token_;
  std::map<std::string, std::string> frame_tokens_;
  CFAbsoluteTime navigation_started_ = 0;
  int load_error_ = 0;
  struct CertError {
    std::string url;
    int code = 0;
    CefRefPtr<CefX509Certificate> certificate;
  };
  CertError cert_error_;
  std::map<int, Reply> replies_;
  std::map<int, RawReply> raw_replies_;
  bool picking_ = false;
  bool following_frames_ = false;
  bool recording_network_ = false;
  bool forwarding_ = false;
  bool inspector_picks_ = false;
  std::map<int, RawReply> session_replies_;
  int next_session_message_ = 1000000000;
  bool network_enabled_ = false;
  bool media_shim_ = false;
  bool auto_attached_ = false;
  bool following_workers_ = false;
  std::vector<std::string> worker_sessions_;
  std::map<std::string, std::string> shim_workers_;
  std::map<std::string, int> own_attaches_;
  std::string pending_doc_url_;
  std::string pending_doc_script_;
  bool reset_history_on_commit_ = false;
  CodecDelivery codec_;

  IMPLEMENT_REFCOUNTING(WebClient);
};

}

@implementation MBNavigationEntry
@end

@implementation MBPermissionPrompt {
  NSString* _message;
  void (^_done)(NSModalResponse);
  NSAlert* _alert;
  NSWindow* _window;
}

- (instancetype)initWithMessage:(NSString*)message
                           done:(void (^)(NSModalResponse response))done {
  if ((self = [super init])) {
    _message = [message copy];
    _done = [done copy];
  }
  return self;
}

- (void)showForView:(NSView*)view {
  if (_answered || _shown) {
    return;
  }
  _shown = YES;
  if (DebugEvents()) {
    NSLog(@"permission prompt: %@", _message);
  }
  _alert = [[NSAlert alloc] init];
  _alert.messageText = _message;
  [_alert addButtonWithTitle:@"Allow"];
  [_alert addButtonWithTitle:@"Block"];
  _window = view.window ?: NSApp.keyWindow;
  if (!_window) {
    [self answer:[_alert runModal]];
    return;
  }
  [_alert beginSheetModalForWindow:_window
                 completionHandler:^(NSModalResponse response) {
                   [self answer:response];
                 }];
}

- (void)dismiss {
  _done = nil;
  [self answer:NSModalResponseAbort];
}

- (void)answer:(NSModalResponse)response {
  if (_answered) {
    return;
  }
  _answered = YES;
  if (_alert && [_window.sheets containsObject:_alert.window]) {
    [_window endSheet:_alert.window returnCode:response];
  } else if (_alert && NSApp.modalWindow == _alert.window) {
    [NSApp abortModal];
  }
  _alert = nil;
  _window = nil;
  void (^done)(NSModalResponse) = _done;
  _done = nil;
  if (done) {
    done(response);
  }
}

@end

@interface MBApplication () <CefAppProtocol>
@end

@implementation MBApplication {
  BOOL _handlingSendEvent;
}

- (BOOL)isHandlingSendEvent {
  return _handlingSendEvent;
}

- (void)setHandlingSendEvent:(BOOL)handlingSendEvent {
  _handlingSendEvent = handlingSendEvent;
}

- (void)sendEvent:(NSEvent*)event {
  static const bool debug_events = getenv("MBGA_DEBUG_EVENTS") != nullptr;
  if (debug_events && (event.type == NSEventTypeKeyDown)) {
    NSLog(@"key %@ flags=%lx window=%@ firstResponder=%@", event.characters,
          (unsigned long)event.modifierFlags, event.window.title,
          NSStringFromClass([event.window.firstResponder class]));
  }
  NSEventModifierFlags modifiers =
      event.modifierFlags & NSEventModifierFlagDeviceIndependentFlagsMask;
  NSWindow* sheet_parent = NSApp.keyWindow.sheetParent;
  if (event.type == NSEventTypeKeyDown && event.keyCode == 12 &&
      (modifiers & (NSEventModifierFlagCommand | NSEventModifierFlagControl |
                    NSEventModifierFlagOption)) == NSEventModifierFlagCommand &&
      sheet_parent) {
    if (DebugEvents()) {
      NSLog(@"Cmd+Q over a sheet: closing it, then quitting");
    }
    [sheet_parent endSheet:NSApp.keyWindow returnCode:NSModalResponseAbort];
    dispatch_async(dispatch_get_main_queue(), ^{
      [NSApp terminate:nil];
    });
    return;
  }
  CefScopedSendingEvent sendingEventScoper;
  [super sendEvent:event];
}

@end

namespace {

std::string CookieKey(const CefCookie& cookie) {
  return CefString(&cookie.name).ToString() + '\n' +
         CefString(&cookie.domain).ToString() + '\n' +
         CefString(&cookie.path).ToString();
}

class CompletionCallback : public CefCompletionCallback {
 public:
  explicit CompletionCallback(std::function<void()> done)
      : done_(std::move(done)) {}
  void OnComplete() override { done_(); }

 private:
  std::function<void()> done_;
  IMPLEMENT_REFCOUNTING(CompletionCallback);
};

class SetCookieCallback : public CefSetCookieCallback {
 public:
  explicit SetCookieCallback(std::function<void(bool)> done)
      : done_(std::move(done)) {}
  void OnComplete(bool success) override { done_(success); }

 private:
  std::function<void(bool)> done_;
  IMPLEMENT_REFCOUNTING(SetCookieCallback);
};

class CookieKeys : public CefCookieVisitor {
 public:
  explicit CookieKeys(std::function<void(std::set<std::string>)> done)
      : done_(std::move(done)) {}
  ~CookieKeys() override {
    auto done = std::move(done_);
    auto keys = std::move(keys_);
    dispatch_async(dispatch_get_main_queue(), ^{
      done(keys);
    });
  }
  bool Visit(const CefCookie& cookie, int, int, bool&) override {
    keys_.insert(CookieKey(cookie));
    return true;
  }

 private:
  std::function<void(std::set<std::string>)> done_;
  std::set<std::string> keys_;
  IMPLEMENT_REFCOUNTING(CookieKeys);
};

}

@implementation MBDownload

- (instancetype)initWithItem:(CefRefPtr<CefDownloadItem>)item
                  identifier:(uint32_t)identifier
                       state:(MBDownloadState)state
                   ephemeral:(BOOL)ephemeral {
  if ((self = [super init])) {
    _ephemeral = ephemeral;
    _identifier = identifier;
    _url = ToNS(item->GetURL());
    _path = ToNS(item->GetFullPath());
    _received = item->GetReceivedBytes();
    _total = item->GetTotalBytes();
    _speed = item->GetCurrentSpeed();
    _state = state;
  }
  return self;
}

@end

@implementation MBCookie
@end

@implementation MBCertificate

- (instancetype)initWithCertificate:(CefRefPtr<CefX509Certificate>)certificate {
  if ((self = [super init])) {
    CefRefPtr<CefX509CertPrincipal> subject = certificate->GetSubject();
    CefRefPtr<CefX509CertPrincipal> issuer = certificate->GetIssuer();
    _subject = subject ? ToNS(subject->GetDisplayName()) : @"";
    std::vector<CefString> organizations;
    if (subject) {
      subject->GetOrganizationNames(organizations);
    }
    _organization = organizations.empty() ? @"" : ToNS(organizations.front());
    _issuer = issuer ? ToNS(issuer->GetDisplayName()) : @"";
    _validFrom = DateFrom(certificate->GetValidStart());
    _validUntil = DateFrom(certificate->GetValidExpiry());
    NSMutableArray<NSData*>* chain = [NSMutableArray array];
    AppendDER(chain, certificate->GetDEREncoded());
    CefX509Certificate::IssuerChainBinaryList issuers;
    certificate->GetDEREncodedIssuerChain(issuers);
    for (const CefRefPtr<CefBinaryValue>& der : issuers) {
      AppendDER(chain, der);
    }
    _chain = chain;
  }
  return self;
}

@end

@implementation MBEngine

+ (void)showExtensionsForProfilePath:(NSString*)profilePath url:(NSString*)url {
  ExtensionsClient::Show(profilePath.UTF8String, url.UTF8String);
}

+ (void)setExtensionBridge:(MBExtensionBridge)bridge
                pageScript:(nullable MBPageScript)script {
  g_extension_bridge = bridge;
  g_extension_script = script;
}

+ (void)prepareProfilePath:(NSString*)profilePath {
  ContextForPath(profilePath.UTF8String);
}

+ (void)forgetProfilePath:(NSString*)profilePath {
  g_contexts.erase(profilePath.UTF8String);
}

+ (BOOL)isExtensionsPage:(NSString*)url {
  return IsExtensionsPage(url.UTF8String);
}

+ (BOOL)isExtensionsWindow:(NSWindow*)window {
  for (const CefRefPtr<CefBrowser>& browser : g_auxiliary) {
    NSView* view = (__bridge NSView*)browser->GetHost()->GetWindowHandle();
    if (view.window == window &&
        browser->GetHost()->GetRuntimeStyle() == CEF_RUNTIME_STYLE_CHROME) {
      return YES;
    }
  }
  return NO;
}

+ (BOOL)performChromeCommand:(MBChromeCommand)command {
  NSWindow* key = NSApp.keyWindow;
  if (!key) {
    return NO;
  }
  for (const CefRefPtr<CefBrowser>& browser : g_auxiliary) {
    NSView* view = (__bridge NSView*)browser->GetHost()->GetWindowHandle();
    if (view.window != key ||
        browser->GetHost()->GetRuntimeStyle() != CEF_RUNTIME_STYLE_CHROME) {
      continue;
    }
    SEL dispatch = NSSelectorFromString(@"commandDispatch:");
    if (![key respondsToSelector:dispatch]) {
      return NO;
    }
    NSMenuItem* item = [[NSMenuItem alloc] init];
    item.tag = command;
    [NSApp sendAction:dispatch to:key from:item];
    return YES;
  }
  return NO;
}

+ (void)setRejectsDrops:(BOOL)reject {
  g_reject_drops = reject;
}

+ (void)importCookies:(NSArray<MBCookie*>*)cookies
      intoProfilePath:(NSString*)profilePath
           completion:(void (^)(NSInteger added,
                                NSInteger kept,
                                NSInteger refused))completion {
  auto list =
      std::make_shared<std::vector<std::pair<std::string, CefCookie>>>();
  for (MBCookie* c in cookies) {
    std::string domain = c.domain.UTF8String ?: "";
    bool wide = !domain.empty() && domain[0] == '.';
    std::string host = wide ? domain.substr(1) : domain;
    if (host.empty()) {
      continue;
    }
    std::string path = c.path.length ? c.path.UTF8String : "/";
    CefCookie cookie;
    CefString(&cookie.name) = std::string(c.name.UTF8String ?: "");
    CefString(&cookie.value) = std::string(c.value.UTF8String ?: "");
    if (wide) {
      CefString(&cookie.domain) = domain;
    }
    CefString(&cookie.path) = path;
    cookie.secure = c.secure;
    cookie.httponly = c.httpOnly;
    cookie.creation.val = c.created;
    cookie.last_access.val = c.lastUsed;
    cookie.has_expires = c.expires != 0;
    cookie.expires.val = c.expires;
    cookie.same_site =
        static_cast<cef_cookie_same_site_t>(std::clamp(c.sameSite + 1, 0, 3));
    cookie.priority =
        static_cast<cef_cookie_priority_t>(std::clamp(c.priority - 1, -1, 1));
    std::string url = (c.secure ? "https://" : "http://") + host + path;
    list->emplace_back(url, cookie);
  }
  CefRefPtr<CefRequestContext> context = ContextForPath(profilePath.UTF8String);
  auto finish = [completion](NSInteger added, NSInteger kept,
                             NSInteger refused) {
    dispatch_async(dispatch_get_main_queue(), ^{
      completion(added, kept, refused);
    });
  };
  context->GetCookieManager(new CompletionCallback([context, list, finish] {
    CefRefPtr<CefCookieManager> manager = context->GetCookieManager(nullptr);
    if (!manager) {
      finish(0, 0, list->size());
      return;
    }
    manager->VisitAllCookies(
        new CookieKeys([manager, list, finish](std::set<std::string> keys) {
          struct Tally {
            size_t pending = 0;
            NSInteger added = 0, kept = 0, refused = 0;
          };
          auto tally = std::make_shared<Tally>();
          std::vector<const std::pair<std::string, CefCookie>*> todo;
          for (const auto& item : *list) {
            CefCookie keyed = item.second;
            if (!CefString(&keyed.domain).length()) {
              std::string url = item.first;
              size_t start = url.find("://") + 3;
              CefString(&keyed.domain) =
                  url.substr(start, url.find('/', start) - start);
            }
            if (keys.count(CookieKey(keyed))) {
              tally->kept++;
            } else {
              todo.push_back(&item);
            }
          }
          tally->pending = todo.size();
          auto settled = [manager, tally, finish] {
            if (--tally->pending == 0) {
              manager->FlushStore(nullptr);
              finish(tally->added, tally->kept, tally->refused);
            }
          };
          if (todo.empty()) {
            finish(0, tally->kept, 0);
            return;
          }
          for (const auto* item : todo) {
            bool started = manager->SetCookie(
                item->first, item->second,
                new SetCookieCallback([tally, settled](bool success) {
                  if (success) {
                    tally->added++;
                  } else {
                    tally->refused++;
                  }
                  settled();
                }));
            if (!started) {
              tally->refused++;
              settled();
            }
          }
        }));
  }));
}

+ (void)setRequestFilter:(MBRequestFilter)filter
              pageScript:(MBPageScript)script
               pageReply:(MBPageReply)reply
             earlyScript:(MBEarlyScript)early {
  g_request_filter = filter;
  g_page_script = script;
  g_page_reply = reply;
  g_early_script = early;
}

+ (void)setRequestFilterEnabled:(BOOL)enabled {
  g_request_filter_enabled = enabled;
}

+ (void)setUsesFastRequestFilter:(BOOL)fast {
  g_use_fast_filter = fast;
}

+ (void)setFormScript:(NSString*)script {
  g_form_script = script.UTF8String;
}

+ (void)setConvertsVideo:(BOOL)converts {
  g_convert_video = converts;
}

+ (void)setLowPowerMode:(BOOL)lowPower {
  if (g_low_power_mode == static_cast<bool>(lowPower)) {
    return;
  }
  g_low_power_mode = lowPower;
  for (MBWebView* view in g_views) {
    [view engineSetLowPowerMode:lowPower];
  }
}

+ (BOOL)usesMockKeychain {
#if defined(MBGA_MOCK_KEYCHAIN)
  return YES;
#else
  return NO;
#endif
}

+ (BOOL)claimDevToolsPipe {
  if (fcntl(3, F_GETFD) != -1 || fcntl(4, F_GETFD) != -1) {
    return NO;
  }
  int to_browser[2], from_browser[2];
  if (pipe(to_browser) != 0) {
    return NO;
  }
  if (pipe(from_browser) != 0) {
    close(to_browser[0]);
    close(to_browser[1]);
    return NO;
  }
  g_pipe_write = fcntl(to_browser[1], F_DUPFD_CLOEXEC, 10);
  g_pipe_read = fcntl(from_browser[0], F_DUPFD_CLOEXEC, 10);
  int browser_read = fcntl(to_browser[0], F_DUPFD, 10);
  int browser_write = fcntl(from_browser[1], F_DUPFD, 10);
  for (int fd :
       {to_browser[0], to_browser[1], from_browser[0], from_browser[1]}) {
    close(fd);
  }
  bool claimed = g_pipe_write >= 0 && g_pipe_read >= 0 && browser_read >= 0 &&
                 browser_write >= 0 && dup2(browser_read, 3) == 3 &&
                 dup2(browser_write, 4) == 4;
  close(browser_read);
  close(browser_write);
  if (!claimed) {
    close(g_pipe_write);
    close(g_pipe_read);
    close(3);
    close(4);
    g_pipe_write = g_pipe_read = -1;
    return NO;
  }
  int fd = g_pipe_read;
  [NSThread detachNewThreadWithBlock:^{
    std::string buffer;
    char chunk[65536];
    ssize_t n;
    while ((n = read(fd, chunk, sizeof chunk)) > 0 ||
           (n < 0 && errno == EINTR)) {
      if (n < 0) {
        continue;
      }
      buffer.append(chunk, n);
      size_t start = 0, end;
      while ((end = buffer.find('\0', start)) != std::string::npos) {
        NSString* message =
            [[NSString alloc] initWithBytes:buffer.data() + start
                                     length:end - start
                                   encoding:NSUTF8StringEncoding];
        start = end + 1;
        dispatch_async(dispatch_get_main_queue(), ^{
          if (g_pipe_handler && message) {
            g_pipe_handler(message);
          }
        });
      }
      buffer.erase(0, start);
    }
  }];
  return YES;
}

+ (void)setDownloadHandler:(void (^)(MBDownload*))handler {
  g_download_handler = handler;
}

+ (void)cancelDownload:(uint32_t)identifier {
  auto it = g_downloads.find(identifier);
  if (it != g_downloads.end()) {
    it->second->Cancel();
  }
}

+ (void)pauseDownload:(uint32_t)identifier {
  auto it = g_downloads.find(identifier);
  if (it != g_downloads.end()) {
    it->second->Pause();
  }
}

+ (void)resumeDownload:(uint32_t)identifier {
  auto it = g_downloads.find(identifier);
  if (it != g_downloads.end()) {
    it->second->Resume();
  }
}

+ (void)setLoadsExtensionHelper:(BOOL)loads {
  g_extension_helper = loads;
}

+ (void)setBrowserDevToolsHandler:(void (^)(NSString*))handler {
  g_pipe_handler = handler;
}

+ (void)sendBrowserDevToolsMessage:(NSString*)json {
  if (g_pipe_write < 0) {
    return;
  }
  NSData* data = [json dataUsingEncoding:NSUTF8StringEncoding];
  NSMutableData* framed = [data mutableCopy];
  [framed appendBytes:"" length:1];
  const char* bytes = (const char*)framed.bytes;
  size_t left = framed.length;
  while (left > 0) {
    ssize_t n = write(g_pipe_write, bytes, left);
    if (n < 0 && errno == EINTR) {
      continue;
    }
    if (n <= 0) {
      return;
    }
    bytes += n;
    left -= n;
  }
}

+ (MBEngineStartResult)startWithArguments:(NSArray<NSString*>*)arguments
                            rootCachePath:(NSString*)rootCachePath
                      strictSiteIsolation:(BOOL)strictSiteIsolation
                          isolatedOrigins:(NSArray<NSString*>*)isolatedOrigins {
  g_strict_site_isolation = strictSiteIsolation;
  g_isolated_origins =
      [isolatedOrigins componentsJoinedByString:@","].UTF8String;
  g_library_loader = new CefScopedLibraryLoader();
  if (!g_library_loader->LoadInMain()) {
    return MBEngineStartResultFailed;
  }
  g_views = [NSMutableSet set];

  std::vector<std::string> storage;
  storage.reserve(arguments.count);
  for (NSString* arg in arguments) {
    storage.emplace_back(arg.UTF8String);
  }
  std::vector<char*> argv;
  argv.reserve(storage.size());
  for (std::string& arg : storage) {
    argv.push_back(arg.data());
  }
  CefMainArgs main_args(static_cast<int>(argv.size()),
                        argv.empty() ? nullptr : argv.data());
  CefSettings settings;
#if !defined(CEF_USE_SANDBOX)
  settings.no_sandbox = true;
#endif
  CefString(&settings.root_cache_path) = rootCachePath.UTF8String;
  CefString(&settings.log_file) =
      [rootCachePath stringByAppendingPathComponent:@"engine.log"].UTF8String;
  settings.log_severity = LOGSEVERITY_WARNING;
  settings.persist_session_cookies = true;
  settings.background_color = 0xFFFFFFFF;

  CefRefPtr<BrowserApp> app(new BrowserApp);
  if (CefInitialize(main_args, settings, app.get(), nullptr)) {
    return MBEngineStartResultStarted;
  }
  if (CefGetExitCode() == CEF_RESULT_CODE_NORMAL_EXIT_PROCESS_NOTIFIED) {
    return MBEngineStartResultHandedOff;
  }
  return MBEngineStartResultFailed;
}

+ (void)setRelaunchHandler:(void (^)(NSArray<NSString*>* urls))handler {
  g_relaunch_handler = [handler copy];
}

+ (void)runMessageLoop {
  CefRunMessageLoop();
}

+ (void)setCredentialsHandler:(MBCredentialsHandler)handler {
  g_credentials_handler = [handler copy];
}

+ (BOOL)isQuitting {
  return g_quitting || g_asking_to_quit;
}

+ (void)quitAskingPages {
  if ([self isQuitting]) {
    return;
  }
  NSArray<MBWebView*>* views = g_views.allObjects;
  if (views.count == 0) {
    [self closeAllAndQuit];
    return;
  }
  g_asking_to_quit = true;
  __block NSUInteger left = views.count;
  for (MBWebView* view in views) {
    [view closeAskingPage:^(BOOL closed) {
      if (!g_asking_to_quit) {
        return;
      }
      if (closed && --left > 0) {
        return;
      }
      g_asking_to_quit = false;
      if (closed) {
        [MBEngine closeAllAndQuit];
        return;
      }
      for (MBWebView* gone in views) {
        if (gone.closing) {
          [gone.delegate webViewDidClose:gone];
        }
      }
    }];
  }
}

+ (void)closeAllAndQuit {
  if (g_quitting) {
    return;
  }
  g_quitting = true;
  for (NSWindow* window in NSApp.windows) {
    if (window.attachedSheet) {
      [window endSheet:window.attachedSheet returnCode:NSModalResponseAbort];
    }
  }
  if (DebugEvents()) {
    NSLog(@"quitting: %d browsers, %lu tab views, %zu auxiliary",
          g_browser_count, (unsigned long)g_views.count, g_auxiliary.size());
    for (MBWebView* view in g_views) {
      NSLog(@"  tab %llu closing=%d", view.tabID, view.closing);
    }
  }
  for (MBWebView* view in g_views.allObjects) {
    [view close];
  }
  for (const CefRefPtr<CefBrowser>& browser :
       std::vector<CefRefPtr<CefBrowser>>(g_auxiliary)) {
    browser->GetHost()->CloseBrowser(true);
  }
  if (g_browser_count == 0) {
    CefQuitMessageLoop();
  }
}

+ (void)shutdown {
  g_contexts.clear();
  CefShutdown();
  delete g_library_loader;
  g_library_loader = nullptr;
}

@end

@implementation MBWebView {
  CefRefPtr<WebClient> _client;
  CefRefPtr<CefBrowser> _browser;
  NSString* _pendingURL;
  BOOL _pendingSpareNav;
  NSMutableSet<NSString*>* _preconnectedOrigins;
  BOOL _mediaPlaying;
  BOOL _capturing;
  BOOL _videoPiP;
  BOOL _documentPiP;
  CFAbsoluteTime _pipExitTime;
  CFAbsoluteTime _pipLeaveTime;
  CFAbsoluteTime _pipFocusTime;
  BOOL _frozen;
  NSMutableArray<MBPermissionPrompt*>* _prompts;
  NSMutableDictionary<NSString*, NSString*>* _mediaFeatures;
  NSMutableDictionary<NSString*, NSString*>* _frameSessions;
  BOOL _followsFrames;
  BOOL _forwardsDevToolsEvents;
  BOOL _picksForInspector;
  NSMutableArray<dispatch_block_t>* _pendingCommands;
  NSString* _mobileUserAgent;
  BOOL _scriptsDisabled;
  BOOL _cacheDisabled;
  double _latency;
  double _throughput;
  void (^_closeReply)(BOOL closed);
  BOOL _askingToLeave;
  NSString* _securityKey;
}

- (instancetype)initWithURL:(NSString*)url
                profilePath:(NSString*)profilePath
                      tabID:(uint64_t)tabID {
  self = [super initWithFrame:NSMakeRect(0, 0, 800, 600)];
  if (!self) {
    return nil;
  }
  _tabID = tabID;
  self.wantsLayer = YES;
  _client = new WebClient(self);
  [g_views addObject:self];
  g_browser_count++;

  CefWindowInfo info;
  info.SetAsChild((__bridge CefWindowHandle)self, CefRect(0, 0, 800, 600));
  info.runtime_style = CEF_RUNTIME_STYLE_ALLOY;
  CefBrowserSettings settings;
  settings.background_color = 0xFFFFFFFF;

  std::string start = url.UTF8String;
  CefRefPtr<CefDictionaryValue> extra_info = BrowserExtraInfo(start);
  if (!CefBrowserHost::CreateBrowser(info, _client, start, settings, extra_info,
                                     ContextForPath(profilePath.UTF8String))) {
    _closing = YES;
    [g_views removeObject:self];
    BrowserGone();
  }
  return self;
}

- (instancetype)initPopupWithTabID:(uint64_t)tabID {
  self = [super initWithFrame:NSMakeRect(0, 0, 800, 600)];
  if (!self) {
    return nil;
  }
  _tabID = tabID;
  _popup = YES;
  self.wantsLayer = YES;
  _client = new WebClient(self);
  [g_views addObject:self];
  g_browser_count++;
  return self;
}

- (CefRefPtr<CefClient>)engineClient {
  return _client;
}

- (void)enginePopupAborted {
  if (_browser || ![g_views containsObject:self]) {
    return;
  }
  _closing = YES;
  [g_views removeObject:self];
  BrowserGone();
  [self.delegate webViewDidClose:self];
}

- (BOOL)isFlipped {
  return YES;
}

- (void)engineAddPrompt:(MBPermissionPrompt*)prompt {
  if (_closing) {
    [prompt answer:NSModalResponseAbort];
    return;
  }
  if (!_prompts) {
    _prompts = [NSMutableArray array];
  }
  [_prompts addObject:prompt];
  if (!self.isHiddenOrHasHiddenAncestor) {
    [prompt showForView:self];
  }
}

- (void)viewDidUnhide {
  [super viewDidUnhide];
  [_prompts filterUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(
                                                  MBPermissionPrompt* prompt,
                                                  id bindings) {
              return !prompt.answered;
            }]];
  for (MBPermissionPrompt* prompt in [_prompts copy]) {
    [prompt showForView:self];
  }
}

- (void)didAddSubview:(NSView*)subview {
  [super didAddSubview:subview];
  subview.frame = self.bounds;
  subview.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
}

- (void)loadURL:(NSString*)url {
  if (_browser) {
    if (auto main = _browser->GetMainFrame()) {
      main->LoadURL(url.UTF8String);
    }
  } else {
    _pendingURL = [url copy];
  }
}

- (void)navigateFromSpareToURL:(NSString*)url {
  if (_client) {
    _client->MarkSpareNavigation();
  }
  if (_browser) {
    if (_client) {
      _client->PrepareDocScript(_browser, url.UTF8String);
    }
    if (auto main = _browser->GetMainFrame()) {
      main->LoadURL(url.UTF8String);
    }
  } else {
    _pendingURL = [url copy];
    _pendingSpareNav = YES;
  }
}

- (void)preconnectURL:(NSString*)url {
  if (!_browser || !url.length) {
    return;
  }
  CefURLParts parts;
  if (!CefParseURL(url.UTF8String, parts)) {
    return;
  }
  std::string scheme = CefString(&parts.scheme).ToString();
  std::string host = CefString(&parts.host).ToString();
  if ((scheme != "http" && scheme != "https") || host.empty()) {
    return;
  }
  std::string port = CefString(&parts.port).ToString();
  std::string origin = scheme + "://" + host + (port.empty() ? "" : ":" + port);
  NSString* key = @(origin.c_str());
  if (!_preconnectedOrigins) {
    _preconnectedOrigins = [NSMutableSet set];
  }
  if ([_preconnectedOrigins containsObject:key]) {
    return;
  }
  if (_preconnectedOrigins.count >= 16) {
    [_preconnectedOrigins removeAllObjects];
  }
  [_preconnectedOrigins addObject:key];
  NSData* json = [NSJSONSerialization dataWithJSONObject:@[ key ]
                                                 options:0
                                                   error:nil];
  if (!json) {
    return;
  }
  NSString* arr = [[NSString alloc] initWithData:json
                                        encoding:NSUTF8StringEncoding];
  NSString* js = [NSString
      stringWithFormat:
          @"(function(){var o=%@[0],p=document.head||document.documentElement;"
          @"if(!p)return;var l=document.createElement('link');"
          @"l.rel='preconnect';l.href=o;p.appendChild(l);})();",
          arr];
  if (auto main = _browser->GetMainFrame()) {
    main->ExecuteJavaScript(js.UTF8String, "", 0);
  }
}

- (void)goBack {
  if (_browser) {
    _browser->GoBack();
  }
}

- (void)goForward {
  if (_browser) {
    _browser->GoForward();
  }
}

- (void)reload {
  if (_browser) {
    _browser->Reload();
  }
}

- (void)stopLoading {
  if (_browser) {
    _browser->StopLoad();
  }
}

- (void)printPage {
  if (_browser) {
    _browser->GetHost()->Print();
  }
}

- (void)exitFullscreen {
  if (_browser) {
    _browser->GetHost()->ExitFullscreen(true);
  }
}

- (void)saveURLAs:(NSString*)url {
  if (_browser) {
    StartSaveAs(_browser, url.UTF8String);
  }
}

- (NSInteger)zoomPercentage {
  return _browser
             ? llround(pow(1.2, _browser->GetHost()->GetZoomLevel()) * 100.0)
             : 100;
}

- (void)zoomIn {
  if (_browser) {
    _browser->GetHost()->Zoom(CEF_ZOOM_COMMAND_IN);
  }
}

- (void)zoomOut {
  if (_browser) {
    _browser->GetHost()->Zoom(CEF_ZOOM_COMMAND_OUT);
  }
}

- (void)resetZoom {
  if (_browser) {
    _browser->GetHost()->Zoom(CEF_ZOOM_COMMAND_RESET);
  }
}

- (void)findText:(NSString*)text forward:(BOOL)forward next:(BOOL)next {
  if (_browser) {
    _browser->GetHost()->Find(text.UTF8String, forward, false, next);
  }
}

- (void)stopFinding:(BOOL)clearSelection {
  if (_browser) {
    _browser->GetHost()->StopFinding(clearSelection);
  }
}

- (void)showDevTools {
  [self engineShowDevToolsAt:CefPoint()];
}

- (void)closeDevTools {
  if (_browser) {
    _browser->GetHost()->CloseDevTools();
  }
}

- (void)engineShowDevToolsAt:(CefPoint)at {
  if (!_browser) {
    return;
  }
  if (_browser->GetHost()->HasDevTools()) {
    ShowDevTools(_browser, at);
    [_devToolsWindow makeKeyAndOrderFront:nil];
    return;
  }
  CefWindowInfo info;
  CefBrowserSettings settings;
  _browser->GetHost()->ShowDevTools(info, new DevToolsClient(self), settings,
                                    at);
}

- (void)engineDevToolsOpened:(NSWindow*)window {
  if (!window || _devToolsWindow == window) {
    return;
  }
  _devToolsWindow = window;
  [self.delegate webViewDidChangeDevTools:self];
}

- (void)engineDevToolsClosed {
  if (!_devToolsWindow) {
    return;
  }
  _devToolsWindow = nil;
  [self.delegate webViewDidChangeDevTools:self];
}

- (void)reloadIgnoringCache {
  if (_browser) {
    _browser->ReloadIgnoreCache();
  }
}

- (void)engineSetLowPowerMode:(BOOL)lowPower {
  if (!_browser) {
    return;
  }
  CefRefPtr<CefFrame> main = _browser->GetMainFrame();
  if (!main) {
    return;
  }
  CefRefPtr<CefProcessMessage> msg =
      CefProcessMessage::Create("mbga.powerState");
  msg->GetArgumentList()->SetBool(0, lowPower);
  main->SendProcessMessage(PID_RENDERER, msg);
}

- (void)setPicking:(BOOL)picking {
  if (_browser) {
    _client->SetPicking(_browser, picking);
  }
}

- (void)emulateMediaFeature:(NSString*)name value:(NSString*)value {
  if (!_mediaFeatures) {
    _mediaFeatures = [NSMutableDictionary dictionary];
  }
  _mediaFeatures[name] = value.length > 0 ? value : nil;
  if (!_browser) {
    return;
  }
  CefRefPtr<CefListValue> features = CefListValue::Create();
  for (NSString* feature in _mediaFeatures) {
    CefRefPtr<CefDictionaryValue> entry = CefDictionaryValue::Create();
    entry->SetString("name", feature.UTF8String);
    entry->SetString("value", _mediaFeatures[feature].UTF8String);
    features->SetDictionary(features->GetSize(), entry);
  }
  CefRefPtr<CefDictionaryValue> params = CefDictionaryValue::Create();
  params->SetList("features", features);
  _client->Call(_browser, "Emulation.setEmulatedMedia", params);
}

- (void)emulateMobileWithUserAgent:(NSString*)userAgent {
  _mobileUserAgent = [userAgent copy];
  if (!_browser) {
    return;
  }
  BOOL mobile = userAgent != nil;
  if (mobile) {
    CefRefPtr<CefDictionaryValue> metrics = CefDictionaryValue::Create();
    metrics->SetInt("width", 0);
    metrics->SetInt("height", 0);
    metrics->SetDouble("deviceScaleFactor", 0);
    metrics->SetBool("mobile", true);
    _client->Call(_browser, "Emulation.setDeviceMetricsOverride", metrics);
  } else {
    _client->Call(_browser, "Emulation.clearDeviceMetricsOverride", nullptr);
  }
  CefRefPtr<CefDictionaryValue> touch = CefDictionaryValue::Create();
  touch->SetBool("enabled", mobile);
  touch->SetInt("maxTouchPoints", 5);
  _client->Call(_browser, "Emulation.setTouchEmulationEnabled", touch);
  CefRefPtr<CefDictionaryValue> agent = CefDictionaryValue::Create();
  agent->SetString("userAgent", mobile ? userAgent.UTF8String : "");
  _client->Call(_browser, "Emulation.setUserAgentOverride", agent);
}

- (void)setCacheDisabled:(BOOL)disabled {
  _cacheDisabled = disabled;
  if (_browser) {
    _client->SetNetworkOverrides(_browser, _cacheDisabled, _latency,
                                 _throughput);
  }
}

- (NSArray<MBNavigationEntry*>*)navigationEntries:(NSInteger*)current {
  NSMutableArray<MBNavigationEntry*>* entries = [NSMutableArray array];
  __block NSInteger index = -1;
  if (_browser) {
    CefRefPtr<HistoryVisitor> visitor(
        new HistoryVisitor(^(NSString* url, NSString* title, bool is_current) {
          if (is_current) {
            index = (NSInteger)entries.count;
          }
          MBNavigationEntry* entry = [[MBNavigationEntry alloc] init];
          entry.url = url;
          entry.title = title;
          [entries addObject:entry];
        }));
    _browser->GetHost()->GetNavigationEntries(visitor, false);
  }
  *current = index;
  return entries;
}

- (void)goBy:(NSInteger)offset {
  [self runScript:[NSString stringWithFormat:@"history.go(%ld)", (long)offset]];
}

- (BOOL)canGoBack {
  return _browser && _browser->CanGoBack();
}

- (BOOL)canGoForward {
  return _browser && _browser->CanGoForward();
}

- (void)replaceURL:(NSString*)url {
  NSData* json = [NSJSONSerialization dataWithJSONObject:@[ url ]
                                                 options:0
                                                   error:nil];
  NSString* array = [[NSString alloc] initWithData:json
                                          encoding:NSUTF8StringEncoding];
  [self
      runScript:[NSString stringWithFormat:@"location.replace(%@[0])", array]];
}

- (void)setAudioMuted:(BOOL)muted {
  _audioMuted = muted;
  if (_browser) {
    _browser->GetHost()->SetAudioMuted(muted);
  }
}

- (void)setScriptsDisabled:(BOOL)disabled {
  _scriptsDisabled = disabled;
  if (!_browser) {
    return;
  }
  CefRefPtr<CefDictionaryValue> params = CefDictionaryValue::Create();
  params->SetBool("value", disabled);
  _client->Call(_browser, "Emulation.setScriptExecutionDisabled", params);
}

- (void)emulateNetworkWithLatency:(double)latency
                       throughput:(double)throughput {
  _latency = latency;
  _throughput = throughput;
  if (_browser) {
    _client->SetNetworkOverrides(_browser, _cacheDisabled, _latency,
                                 _throughput);
  }
}

- (void)clearSiteDataAndReload {
  if (!_browser) {
    return;
  }
  CefURLParts parts;
  CefRefPtr<CefFrame> main = _browser->GetMainFrame();
  if (!main || !CefParseURL(main->GetURL(), parts)) {
    return;
  }
  std::string origin = CefString(&parts.origin).ToString();
  if (!origin.empty() && origin.back() == '/') {
    origin.pop_back();
  }
  CefRefPtr<CefDictionaryValue> params = CefDictionaryValue::Create();
  params->SetString("origin", origin);
  params->SetString("storageTypes", "all");
  CefRefPtr<CefBrowser> browser = _browser;
  _client->Call(_browser, "Storage.clearDataForOrigin", params,
                [browser](CefRefPtr<CefDictionaryValue>) {
                  if (browser->IsValid()) {
                    browser->ReloadIgnoreCache();
                  }
                });
}

- (MBConnectionSecurity)security {
  return _browser ? _client->Security(_browser).level
                  : MBConnectionSecurityNone;
}

- (MBCertificate*)certificate {
  if (!_browser) {
    return nil;
  }
  CefRefPtr<CefX509Certificate> certificate =
      _client->Security(_browser).certificate;
  return certificate ? [[MBCertificate alloc] initWithCertificate:certificate]
                     : nil;
}

- (NSString*)securityProblem {
  return _browser ? _client->Security(_browser).problem : nil;
}

- (void)engineSecurityMayHaveChanged {
  if (!_browser) {
    return;
  }
  PageSecurity security = _client->Security(_browser);
  CefRefPtr<CefBinaryValue> der =
      security.certificate ? security.certificate->GetDEREncoded() : nullptr;
  NSString* key = [NSString
      stringWithFormat:@"%ld %zu %@", (long)security.level,
                       der ? der->GetSize() : 0, security.problem ?: @""];
  if ([key isEqualToString:_securityKey]) {
    return;
  }
  _securityKey = key;
  if ([self.delegate respondsToSelector:@selector(webViewDidChangeSecurity:)]) {
    [self.delegate webViewDidChangeSecurity:self];
  }
}

- (std::string)permissionOrigin {
  if (!_browser) {
    return std::string();
  }
  CefURLParts parts;
  CefRefPtr<CefFrame> main = _browser->GetMainFrame();
  if (!main || !CefParseURL(main->GetURL(), parts)) {
    return std::string();
  }
  std::string scheme = CefString(&parts.scheme).ToString();
  if (scheme != "http" && scheme != "https") {
    return std::string();
  }
  return CefString(&parts.origin).ToString();
}

- (MBPermissionState)stateForPermission:(MBSitePermission)permission {
  std::string origin = [self permissionOrigin];
  if (origin.empty()) {
    return MBPermissionStateAsk;
  }
  CefRefPtr<CefRequestContext> context =
      _browser->GetHost()->GetRequestContext();
  if (permission == MBSitePermissionPopups) {
    return PopupPermission(context, origin);
  }
  switch (context->GetContentSetting(origin, origin,
                                     ContentSettingFor(permission))) {
    case CEF_CONTENT_SETTING_VALUE_ALLOW: return MBPermissionStateAllow;
    case CEF_CONTENT_SETTING_VALUE_BLOCK: return MBPermissionStateBlock;
    default: return MBPermissionStateAsk;
  }
}

- (void)setState:(MBPermissionState)state
    forPermission:(MBSitePermission)permission {
  std::string origin = [self permissionOrigin];
  if (origin.empty()) {
    return;
  }
  CefRefPtr<CefRequestContext> context =
      _browser->GetHost()->GetRequestContext();
  cef_content_setting_values_t value =
      state == MBPermissionStateAllow   ? CEF_CONTENT_SETTING_VALUE_ALLOW
      : state == MBPermissionStateBlock ? CEF_CONTENT_SETTING_VALUE_BLOCK
                                        : CEF_CONTENT_SETTING_VALUE_DEFAULT;
  context->SetContentSetting(origin, origin, ContentSettingFor(permission),
                             value);
}

- (void)resetPermissions {
  for (MBSitePermission permission :
       {MBSitePermissionCamera, MBSitePermissionMicrophone,
        MBSitePermissionLocation, MBSitePermissionNotifications,
        MBSitePermissionPopups}) {
    [self setState:MBPermissionStateAsk forPermission:permission];
  }
}

- (void)captureFullPage:(void (^)(NSData* _Nullable))completion {
  if (!_browser) {
    completion(nil);
    return;
  }
  _client->CaptureFullPage(_browser, completion);
}

- (void)sendDevToolsCommand:(NSString*)method
                     params:(NSString*)params
                 completion:(void (^)(NSString*, NSString*))completion {
  if (!_browser) {
    [self waitForBrowser:^(BOOL ready) {
      if (ready) {
        [self sendDevToolsCommand:method params:params completion:completion];
      } else {
        completion(nil, @"the page isn't loaded");
      }
    }];
    return;
  }
  _client->CallRaw(
      _browser, method.UTF8String, params.UTF8String ?: "",
      [completion](bool success, const std::string& json) {
        NSString* text = @(json.c_str());
        if (success) {
          completion(text, nil);
          return;
        }
        NSDictionary* error = [NSJSONSerialization
            JSONObjectWithData:[text dataUsingEncoding:NSUTF8StringEncoding]
                       options:0
                         error:nil];
        completion(nil,
                   [error isKindOfClass:NSDictionary.class] && error[@"message"]
                       ? error[@"message"]
                       : text);
      });
}

- (void)sendDevToolsCommand:(NSString*)method
                     params:(NSString*)params
                    session:(NSString*)session
                 completion:(void (^)(NSString*, NSString*))completion {
  if (!session) {
    [self sendDevToolsCommand:method params:params completion:completion];
    return;
  }
  if (!_browser) {
    [self waitForBrowser:^(BOOL ready) {
      if (ready) {
        [self sendDevToolsCommand:method
                           params:params
                          session:session
                       completion:completion];
      } else {
        completion(nil, @"the page isn't loaded");
      }
    }];
    return;
  }
  _client->CallInSession(
      _browser, method.UTF8String, params.UTF8String ?: "", session.UTF8String,
      [completion](bool success, const std::string& json) {
        NSString* text = @(json.c_str());
        if (success) {
          completion(text, nil);
          return;
        }
        NSDictionary* error = [NSJSONSerialization
            JSONObjectWithData:[text dataUsingEncoding:NSUTF8StringEncoding]
                       options:0
                         error:nil];
        completion(nil,
                   [error isKindOfClass:NSDictionary.class] && error[@"message"]
                       ? error[@"message"]
                       : text);
      });
}

- (void)waitForBrowser:(void (^)(BOOL ready))then {
  if (_closing) {
    then(NO);
    return;
  }
  if (!_pendingCommands) {
    _pendingCommands = [NSMutableArray array];
  }
  [_pendingCommands addObject:^{
    then(YES);
  }];
}

- (void)attachToFrames {
  _followsFrames = YES;
  if (_browser) {
    _client->FollowFrames(_browser);
  }
}

- (NSDictionary<NSString*, NSString*>*)frameSessions {
  return [_frameSessions copy] ?: @{};
}

- (void)setRecordsNetwork:(BOOL)records {
  if (_recordsNetwork == records) {
    return;
  }
  _recordsNetwork = records;
  if (_browser) {
    _client->SetRecordingNetwork(records);
    if (!_forwardsDevToolsEvents) {
      _client->SetNetworkOverrides(_browser, _cacheDisabled, _latency,
                                   _throughput);
    }
  }
}

- (void)engineFrameAttached:(NSString*)frame session:(NSString*)session {
  if (!_frameSessions) {
    _frameSessions = [NSMutableDictionary dictionary];
  }
  _frameSessions[frame] = session;
}

- (void)engineFrameDetached:(NSString*)session {
  [_frameSessions
      removeObjectsForKeys:[_frameSessions allKeysForObject:session]];
}

- (void)engineNetworkEvent:(NSString*)method params:(NSDictionary*)params {
  [self.delegate webView:self didObserveNetworkEvent:method params:params];
}

- (BOOL)forwardsDevToolsEvents {
  return _forwardsDevToolsEvents;
}

- (void)setForwardsDevToolsEvents:(BOOL)forwards {
  if (_forwardsDevToolsEvents == forwards) {
    return;
  }
  _forwardsDevToolsEvents = forwards;
  if (_browser) {
    _client->SetForwardingEvents(forwards);
    _client->SetNetworkOverrides(_browser, _cacheDisabled, _latency,
                                 _throughput);
  }
}

- (BOOL)picksForInspector {
  return _picksForInspector;
}

- (void)setPicksForInspector:(BOOL)picks {
  _picksForInspector = picks;
  _client->SetPicksForInspector(picks);
}

- (void)engineDevToolsEvent:(NSString*)method params:(NSDictionary*)params {
  [self.delegate webView:self didReceiveDevToolsEvent:method params:params];
}

- (void)engineDidPickNode:(int)backendNodeId {
  [self.delegate webView:self didPickNode:backendNodeId];
}

- (void)engineInspectAt:(NSPoint)point {
  [self.delegate webView:self inspectsElementAt:point];
}

- (void)focusContent {
  if (_browser) {
    _browser->GetHost()->SetFocus(true);
  }
}

- (void)runScript:(NSString*)script {
  if (auto main = _browser ? _browser->GetMainFrame() : nullptr) {
    main->ExecuteJavaScript(script.UTF8String, "", 0);
  }
}

- (void)runScript:(NSString*)script inFrame:(NSString*)frameID {
  if (frameID.length == 0) {
    [self runScript:script];
    return;
  }
  CefRefPtr<CefFrame> frame =
      _browser ? _browser->GetFrameByIdentifier(frameID.UTF8String) : nullptr;
  if (frame && frame->IsValid()) {
    frame->ExecuteJavaScript(script.UTF8String, "", 0);
  }
}

- (void)probeMedia {
  if (auto main =
          _browser && !_capturing ? _browser->GetMainFrame() : nullptr) {
    main->ExecuteJavaScript(kMediaProbeScript, "", 0);
  }
}

- (void)setMediaPaused:(BOOL)paused {
  if (auto main = _browser ? _browser->GetMainFrame() : nullptr) {
    main->ExecuteJavaScript(paused ? kPauseMediaScript : kResumeMediaScript, "",
                            0);
  }
}

- (BOOL)inPictureInPicture {
  return _videoPiP || _documentPiP;
}

- (void)notifyPiPChange:(BOOL)wasPiP wasBusy:(BOOL)wasBusy {
  BOOL nowPiP = self.inPictureInPicture;
  BOOL nowBusy = _mediaPlaying || _capturing || nowPiP;
  if (wasBusy != nowBusy) {
    [self.delegate webView:self didChangeBusy:nowBusy];
  }
  if (wasPiP != nowPiP &&
      [self.delegate
          respondsToSelector:@selector(webView:didChangePictureInPicture:)]) {
    [self.delegate webView:self didChangePictureInPicture:nowPiP];
  }
}

- (void)setDocumentPictureInPictureActive:(BOOL)active {
  if (_documentPiP == active) {
    return;
  }
  BOOL wasPiP = self.inPictureInPicture;
  BOOL wasBusy = _mediaPlaying || _capturing || wasPiP;
  _documentPiP = active;
  [self notifyPiPChange:wasPiP wasBusy:wasBusy];
}

- (void)evaluatePiPScript:(const char*)script
                 sessions:(NSArray<NSString*>*)sessions
                    index:(NSUInteger)index
               completion:(void (^_Nullable)(NSString* outcome))completion {
  if (!_browser || _closing) {
    if (completion) {
      completion(@"none");
    }
    return;
  }
  NSData* json = [NSJSONSerialization dataWithJSONObject:@{
    @"expression" : @(script),
    @"userGesture" : @YES,
    @"awaitPromise" : @YES,
    @"returnByValue" : @YES
  }
                                                 options:0
                                                   error:nil];
  std::string params(static_cast<const char*>(json.bytes), json.length);
  __weak MBWebView* weakSelf = self;
  auto finish = [weakSelf, script, sessions, index, completion](
                    bool success, const std::string& raw) {
    NSString* outcome = @"none";
    if (success) {
      NSDictionary* dict = ParseObject(raw);
      id value = dict[@"result"][@"value"];
      if ([value isKindOfClass:NSString.class]) {
        outcome = value;
      }
    }
    if (![outcome isEqualToString:@"none"] || index >= sessions.count) {
      if (completion) {
        completion(outcome);
      }
      return;
    }
    MBWebView* strongSelf = weakSelf;
    if (!strongSelf) {
      if (completion) {
        completion(@"none");
      }
      return;
    }
    [strongSelf evaluatePiPScript:script
                         sessions:sessions
                            index:index + 1
                       completion:completion];
  };
  if (index == 0) {
    _client->CallRaw(_browser, "Runtime.evaluate", params, finish);
  } else {
    _client->CallInSession(_browser, "Runtime.evaluate", params,
                           sessions[index - 1].UTF8String, finish);
  }
}

- (void)togglePictureInPicture:(void (^_Nullable)(BOOL active))completion {
  if (!_browser || _closing) {
    if (completion) {
      completion(NO);
    }
    return;
  }
  if (_videoPiP) {
    [self exitPictureInPicture];
    if (completion) {
      completion(NO);
    }
    return;
  }
  [self evaluatePiPScript:kTogglePiPScript
                 sessions:_frameSessions.allValues ?: @[]
                    index:0
               completion:^(NSString* outcome) {
                 BOOL active = [outcome isEqualToString:@"entered"];
                 if (completion) {
                   completion(active);
                 }
               }];
}

- (void)enterPictureInPictureAutomatically:
    (void (^_Nullable)(BOOL entered))completion {
  if (!_browser || _closing || self.inPictureInPicture) {
    if (completion) {
      completion(NO);
    }
    return;
  }
  [self evaluatePiPScript:kAutoPiPScript
                 sessions:_frameSessions.allValues ?: @[]
                    index:0
               completion:^(NSString* outcome) {
                 BOOL entered = [outcome isEqualToString:@"entered"];
                 if (completion) {
                   completion(entered);
                 }
               }];
}

- (void)exitPictureInPicture {
  if (!_browser) {
    return;
  }
  _pipExitTime = CFAbsoluteTimeGetCurrent();
  std::vector<CefString> frames;
  _browser->GetFrameIdentifiers(frames);
  for (const CefString& id : frames) {
    CefRefPtr<CefFrame> frame = _browser->GetFrameByIdentifier(id);
    if (frame && frame->IsValid()) {
      frame->ExecuteJavaScript(kExitPiPScript, "", 0);
    }
  }
}

- (void)setFrozen:(BOOL)frozen {
  if (!_browser || _frozen == frozen) {
    return;
  }
  _frozen = frozen;
  CefRefPtr<CefDictionaryValue> params = CefDictionaryValue::Create();
  params->SetString("state", frozen ? "frozen" : "active");
  _browser->GetHost()->ExecuteDevToolsMethod(0, "Page.setWebLifecycleState",
                                             params);
}

- (void)close {
  if (_closing) {
    return;
  }
  _client->DismissHangSheet();
  if (DebugEvents()) {
    NSLog(@"tab %llu: close requested (frozen=%d, browser=%d)", _tabID, _frozen,
          _browser != nullptr);
  }
  for (MBPermissionPrompt* prompt in _prompts) {
    [prompt answer:NSModalResponseAbort];
  }
  _prompts = nil;
  if (_frozen) {
    [self setFrozen:NO];
  }
  _closing = YES;
  if (_browser) {
    _browser->GetHost()->CloseBrowser(true);
    [self scheduleCloseFallback];
  }
}

- (void)closeAskingPage:(void (^)(BOOL closed))reply {
  if (!_browser || _closing) {
    reply(YES);
    return;
  }
  _client->DismissHangSheet();
  if (_closeReply) {
    void (^previous)(BOOL) = _closeReply;
    _closeReply = ^(BOOL closed) {
      previous(closed);
      reply(closed);
    };
    return;
  }
  if (_frozen) {
    [self setFrozen:NO];
  }
  _closeReply = [reply copy];
  _browser->GetHost()->CloseBrowser(false);
  __weak MBWebView* weakSelf = self;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC),
                 dispatch_get_main_queue(), ^{
                   MBWebView* view = weakSelf;
                   if (view && !view->_askingToLeave) {
                     [view finishAskedClose:YES];
                   }
                 });
}

- (void)finishAskedClose:(BOOL)closed {
  void (^reply)(BOOL) = _closeReply;
  _closeReply = nil;
  if (reply) {
    reply(closed);
  }
}

- (void)engineAskToLeave:(BOOL)reload reply:(void (^)(BOOL leave))reply {
  if (g_quitting) {
    reply(YES);
    return;
  }
  _askingToLeave = YES;
  NSAlert* alert = [[NSAlert alloc] init];
  alert.messageText = reload ? @"Reload site?" : @"Leave site?";
  alert.informativeText = @"Changes you made may not be saved.";
  [alert addButtonWithTitle:reload ? @"Reload" : @"Leave"];
  [alert addButtonWithTitle:@"Cancel"];
  __weak MBWebView* weakSelf = self;
  void (^answer)(NSModalResponse) = ^(NSModalResponse response) {
    BOOL leave = response == NSAlertFirstButtonReturn;
    reply(leave);
    MBWebView* view = weakSelf;
    if (!view) {
      return;
    }
    view->_askingToLeave = NO;
    if (!leave) {
      [view finishAskedClose:NO];
    }
  };
  if (self.window && !self.window.attachedSheet) {
    [alert beginSheetModalForWindow:self.window completionHandler:answer];
  } else {
    answer([alert runModal]);
  }
}

- (void)scheduleCloseFallback {
  __weak MBWebView* weakSelf = self;
  dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC),
                 dispatch_get_main_queue(), ^{
                   MBWebView* view = weakSelf;
                   if (view && view->_browser) {
                     if (DebugEvents()) {
                       NSLog(@"tab %llu: close fallback, %lu engine views",
                             view.tabID, (unsigned long)view.subviews.count);
                     }
                     [view engineWillCloseBrowser];
                   }
                 });
}

- (int)browserIdentifier {
  return _browser ? _browser->GetIdentifier() : 0;
}

- (void)engineDidCreateBrowser:(CefRefPtr<CefBrowser>)browser {
  _browser = browser;
  if (self.isHiddenOrHasHiddenAncestor) {
    NSView* host = (__bridge NSView*)browser->GetHost()->GetWindowHandle();
    [host removeFromSuperview];
    [self addSubview:host];
  }
  [self applyEmulations];
  NSArray<dispatch_block_t>* pending = _pendingCommands;
  _pendingCommands = nil;
  for (dispatch_block_t command in pending) {
    command();
  }
  if (_closing) {
    _browser->GetHost()->CloseBrowser(true);
    [self scheduleCloseFallback];
  } else if (_pendingURL) {
    NSString* pendingURL = _pendingURL;
    BOOL spare = _pendingSpareNav;
    _pendingURL = nil;
    _pendingSpareNav = NO;
    if (spare) {
      [self navigateFromSpareToURL:pendingURL];
    } else {
      [self loadURL:pendingURL];
    }
  }
}

- (void)applyEmulations {
  if (_followsFrames) {
    _client->FollowFrames(_browser);
  }
  if (_forwardsDevToolsEvents) {
    _client->SetForwardingEvents(true);
  }
  if (_recordsNetwork || _forwardsDevToolsEvents) {
    _client->SetRecordingNetwork(_recordsNetwork);
    _client->SetNetworkOverrides(_browser, _cacheDisabled, _latency,
                                 _throughput);
  }
  if (_mediaFeatures.count > 0) {
    NSString* name = _mediaFeatures.allKeys.firstObject;
    [self emulateMediaFeature:name value:_mediaFeatures[name]];
  }
  if (_mobileUserAgent) {
    [self emulateMobileWithUserAgent:_mobileUserAgent];
  }
  if (_scriptsDisabled) {
    [self setScriptsDisabled:YES];
  }
  if (_audioMuted) {
    _browser->GetHost()->SetAudioMuted(true);
  }
  if (_cacheDisabled || _latency != 0 || _throughput != 0) {
    _client->SetNetworkOverrides(_browser, _cacheDisabled, _latency,
                                 _throughput);
  }
}

- (void)engineWillCloseBrowser {
  if (DebugEvents()) {
    NSLog(@"tab %llu: DoClose / teardown", _tabID);
  }
  _closing = YES;
  if (_closeReply) {
    dispatch_async(dispatch_get_main_queue(), ^{
      [self finishAskedClose:YES];
    });
  }
  NSArray<dispatch_block_t>* pending = _pendingCommands;
  _pendingCommands = nil;
  for (dispatch_block_t command in pending) {
    command();
  }
  dispatch_async(dispatch_get_main_queue(), ^{
    for (NSView* subview in [self.subviews copy]) {
      [subview removeFromSuperview];
    }
  });
}

- (void)engineDidCloseBrowser {
  if (DebugEvents()) {
    NSLog(@"tab %llu: closed", _tabID);
  }
  _videoPiP = NO;
  _documentPiP = NO;
  _browser = nullptr;
  [self.delegate webViewDidClose:self];
  [g_views removeObject:self];
}

- (void)engineSetMediaPlaying:(BOOL)playing {
  BOOL wasBusy = _mediaPlaying || _capturing || self.inPictureInPicture;
  _mediaPlaying = playing;
  BOOL nowBusy = _mediaPlaying || _capturing || self.inPictureInPicture;
  if (wasBusy != nowBusy) {
    [self.delegate webView:self didChangeBusy:nowBusy];
  }
}

- (void)engineSetVideoPiP:(BOOL)active backToTab:(BOOL)backToTab {
  CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
  if (!active && _videoPiP) {
    _pipLeaveTime = now;
  }
  if (_videoPiP != active) {
    BOOL wasPiP = self.inPictureInPicture;
    BOOL wasBusy = _mediaPlaying || _capturing || wasPiP;
    _videoPiP = active;
    [self notifyPiPChange:wasPiP wasBusy:wasBusy];
  }
  if (active) {
    dispatch_async(dispatch_get_main_queue(), ^{
      for (NSWindow* w in NSApp.windows) {
        if (w.level == NSFloatingWindowLevel && w.isVisible &&
            ![w isKindOfClass:NSPanel.class]) {
          w.collectionBehavior |= NSWindowCollectionBehaviorCanJoinAllSpaces |
                                  NSWindowCollectionBehaviorFullScreenAuxiliary;
        }
      }
    });
  } else if (backToTab && (_pipExitTime == 0 || now - _pipExitTime > 0.5) &&
             (_pipFocusTime == 0 || now - _pipFocusTime > 0.3)) {
    _pipFocusTime = now;
    if ([self.delegate
            respondsToSelector:
                @selector(webViewRequestsFocusFromPictureInPicture:)]) {
      [self.delegate webViewRequestsFocusFromPictureInPicture:self];
    }
  }
}

- (void)engineDidRequestFocus {
  CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
  BOOL recent = _pipLeaveTime > 0 && now - _pipLeaveTime < 0.5 &&
                (_pipExitTime == 0 || now - _pipExitTime > 0.5);
  if ((_videoPiP || recent) && self.isHiddenOrHasHiddenAncestor &&
      (_pipFocusTime == 0 || now - _pipFocusTime > 0.3)) {
    _pipFocusTime = now;
    if ([self.delegate
            respondsToSelector:
                @selector(webViewRequestsFocusFromPictureInPicture:)]) {
      [self.delegate webViewRequestsFocusFromPictureInPicture:self];
    }
  }
}

- (void)engineSetThemeColor:(NSString*)color {
  [self.delegate webView:self didChangeThemeColor:color];
}

- (void)engineSetBlockedCount:(NSUInteger)count {
  [self.delegate webView:self didChangeBlockedCount:count];
}

- (void)engineSetConsoleErrors:(NSUInteger)errors
                      warnings:(NSUInteger)warnings {
  [self.delegate webView:self didChangeConsoleErrors:errors warnings:warnings];
}

- (void)engineDidFinishLoad:(int)status duration:(NSTimeInterval)duration {
  [self.delegate webView:self didFinishLoadWithStatus:status duration:duration];
}

- (void)engineDidStopPicking {
  [self.delegate webViewDidStopPicking:self];
}

- (void)engineSetCapturing:(BOOL)capturing {
  BOOL wasBusy = _mediaPlaying || _capturing || self.inPictureInPicture;
  _capturing = capturing;
  BOOL nowBusy = _mediaPlaying || _capturing || self.inPictureInPicture;
  if (wasBusy != nowBusy) {
    [self.delegate webView:self didChangeBusy:nowBusy];
  }
}

@end
