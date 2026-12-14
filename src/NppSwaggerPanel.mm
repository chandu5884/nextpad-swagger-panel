/*
 * Swagger Panel for Nextpad++ (macOS)
 * Renders the current Swagger / OpenAPI document (YAML or JSON) with
 * Swagger UI in a docked side panel. Live-updates as you type.
 * Swagger UI and js-yaml are bundled in <dylib_dir>/resources, so it works offline.
 */

#include "NppPluginInterfaceMac.h"
#include "Scintilla.h"

#import <Cocoa/Cocoa.h>
#import <WebKit/WebKit.h>
#include <dlfcn.h>
#include <algorithm>
#include <string>
#include <vector>

#ifndef SWAGGER_PANEL_VERSION_STR
#define SWAGGER_PANEL_VERSION_STR "dev"
#endif

// Host >= 1.1.0; not in the public header yet. Lets the host reopen the panel
// at launch by running the given menu command. Older hosts return 0.
#ifndef NPPM_DMM_SETPANELINFO
typedef struct { const char *moduleName; int32_t cmdIndex; } NppPanelInfo;
#define NPPM_DMM_SETPANELINFO (NPPMSG + 505)
#endif

// ── Plugin state ────────────────────────────────────────────────────────

static const char *PLUGIN_NAME = "Swagger Panel";
static const int NB_FUNC = 4;
static FuncItem funcItem[NB_FUNC];
NppData nppData;  // non-static: used by SendMessage macro

static ShortcutKey skToggle = { true, true, true, false, 'W' }; // Ctrl+Alt+Shift+W

static const NSUInteger kMaxRefFileBytes  = 10 * 1024 * 1024;
static const NSUInteger kMaxResponseBytes = 50 * 1024 * 1024;

@class SwaggerPanelView;
@class SwaggerPanelController;

// A document shown in the panel: the host's buffer ID and the page's ID for it.
struct OpenDoc { intptr_t buffer; std::string docId; };

static SwaggerPanelView *sContentView = nil;
static WKWebView *sWebView = nil;
static SwaggerPanelController *sController = nil;
static NSPanel *sFloatingPanel = nil;
static intptr_t sPanelHandle = 0;
static BOOL sPageLoaded = NO;
static BOOL sShutdown = NO;
static uint64_t sRenderGeneration = 0;
static uint64_t sFileEpoch = 1;  // changes when a file is saved; see bridge.js
static std::vector<OpenDoc> sOpenDocs;

static void togglePanel();
static void renderNow(BOOL fresh = NO);
static void scheduleRender(int delayMs);

// ── Helpers ─────────────────────────────────────────────────────────────

static intptr_t npp(uint32_t msg, uintptr_t w = 0, intptr_t l = 0)
{
    return nppData._sendMessage(nppData._nppHandle, msg, w, l);
}

static NppHandle getCurScintilla()
{
    int which = -1;
    npp(NPPM_GETCURRENTSCINTILLA, 0, (intptr_t)&which);
    if (which == -1) return 0;
    return (which == 0) ? nppData._scintillaMainHandle : nppData._scintillaSecondHandle;
}

static std::string getDocumentText()
{
    NppHandle h = getCurScintilla();
    if (!h) return "";
    intptr_t len = nppData._sendMessage(h, SCI_GETLENGTH, 0, 0);
    std::string buf(len + 2, '\0');
    nppData._sendMessage(h, SCI_GETTEXT, len + 1, (intptr_t)buf.data());
    buf.resize(len);
    return buf;
}

static NSString *currentPath()
{
    char buf[2048] = {};
    npp(NPPM_GETFULLCURRENTPATH, sizeof(buf) - 1, (intptr_t)buf);
    NSString *path = [NSString stringWithUTF8String:buf];
    return path.isAbsolutePath ? path : @"";
}

// The host reuses buffer IDs after a tab is closed, so the path is included.
static NSString *currentDocId(NSString *path)
{
    return [NSString stringWithFormat:@"%lx|%@", (long)npp(NPPM_GETCURRENTBUFFERID), path];
}

static NSString *resourcesDir()
{
    Dl_info info;
    if (dladdr((void *)&resourcesDir, &info) && info.dli_fname) {
        NSString *dylib = [NSString stringWithUTF8String:info.dli_fname];
        return [[dylib stringByDeletingLastPathComponent] stringByAppendingPathComponent:@"resources"];
    }
    return nil;
}

static BOOL panelIsShown()
{
    NSView *view = (NSView *)sContentView;
    if (sFloatingPanel) return sFloatingPanel.isVisible;
    return view.window != nil && view.superview != nil && !view.isHiddenOrHasHiddenAncestor;
}

static void updateMenuCheck()
{
    if (!sShutdown) npp(NPPM_SETMENUITEMCHECK, (uintptr_t)funcItem[0]._cmdID, panelIsShown() ? 1 : 0);
}

static BOOL isWebURL(NSURL *url)
{
    NSString *scheme = url.scheme.lowercaseString;
    return [scheme isEqualToString:@"http"] || [scheme isEqualToString:@"https"];
}

static BOOL sameOrigin(NSURL *a, NSURL *b)
{
    auto port = [](NSURL *u) {
        return u.port ? u.port.intValue : ([u.scheme.lowercaseString isEqualToString:@"https"] ? 443 : 80);
    };
    return [a.scheme caseInsensitiveCompare:b.scheme] == NSOrderedSame
        && [a.host caseInsensitiveCompare:b.host] == NSOrderedSame && port(a) == port(b);
}

// ── Files that the spec refers to ───────────────────────────────────────

// A spec may only pull in files from its own Git repository or, outside one,
// from its own folder, so that opening one can't read files from elsewhere.
static NSString *allowedRoot(NSString *specPath)
{
    NSString *folder = [specPath.stringByResolvingSymlinksInPath stringByDeletingLastPathComponent];
    for (NSString *dir = folder; dir.length > 1; dir = [dir stringByDeletingLastPathComponent]) {
        if ([[NSFileManager defaultManager] fileExistsAtPath:[dir stringByAppendingPathComponent:@".git"]]) return dir;
    }
    return folder;
}

static NSDictionary *readReferencedFile(NSString *path)
{
    NSString *spec = currentPath();
    if (!spec.length) return @{ @"error": @"Save this spec first, so that the files it refers to can be found" };

    NSString *real = path.stringByStandardizingPath.stringByResolvingSymlinksInPath;
    NSString *name = path.lastPathComponent;
    NSArray *types = @[@"yaml", @"yml", @"json"];
    if (![types containsObject:real.pathExtension.lowercaseString])
        return @{ @"error": [NSString stringWithFormat:@"%@ is not a YAML or JSON file", name] };

    NSString *root = allowedRoot(spec);
    if (!root.length || ![real hasPrefix:[root stringByAppendingString:@"/"]])
        return @{ @"error": [NSString stringWithFormat:
            @"%@ was not loaded because it is outside %@", name, root.stringByAbbreviatingWithTildeInPath] };

    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:real error:nil];
    if (![attrs.fileType isEqualToString:NSFileTypeRegular])
        return @{ @"error": [NSString stringWithFormat:@"File not found: %@", path.stringByAbbreviatingWithTildeInPath] };
    if (attrs.fileSize > kMaxRefFileBytes)
        return @{ @"error": [NSString stringWithFormat:@"%@ is too large (over 10 MB)", name] };

    NSData *data = [NSData dataWithContentsOfFile:real];
    if (!data) return @{ @"error": [NSString stringWithFormat:@"%@ could not be read", name] };
    BOOL json = [real.pathExtension.lowercaseString isEqualToString:@"json"];
    return @{ @"status": @200,
              @"headers": @{ @"content-type": json ? @"application/json" : @"application/yaml" },
              @"body": [data base64EncodedStringWithOptions:0] };
}

// ── Panel view ──────────────────────────────────────────────────────────

// The host doesn't tell plugins when the panel is closed with its X button,
// but it does remove the view from the window.
@interface SwaggerPanelView : NSView
@end

@implementation SwaggerPanelView
- (void)viewDidMoveToWindow
{
    [super viewDidMoveToWindow];
    dispatch_async(dispatch_get_main_queue(), ^{
        if (sShutdown) return;
        updateMenuCheck();
        if (panelIsShown()) scheduleRender(50);
    });
}
@end

// ── Web view ────────────────────────────────────────────────────────────

// WebKit ends the whole app if it never gets an answer from a file dialog.
// beginWithCompletionHandler: gives none when macOS can't show the dialog;
// runModal always returns, so use that.
static BOOL runPanel(NSSavePanel *panel)
{
    @try {
        return [panel runModal] == NSModalResponseOK;
    } @catch (NSException *e) {
        NSLog(@"[Swagger Panel] The file dialog could not be shown: %@", e);
        return NO;
    }
}

@interface SwaggerPanelController : NSObject <WKNavigationDelegate, WKUIDelegate, WKScriptMessageHandlerWithReply,
                                              WKDownloadDelegate, NSURLSessionTaskDelegate>
@property (nonatomic, strong) NSURLSession *session;
@property (nonatomic, strong) NSURL *indexURL;
@end

@implementation SwaggerPanelController

- (instancetype)init
{
    if ((self = [super init])) {
        // Nothing is kept between requests: no cookies, cache or credentials.
        NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
        cfg.HTTPCookieStorage = nil;
        cfg.HTTPShouldSetCookies = NO;
        cfg.URLCache = nil;
        cfg.URLCredentialStorage = nil;
        cfg.timeoutIntervalForRequest = 60;
        cfg.timeoutIntervalForResource = 120;
        _session = [NSURLSession sessionWithConfiguration:cfg delegate:self delegateQueue:[NSOperationQueue mainQueue]];
    }
    return self;
}

- (void)webView:(WKWebView *)webView didFinishNavigation:(WKNavigation *)navigation
{
    sPageLoaded = YES;
    renderNow();
}

- (void)webViewWebContentProcessDidTerminate:(WKWebView *)webView
{
    sPageLoaded = NO;
    sOpenDocs.clear();
    [webView loadFileURL:self.indexURL allowingReadAccessToURL:[self.indexURL URLByDeletingLastPathComponent]];
}

// The panel only ever shows its own page. Links open in the default browser.
- (void)webView:(WKWebView *)webView decidePolicyForNavigationAction:(WKNavigationAction *)action
    decisionHandler:(void (^)(WKNavigationActionPolicy))decisionHandler
{
    NSURL *url = action.request.URL;
    if (@available(macOS 11.3, *)) {
        // "Download" on a response body.
        if (action.shouldPerformDownload && [url.scheme isEqualToString:@"blob"]) {
            decisionHandler(WKNavigationActionPolicyDownload);
            return;
        }
    }
    if (url.isFileURL && action.targetFrame.isMainFrame && [url.path isEqualToString:self.indexURL.path]) {
        decisionHandler(WKNavigationActionPolicyAllow);
        return;
    }
    if (action.navigationType == WKNavigationTypeLinkActivated
        && (isWebURL(url) || [url.scheme.lowercaseString isEqualToString:@"mailto"])) {
        [[NSWorkspace sharedWorkspace] openURL:url];
    }
    decisionHandler(WKNavigationActionPolicyCancel);
}

- (void)webView:(WKWebView *)webView navigationAction:(WKNavigationAction *)action
    didBecomeDownload:(WKDownload *)download API_AVAILABLE(macos(11.3))
{
    download.delegate = self;
}

- (void)download:(WKDownload *)download decideDestinationUsingResponse:(NSURLResponse *)response
    suggestedFilename:(NSString *)filename completionHandler:(void (^)(NSURL *))completionHandler API_AVAILABLE(macos(11.3))
{
    dispatch_async(dispatch_get_main_queue(), ^{
        NSSavePanel *panel = [NSSavePanel savePanel];
        panel.nameFieldStringValue = filename;
        NSURL *url = runPanel(panel) ? panel.URL : nil;
        // The user has already agreed to replace it, but WebKit won't overwrite.
        if (url) [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
        completionHandler(url);
    });
}

// File upload fields in "Try it out".
- (void)webView:(WKWebView *)webView runOpenPanelWithParameters:(WKOpenPanelParameters *)parameters
    initiatedByFrame:(WKFrameInfo *)frame completionHandler:(void (^)(NSArray<NSURL *> *))completionHandler
{
    BOOL multiple = parameters.allowsMultipleSelection;
    dispatch_async(dispatch_get_main_queue(), ^{
        NSOpenPanel *panel = [NSOpenPanel openPanel];
        panel.allowsMultipleSelection = multiple;
        completionHandler(runPanel(panel) ? panel.URLs : nil);
    });
}

// ── Messages from bridge.js and panel.js ────────────────────────────────

- (void)userContentController:(WKUserContentController *)controller
      didReceiveScriptMessage:(WKScriptMessage *)message
                 replyHandler:(void (^)(id, NSString *))replyHandler
{
    NSDictionary *body = message.body;
    if (!message.frameInfo.isMainFrame || ![body isKindOfClass:[NSDictionary class]]) {
        replyHandler(nil, @"Unexpected message");
        return;
    }
    NSString *type = body[@"type"];
    if ([type isEqual:@"http"]) {
        [self sendRequest:body reply:^(NSDictionary *result) { replyHandler(result, nil); }];
    } else if ([type isEqual:@"readFile"] && [body[@"path"] isKindOfClass:[NSString class]]) {
        replyHandler(readReferencedFile(body[@"path"]), nil);
    } else if ([type isEqual:@"jump"] && [body[@"line"] isKindOfClass:[NSNumber class]]) {
        [self jumpToLine:[body[@"line"] integerValue] inDoc:body[@"doc"]];
        replyHandler(nil, nil);
    } else {
        replyHandler(nil, @"Unexpected message");
    }
}

- (void)jumpToLine:(NSInteger)line inDoc:(NSString *)docId
{
    // The panel may not have caught up with a tab switch yet.
    if (![docId isEqual:currentDocId(currentPath())]) return;
    NppHandle h = getCurScintilla();
    if (!h) return;
    auto sci = [h](uint32_t msg, uintptr_t w = 0, intptr_t l = 0) { return nppData._sendMessage(h, msg, w, l); };

    uintptr_t target = (uintptr_t)MAX(0, MIN(line - 1, (NSInteger)sci(SCI_GETLINECOUNT) - 1));
    sci(SCI_ENSUREVISIBLE, target);
    sci(SCI_GOTOLINE, target);
    // A third of the way down, so the endpoint's content is in view below it.
    intptr_t first = sci(SCI_VISIBLEFROMDOCLINE, target) - sci(SCI_LINESONSCREEN) / 3;
    sci(SCI_SETFIRSTVISIBLELINE, (uintptr_t)MAX((intptr_t)0, first));
    sci(SCI_GRABFOCUS);
}

- (void)sendRequest:(NSDictionary *)message reply:(void (^)(NSDictionary *))reply
{
    NSURL *url = [message[@"url"] isKindOfClass:[NSString class]] ? [NSURL URLWithString:message[@"url"]] : nil;
    NSString *method = message[@"method"];
    NSDictionary *headers = message[@"headers"];
    if (!isWebURL(url) || ![method isKindOfClass:[NSString class]] || ![headers isKindOfClass:[NSDictionary class]]) {
        reply(@{ @"error": @"This address can't be used" });
        return;
    }

    NSMutableURLRequest *request = [NSMutableURLRequest requestWithURL:url];
    request.HTTPMethod = method;
    request.HTTPShouldHandleCookies = NO;
    for (NSString *name in headers) [request setValue:[headers[name] description] forHTTPHeaderField:name];
    if ([message[@"body"] isKindOfClass:[NSString class]])
        request.HTTPBody = [[NSData alloc] initWithBase64EncodedString:message[@"body"] options:0];

    [[self.session dataTaskWithRequest:request completionHandler:^(NSData *data, NSURLResponse *response, NSError *error) {
        if (error) {
            NSString *text = error.localizedDescription;
            if (error.code == NSURLErrorAppTransportSecurityRequiresSecureConnection)
                text = @"Nextpad++ only allows plain http:// for servers on this Mac (localhost). Use https:// for other servers.";
            reply(@{ @"error": text });
            return;
        }
        if (data.length > kMaxResponseBytes) {
            reply(@{ @"error": @"The response is too large to show (over 50 MB)" });
            return;
        }
        NSHTTPURLResponse *http = (NSHTTPURLResponse *)response;
        NSMutableDictionary *received = [NSMutableDictionary dictionary];
        [http.allHeaderFields enumerateKeysAndObjectsUsingBlock:^(id name, id value, BOOL *stop) {
            received[[name description].lowercaseString] = [value description];
        }];
        reply(@{ @"status": @(http.statusCode), @"headers": received, @"url": http.URL.absoluteString ?: @"",
                 @"body": [data base64EncodedStringWithOptions:0] ?: @"" });
    }] resume];
}

// Credentials can be in any header, so none follow a redirect to another site.
- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task
    willPerformHTTPRedirection:(NSHTTPURLResponse *)response newRequest:(NSURLRequest *)request
    completionHandler:(void (^)(NSURLRequest *))completionHandler
{
    if (!isWebURL(request.URL)) {
        completionHandler(nil);
        return;
    }
    if (sameOrigin(task.currentRequest.URL, request.URL) && sameOrigin(task.originalRequest.URL, request.URL)) {
        completionHandler(request);
        return;
    }
    NSMutableURLRequest *stripped = [request mutableCopy];
    NSSet *safe = [NSSet setWithArray:@[@"accept", @"accept-language", @"content-type", @"content-length", @"user-agent"]];
    for (NSString *name in request.allHTTPHeaderFields) {
        if (![safe containsObject:name.lowercaseString]) [stripped setValue:nil forHTTPHeaderField:name];
    }
    completionHandler(stripped);
}

@end

static void ensureContentView()
{
    if (sContentView) return;
    sContentView = [[SwaggerPanelView alloc] initWithFrame:NSMakeRect(0, 0, 600, 700)];
    sContentView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;

    sController = [[SwaggerPanelController alloc] init];
    NSString *dir = resourcesDir();
    sController.indexURL = [NSURL fileURLWithPath:[dir stringByAppendingPathComponent:@"index.html"]];

    WKWebViewConfiguration *cfg = [[WKWebViewConfiguration alloc] init];
    cfg.websiteDataStore = [WKWebsiteDataStore nonPersistentDataStore];
    [cfg.userContentController addScriptMessageHandlerWithReply:sController
                                                   contentWorld:[WKContentWorld pageWorld] name:@"swaggerPanel"];
    sWebView = [[WKWebView alloc] initWithFrame:sContentView.bounds configuration:cfg];
    sWebView.autoresizingMask = NSViewWidthSizable | NSViewHeightSizable;
    sWebView.navigationDelegate = sController;
    sWebView.UIDelegate = sController;
    [sContentView addSubview:sWebView];

    [sWebView loadFileURL:sController.indexURL allowingReadAccessToURL:[NSURL fileURLWithPath:dir]];
}

static void ensureFloatingPanel()
{
    if (sFloatingPanel) return;
    sFloatingPanel = [[NSPanel alloc] initWithContentRect:NSMakeRect(200, 200, 700, 800)
        styleMask:NSWindowStyleMaskTitled | NSWindowStyleMaskClosable | NSWindowStyleMaskResizable | NSWindowStyleMaskUtilityWindow
        backing:NSBackingStoreBuffered defer:NO];
    sFloatingPanel.title = @"Swagger Panel";
    sFloatingPanel.hidesOnDeactivate = NO;
    sFloatingPanel.releasedWhenClosed = NO;
    sContentView.frame = sFloatingPanel.contentView.bounds;
    [sFloatingPanel.contentView addSubview:sContentView];
}

static void callPage(NSString *function, id argument)
{
    NSData *json = [NSJSONSerialization dataWithJSONObject:@[argument] options:0 error:nil];
    NSString *arr = [[NSString alloc] initWithData:json encoding:NSUTF8StringEncoding];
    [sWebView evaluateJavaScript:[NSString stringWithFormat:@"window.%@(%@[0])", function, arr] completionHandler:nil];
}

// The host doesn't say when a tab is closed, so check which ones still exist.
static void forgetClosedDocs()
{
    size_t before = sOpenDocs.size();
    sOpenDocs.erase(std::remove_if(sOpenDocs.begin(), sOpenDocs.end(), [](const OpenDoc &doc) {
        return npp(NPPM_GETPOSFROMBUFFERID, (uintptr_t)doc.buffer, 0) == -1;
    }), sOpenDocs.end());
    if (sOpenDocs.size() == before) return;

    NSMutableArray *open = [NSMutableArray array];
    for (const OpenDoc &doc : sOpenDocs) [open addObject:[NSString stringWithUTF8String:doc.docId.c_str()]];
    callPage(@"keepDocs", open);
}

// Push the current document into the page.
static void renderNow(BOOL fresh)
{
    if (sShutdown || !sWebView || !sPageLoaded || !panelIsShown()) return;
    @autoreleasepool {
        std::string text = getDocumentText();
        NSString *s = [[NSString alloc] initWithBytes:text.data() length:text.size() encoding:NSUTF8StringEncoding];
        NSString *path = currentPath();
        NSString *docId = currentDocId(path);

        intptr_t buffer = npp(NPPM_GETCURRENTBUFFERID);
        std::string key = docId.UTF8String;
        BOOL known = std::any_of(sOpenDocs.begin(), sOpenDocs.end(), [&](const OpenDoc &d) { return d.docId == key; });
        if (!known) sOpenDocs.push_back({ buffer, key });
        forgetClosedDocs();

        callPage(@"renderSpec", @{ @"text": s ?: @"", @"doc": docId, @"path": path,
                                   @"epoch": @(sFileEpoch), @"fresh": @(fresh) });
    }
}

// Debounced render — typing shouldn't re-read the spec on every keystroke.
static void scheduleRender(int delayMs)
{
    uint64_t gen = ++sRenderGeneration;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)delayMs * NSEC_PER_MSEC),
                   dispatch_get_main_queue(), ^{
        if (gen == sRenderGeneration) renderNow();
    });
}

// ── Commands ────────────────────────────────────────────────────────────

static void togglePanel()
{
    ensureContentView();

    if (sPanelHandle == 0 && sFloatingPanel == nil) {
        sPanelHandle = npp(NPPM_DMM_REGISTERPANEL, (uintptr_t)(__bridge void *)sContentView,
                           (intptr_t)"Swagger Panel");
        if (sPanelHandle <= 0) {
            sPanelHandle = 0;
            ensureFloatingPanel();
        } else {
            NppPanelInfo info = { "NppSwaggerPanel", 0 };
            npp(NPPM_DMM_SETPANELINFO, (uintptr_t)sPanelHandle, (intptr_t)&info);
        }
    }

    BOOL show = !panelIsShown();
    if (sPanelHandle > 0) npp(show ? NPPM_DMM_SHOWPANEL : NPPM_DMM_HIDEPANEL, (uintptr_t)sPanelHandle, 0);
    else if (show) [sFloatingPanel orderFront:nil];
    else [sFloatingPanel orderOut:nil];

    updateMenuCheck();
    if (show) scheduleRender(50);
}

// Also re-reads the files the spec refers to.
static void refreshPanel()
{
    ++sFileEpoch;
    if (!panelIsShown()) togglePanel();
    else renderNow(YES);
}

static void showAbout()
{
    NSAlert *a = [[NSAlert alloc] init];
    a.messageText = @"Swagger Panel";
    a.informativeText = @"Shows the current Swagger 2.0 / OpenAPI 3.x file (YAML or JSON) "
                        @"as interactive Swagger UI in a side panel.\n\n"
                        @"Toggle: Ctrl+Alt+Shift+W\n\n"
                        @"ver. " SWAGGER_PANEL_VERSION_STR "\n"
                        @"By chandu5884 (Swagger UI by SmartBear, js-yaml by nodeca).";
    [a runModal];
}

// ── Exports ─────────────────────────────────────────────────────────────

extern "C" NPP_EXPORT void setInfo(NppData data)
{
    nppData = data;

    strlcpy(funcItem[0]._itemName, "Toggle Swagger Panel", NPP_MENU_ITEM_SIZE);
    funcItem[0]._pFunc = togglePanel;
    funcItem[0]._init2Check = false;
    funcItem[0]._pShKey = &skToggle;

    strlcpy(funcItem[1]._itemName, "Refresh", NPP_MENU_ITEM_SIZE);
    funcItem[1]._pFunc = refreshPanel;
    funcItem[1]._init2Check = false;
    funcItem[1]._pShKey = nullptr;

    strlcpy(funcItem[2]._itemName, "-", NPP_MENU_ITEM_SIZE);
    funcItem[2]._pFunc = nullptr;
    funcItem[2]._init2Check = false;
    funcItem[2]._pShKey = nullptr;

    strlcpy(funcItem[3]._itemName, "About", NPP_MENU_ITEM_SIZE);
    funcItem[3]._pFunc = showAbout;
    funcItem[3]._init2Check = false;
    funcItem[3]._pShKey = nullptr;
}

extern "C" NPP_EXPORT const char *getName()
{
    return PLUGIN_NAME;
}

extern "C" NPP_EXPORT FuncItem *getFuncsArray(int *nbF)
{
    *nbF = NB_FUNC;
    return funcItem;
}

extern "C" NPP_EXPORT void beNotified(SCNotification *notifyCode)
{
    switch (notifyCode->nmhdr.code) {
        case NPPN_TBMODIFICATION:
            // The host loads toolbar.png, or toolbar_dark.png in dark mode.
            npp(NPPM_ADDTOOLBARICON_FORDARKMODE, (uintptr_t)funcItem[0]._cmdID, (intptr_t)"toolbar.png");
            break;
        case NPPN_BUFFERACTIVATED:
            if (sContentView) scheduleRender(50);
            break;
        case NPPN_FILESAVED:
            ++sFileEpoch;
            if (sContentView) scheduleRender(50);
            break;
        case SCN_MODIFIED:
            if (sContentView && (notifyCode->modificationType & (SC_MOD_INSERTTEXT | SC_MOD_DELETETEXT)))
                scheduleRender(600);
            break;
        case NPPN_SHUTDOWN:
            sShutdown = YES;
            if (sPanelHandle > 0) npp(NPPM_DMM_UNREGISTERPANEL, (uintptr_t)sPanelHandle, 0);
            sPanelHandle = 0;
            break;
        default:
            break;
    }
}

extern "C" NPP_EXPORT intptr_t messageProc(uint32_t /*msg*/, uintptr_t /*wParam*/, intptr_t /*lParam*/)
{
    return 1;
}
