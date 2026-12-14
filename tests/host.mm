// A stand-in for Nextpad++: loads the built plugin, shows its panel in an
// off-screen window and drives the real page in WebKit. See run.sh.
#include "NppPluginInterfaceMac.h"
#include "Scintilla.h"
#import <Cocoa/Cocoa.h>
#import <WebKit/WebKit.h>
#include <dlfcn.h>
#include <objc/runtime.h>
#include <string>
#include <vector>

struct Buffer { intptr_t id; std::string path, text; };
static std::vector<Buffer> gBuffers;
static intptr_t gActive = 0;
static NSWindow *gWindow;
static NSView *gPanel;
static int gCheck = -1, gPanelCommand = -1;
static std::string gIcon, gModule;
static long gCaretLine = -1;
static int gPassed = 0, gFailed = 0;
typedef struct { const char *moduleName; int32_t cmdIndex; } PanelInfo;

static Buffer *active() { for (auto &b : gBuffers) if (b.id == gActive) return &b; return nullptr; }

static intptr_t sendMessage(uintptr_t handle, uint32_t msg, uintptr_t w, intptr_t l)
{
    Buffer *b = active();
    if (handle != 1) switch (msg) {
        case SCI_GETLENGTH: return b ? (intptr_t)b->text.size() : 0;
        case SCI_GETTEXT: { size_t n = std::min((size_t)w, b->text.size()); memcpy((char *)l, b->text.data(), n); ((char *)l)[n] = 0; return (intptr_t)n; }
        case SCI_GETLINECOUNT: return 1 + std::count(b->text.begin(), b->text.end(), '\n');
        case SCI_GOTOLINE: gCaretLine = (long)w; return 0;
        default: return 0;
    }
    switch (msg) {
        case NPPM_GETCURRENTSCINTILLA: *(int *)l = 0; return 1;
        case NPPM_GETCURRENTBUFFERID: return gActive;
        case NPPM_GETPOSFROMBUFFERID: for (auto &x : gBuffers) if (x.id == (intptr_t)w) return 0; return -1;
        case NPPM_GETFULLCURRENTPATH: strlcpy((char *)l, b ? b->path.c_str() : "", 1024); return 0;
        case NPPM_SETMENUITEMCHECK: gCheck = (int)l; return 0;
        case NPPM_ADDTOOLBARICON_FORDARKMODE: gIcon = (const char *)l; return 1;
        case NPPM_DMM_REGISTERPANEL: gPanel = (__bridge NSView *)(void *)w; return 7;
        case NPPM_DMM_SHOWPANEL: gPanel.frame = gWindow.contentView.bounds; [gWindow.contentView addSubview:gPanel]; return 1;
        case NPPM_DMM_HIDEPANEL: [gPanel removeFromSuperview]; return 1;
        case NPPMSG + 505: gModule = ((PanelInfo *)l)->moduleName; gPanelCommand = ((PanelInfo *)l)->cmdIndex; return 1;
    }
    return 0;
}

static void (*notify)(SCNotification *);
static void send(unsigned code, int mod = 0) { SCNotification n = {}; n.nmhdr.code = code; n.modificationType = mod; notify(&n); }
static void pump(double s) { [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:s]]; }

static void open(intptr_t id, NSString *path, NSString *text = nil)
{
    if (!text) text = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    gBuffers.push_back({ id, path.UTF8String, text.UTF8String });
    gActive = id;
    send(NPPN_BUFFERACTIVATED);
}
static void activate(intptr_t id) { gActive = id; send(NPPN_BUFFERACTIVATED); pump(0.5); }
static void closeTab(intptr_t id) { gBuffers.erase(std::remove_if(gBuffers.begin(), gBuffers.end(), [=](Buffer &b) { return b.id == id; }), gBuffers.end()); }
static void edit(const char *from, const char *to)
{
    std::string &t = active()->text;
    size_t i = t.find(from);
    if (i == std::string::npos) { printf("BAD TEST: no '%s'\n", from); exit(2); }
    t.replace(i, strlen(from), to);
    send(SCN_MODIFIED, SC_MOD_INSERTTEXT);
}

static WKWebView *web() { return (WKWebView *)gPanel.subviews.firstObject; }

// Runs the body of an async function in the page and returns its result as text.
static NSString *js(NSString *body)
{
    __block NSString *out = nil; __block BOOL done = NO;
    [web() callAsyncJavaScript:body arguments:@{} inFrame:nil inContentWorld:[WKContentWorld pageWorld]
             completionHandler:^(id r, NSError *e) {
        out = e ? [@"ERROR " stringByAppendingString:e.userInfo[@"WKJavaScriptExceptionMessage"] ?: e.localizedDescription] : [r description] ?: @"";
        done = YES;
    }];
    NSDate *limit = [NSDate dateWithTimeIntervalSinceNow:20];
    while (!done && limit.timeIntervalSinceNow > 0) pump(0.02);
    return out ?: @"TIMEOUT";
}

static void check(BOOL ok, NSString *name, NSString *detail = @"")
{
    ok ? ++gPassed : ++gFailed;
    printf("%s  %s%s%s\n", ok ? "ok  " : "FAIL", name.UTF8String, ok ? "" : "\n        got: ", ok ? "" : [detail substringToIndex:MIN(detail.length, 700u)].UTF8String);
}
// Waits for a page expression to become true.
static void expect(NSString *name, NSString *expr, NSString *show = @"document.body.innerText")
{
    NSString *r = @"";
    for (int i = 0; i < 60; i++) {
        r = js([NSString stringWithFormat:@"return !!(%@)", expr]);
        if ([r isEqual:@"1"]) break;
        pump(0.1);
    }
    BOOL ok = [r isEqual:@"1"];
    check(ok, name, ok ? @"" : [NSString stringWithFormat:@"%@ | %@", r, js([NSString stringWithFormat:@"return String(%@)", show])]);
}
static void expectJS(NSString *name, NSString *body, NSString *contains)
{
    NSString *r = js(body);
    check([r containsString:contains], name, r);
}

static NSString *const HELPERS = @R"JS(
  window.doc = () => [...document.querySelectorAll('#docs > div')].find(d => !d.hidden);
  window.q = s => doc() && doc().querySelector(s);
  window.txt = () => doc() ? doc().innerText : '';
  window.op = name => [...doc().querySelectorAll('.opblock')].find(o => o.innerText.includes(name));
  window.setValue = (el, v) => {
    Object.getOwnPropertyDescriptor(Object.getPrototypeOf(el), 'value').set.call(el, v);
    el.dispatchEvent(new Event('input', { bubbles: true })); el.dispatchEvent(new Event('change', { bubbles: true }));
  };
  window.until = async f => { for (let i = 0; i < 80; i++) { const r = f(); if (r) return r; await new Promise(x => setTimeout(x, 50)); } throw new Error('never: ' + f); };
  window.errors = []; window.addEventListener('error', e => errors.push(e.message)); window.addEventListener('unhandledrejection', e => errors.push(String(e.reason)));
)JS";

int main(int argc, const char **argv)
{
  @autoreleasepool {
    setvbuf(stdout, nullptr, _IONBF, 0);
    NSString *fixtures = [NSString stringWithUTF8String:argv[2]];
    NSString *work = [NSString stringWithUTF8String:argv[3]];
    [NSApplication sharedApplication];
    NSApp.activationPolicy = NSApplicationActivationPolicyAccessory;
    gWindow = [[NSWindow alloc] initWithContentRect:NSMakeRect(-5000, -5000, 800, 600) styleMask:NSWindowStyleMaskBorderless backing:NSBackingStoreBuffered defer:NO];
    gWindow.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
    [gWindow orderFrontRegardless];

    void *lib = dlopen(argv[1], RTLD_NOW);
    if (!lib) { printf("dlopen: %s\n", dlerror()); return 2; }
    auto setInfo = (void (*)(NppData))dlsym(lib, "setInfo");
    auto funcs = (FuncItem *(*)(int *))dlsym(lib, "getFuncsArray");
    notify = (void (*)(SCNotification *))dlsym(lib, "beNotified");
    NppData d = {}; d._nppHandle = 1; d._scintillaMainHandle = 2; d._scintillaSecondHandle = 3; d._sendMessage = sendMessage;
    setInfo(d);
    int n; FuncItem *f = funcs(&n);
    for (int i = 0; i < n; i++) f[i]._cmdID = f[i]._pFunc ? 22000 + i : 0;

    send(NPPN_READY); send(NPPN_TBMODIFICATION);
    check(gIcon == "toolbar.png", @"registers a toolbar button");

    // ── Showing a spec ──
    NSString *pets = [fixtures stringByAppendingPathComponent:@"petstore.yaml"];
    open(100, pets);
    f[0]._pFunc();
    check(gModule == "NppSwaggerPanel" && gPanelCommand == 0, @"asks the host to reopen the panel at launch");
    for (int i = 0; i < 100 && ![js(@"return typeof window.renderSpec") isEqual:@"function"]; i++) pump(0.1);
    js(HELPERS);
    expect(@"shows the spec", @"txt().includes('Pet API') && txt().includes('List pets')");
    check(gCheck == 1, @"ticks the menu item when shown");
    expect(@"reports no problems for a valid spec", @"document.getElementById('issues').hidden");
    expect(@"does not show the stand-in address", @"!txt().includes('nextpad-local')");

    // ── State while typing ──
    js(@"op('List pets').querySelector('.opblock-summary-control').click()");
    expect(@"endpoint opens", @"op('List pets').classList.contains('is-open')");
    js(@"q('.btn.authorize').click(); const i = await until(() => q('.auth-container input')); setValue(i, 'secret123'); (await until(() => q('.auth-btn-wrapper .authorize'))).click(); (await until(() => q('.close-modal'))).click()");
    expect(@"authorization is accepted", @"q('.btn.authorize').classList.contains('locked')", @"q('.btn.authorize').outerHTML");
    js(@"window.scrollTo(0, 150)");
    NSString *before = js(@"return window.scrollY");
    edit("summary: List pets", "summary: List all pets");
    expect(@"edits appear", @"txt().includes('List all pets')");
    expect(@"open endpoint stays open after an edit", @"op('List all pets').classList.contains('is-open')");
    expect(@"authorization survives an edit", @"q('.btn.authorize').classList.contains('locked')", @"q('.btn.authorize').outerHTML");
    pump(1);
    check([js(@"return window.scrollY") isEqual:before] && before.intValue > 0, @"scroll position survives an edit", [NSString stringWithFormat:@"%@ -> %@", before, js(@"return window.scrollY")]);

    // ── Syntax errors ──
    edit("  version: \"1.0\"", "  version: [\"1.0\"");
    expect(@"syntax error is shown with its line", @"/Syntax error: showing the last valid version/.test(issues.innerText) && /Line \\d+/.test(issues.innerText)", @"issues.innerText");
    expect(@"last valid version stays visible", @"op('List all pets').classList.contains('is-open')");
    edit("  version: [\"1.0\"", "  version: \"1.0\"");
    expect(@"error clears once fixed", @"issues.hidden");

    // ── Try it out ──
    js(@"const o = op('List all pets'); o.querySelector('.try-out__btn').click(); (await until(() => o.querySelector('.execute'))).click()");
    expect(@"Try it out works without CORS", @"op('List all pets').innerText.includes('\"method\": \"GET\"')", @"op('List all pets').innerText");
    expect(@"Try it out sends the authorization", @"op('List all pets').innerText.includes('\"x-api-key\": \"secret123\"')", @"op('List all pets').innerText");
    // Answers the dialog in code, so that none appears on the screen.
    NSString *saved = [work stringByAppendingString:@"-download.json"];
    [@"old" writeToFile:saved atomically:YES encoding:NSUTF8StringEncoding error:nil];
    Method make = class_getClassMethod([NSSavePanel class], @selector(savePanel));
    Method run = class_getInstanceMethod([NSSavePanel class], @selector(runModal));
    Method chosen = class_getInstanceMethod([NSSavePanel class], @selector(URL));
    IMP realMake = method_getImplementation(make), realRun = method_getImplementation(run), realChosen = method_getImplementation(chosen);
    for (NSString *mode in @[@"missing", @"broken", @"cancelled", @"accepted"]) {
        __block BOOL asked = NO;
        method_setImplementation(make, [mode isEqual:@"missing"] ? imp_implementationWithBlock(^id(id _) { asked = YES; return nil; }) : realMake);
        method_setImplementation(run, imp_implementationWithBlock(^NSModalResponse(id _) {
            asked = YES;
            if ([mode isEqual:@"broken"]) [NSException raise:NSInternalInconsistencyException format:@"no dialog"];
            return [mode isEqual:@"accepted"] ? NSModalResponseOK : NSModalResponseCancel;
        }));
        method_setImplementation(chosen, imp_implementationWithBlock(^NSURL *(id _) { return [NSURL fileURLWithPath:saved]; }));
        js(@"op('List all pets').querySelector('.download-contents').click()");
        for (int i = 0; i < 40 && !asked; i++) pump(0.1);
        pump(1);
        check(asked, [NSString stringWithFormat:@"Download: %@ dialog is handled", mode]);
    }
    method_setImplementation(make, realMake); method_setImplementation(run, realRun); method_setImplementation(chosen, realChosen);
    NSString *content = [NSString stringWithContentsOfFile:saved encoding:NSUTF8StringEncoding error:nil];
    check([content containsString:@"\"method\""], @"Download saves the response", content ?: @"no file");
    js(@"const o = op('Add a pet'); o.querySelector('.opblock-summary-control').click(); (await until(() => o.querySelector('.try-out__btn'))).click(); const t = await until(() => o.querySelector('textarea')); setValue(t, '{\"name\":\"Žofie\"}'); await new Promise(r => setTimeout(r, 400)); o.querySelector('.execute').click()");
    expect(@"Try it out sends a body", @"op('Add a pet').innerText.includes('\"method\": \"POST\"') && op('Add a pet').innerText.includes('name')", @"op('Add a pet').innerText");
    edit("summary: Add a pet", "summary: Add one pet");
    expect(@"response stays visible after an edit", @"op('Add one pet').innerText.includes('\"method\": \"POST\"')", @"op('Add one pet').innerText");

    // ── Jump to source ──
    js(@"op('Add one pet').querySelector('.jump').click()");
    pump(0.3);
    std::string t = active()->text; long want = std::count(t.begin(), t.begin() + t.find("    post:"), '\n');
    check(gCaretLine == want, @"Source goes to the endpoint", [NSString stringWithFormat:@"%ld, wanted %ld", gCaretLine, want]);
    edit("openapi:", "# a\n# b\nopenapi:");
    pump(1.2);
    js(@"op('Add one pet').querySelector('.jump').click()"); pump(0.3);
    check(gCaretLine == want + 2, @"Source follows the endpoint when lines are added above", [NSString stringWithFormat:@"%ld, wanted %ld", gCaretLine, want + 2]);
    expect(@"clicking Source does not collapse the endpoint", @"op('Add one pet').classList.contains('is-open')");

    // ── Problems ──
    edit("$ref: '#/components/schemas/Pet' }\n    post", "$ref: '#/components/schemas/Gone' }\n    post");
    expect(@"broken reference is listed", @"/1 problem/.test(issues.innerText)", @"issues.innerText");
    js(@"issues.querySelector('li button').click()"); pump(0.3);
    t = active()->text; want = std::count(t.begin(), t.begin() + t.find("Gone"), '\n');
    check(gCaretLine == want, @"clicking a problem goes to its line", [NSString stringWithFormat:@"%ld, wanted %ld", gCaretLine, want]);

    // ── Tabs ──
    open(200, @"", @"swagger: \"2.0\"\ninfo: { title: Old API, version: \"1\" }\nsecurityDefinitions: { key: { type: apiKey, in: header, name: X-Api-Key } }\nsecurity: [{ key: [] }]\npaths: { /old: { get: { summary: Old one, responses: { 200: { description: ok } } } } }\n");
    expect(@"Swagger 2.0 works, in an unsaved tab", @"txt().includes('Old API') && txt().includes('Old one') && !txt().includes('Pet API')");
    expect(@"authorization is not shared between tabs", @"q('.btn.authorize').classList.contains('unlocked')", @"q('.btn.authorize').outerHTML");
    js(@"op('Old one').querySelector('.opblock-summary-control').click(); const b = await until(() => q('.try-out__btn')); b.click(); (await until(() => q('.execute'))).click()");
    expect(@"a spec without a server explains itself", @"txt().includes('no full server address')");
    activate(100);
    expect(@"returning to a tab keeps its state", @"txt().includes('Pet API') && op('Add one pet').classList.contains('is-open') && q('.btn.authorize').classList.contains('locked')");
    activate(200); closeTab(100); activate(200);
    expect(@"closing a tab forgets its state", @"document.querySelectorAll('#docs > div').length === 1", @"document.querySelectorAll('#docs > div').length");
    open(201, @"", @"just: notes\n");
    expect(@"other files get a message", @"!doc() && document.getElementById('msg').innerText.includes('not a Swagger')");

    // ── Files split across folders ──
    for (NSString *name in @[@"api.yaml", @"api31.yaml"]) {
        [[NSFileManager defaultManager] removeItemAtPath:work error:nil];
        [[NSFileManager defaultManager] copyItemAtPath:fixtures toPath:work error:nil];
        open([name isEqual:@"api.yaml"] ? 300 : 301, [work stringByAppendingPathComponent:[@"multi/" stringByAppendingString:name]]);
        NSString *v = [name isEqual:@"api.yaml"] ? @"3.0: " : @"3.1: ";
        expect([v stringByAppendingString:@"endpoint from another file appears"], @"txt().includes('List users')");
        pump(0.3);   // Swagger UI ignores clicks in the instant it first draws
        js(@"op('List users').querySelector('.opblock-summary-control').click()");
        expect([v stringByAppendingString:@"nested reference from another file loads"], @"txt().includes('from-user-file')");
        js(@"op('/secret').querySelector('.opblock-summary-control').click()"); pump(1.5);
        expect([v stringByAppendingString:@"file outside the spec's folder is refused"], @"!txt().includes('TOP-SECRET') && txt().includes('outside')");
        NSString *user = [work stringByAppendingPathComponent:@"multi/schemas/user.yaml"];
        [@"type: object\nproperties:\n  nickname: { type: string, example: changed-on-disk }\n" writeToFile:user atomically:YES encoding:NSUTF8StringEncoding error:nil];
        send(NPPN_FILESAVED);
        expect([v stringByAppendingString:@"saving a referenced file updates the panel"], @"txt().includes('changed-on-disk')");
        expect([v stringByAppendingString:@"and keeps endpoints open"], @"op('List users').classList.contains('is-open')");
    }

    // ── Uploading a file ──
    NSString *upload = [work stringByAppendingString:@"-upload.txt"];
    [@"hello-from-disk" writeToFile:upload atomically:YES encoding:NSUTF8StringEncoding error:nil];
    open(350, @"", @"openapi: 3.0.3\ninfo: { title: Upload, version: \"1\" }\nservers: [{ url: \"http://localhost:8941\" }]\npaths: { /up: { post: { summary: Send file, requestBody: { content: { multipart/form-data: { schema: { type: object, properties: { doc: { type: string, format: binary } } } } } }, responses: { 200: { description: ok } } } } }\n");
    expect(@"upload spec is shown", @"txt().includes('Send file')"); pump(0.3);
    js(@"const o = op('Send file'); o.querySelector('.opblock-summary-control').click(); (await until(() => o.querySelector('.try-out__btn'))).click(); await until(() => o.querySelector('input[type=file]'))");
    Method runOpen = class_getInstanceMethod([NSOpenPanel class], @selector(runModal)), urls = class_getInstanceMethod([NSOpenPanel class], @selector(URLs));
    IMP realOpen = method_getImplementation(runOpen), realUrls = method_getImplementation(urls);
    for (NSString *mode in @[@"broken", @"cancelled", @"accepted"]) {
        __block BOOL asked = NO;
        IMP answer = imp_implementationWithBlock(^NSModalResponse(id _) {
            asked = YES;
            if ([mode isEqual:@"broken"]) [NSException raise:NSInternalInconsistencyException format:@"no dialog"];
            return [mode isEqual:@"accepted"] ? NSModalResponseOK : NSModalResponseCancel;
        });
        method_setImplementation(runOpen, answer);
        method_setImplementation(urls, imp_implementationWithBlock(^NSArray *(id _) { return @[[NSURL fileURLWithPath:upload]]; }));
        js(@"op('Send file').querySelector('input[type=file]').click()");
        for (int i = 0; i < 40 && !asked; i++) pump(0.1);
        pump(0.5);
        check(asked, [NSString stringWithFormat:@"Upload: %@ dialog is handled", mode]);
    }
    method_setImplementation(runOpen, realOpen); method_setImplementation(urls, realUrls);
    js(@"op('Send file').querySelector('.execute').click()");
    expect(@"the chosen file is sent", @"op('Send file').innerText.includes('hello-from-disk') && op('Send file').innerText.includes('upload.txt')", @"op('Send file').innerText");

    // ── Copy buttons, with a private clipboard in place of the user's ──
    NSPasteboard *board = [NSPasteboard pasteboardWithUniqueName];
    Method named = class_getClassMethod([NSPasteboard class], @selector(pasteboardWithName:)), general = class_getClassMethod([NSPasteboard class], @selector(generalPasteboard));
    IMP realNamed = method_getImplementation(named), realGeneral = method_getImplementation(general);
    NSInteger before2 = NSPasteboard.generalPasteboard.changeCount;
    method_setImplementation(named, imp_implementationWithBlock(^id(id _, NSString *name) { return board; }));
    method_setImplementation(general, imp_implementationWithBlock(^id(id _) { return board; }));
    js(@"op('Send file').querySelector('.curl-command .copy-to-clipboard button').click()");
    for (int i = 0; i < 50 && ![board stringForType:NSPasteboardTypeString]; i++) pump(0.1);
    NSString *copied = [board stringForType:NSPasteboardTypeString];
    method_setImplementation(named, realNamed); method_setImplementation(general, realGeneral);
    check([copied containsString:@"curl"], @"the curl copy button copies", copied ?: @"nothing");
    check(NSPasteboard.generalPasteboard.changeCount == before2, @"the real clipboard is untouched by this test");
    [board releaseGlobally];

    // ── A public API, only when asked: LIVE=1 tests/run.sh ──
    if (getenv("LIVE")) {
        open(360, @"", @"openapi: 3.0.3\ninfo: { title: Live, version: \"1\" }\nservers: [{ url: \"https://httpbin.org\" }]\npaths: { /json: { get: { summary: Inventory, responses: { 200: { description: ok } } } } }\n");
        expect(@"live spec is shown", @"txt().includes('Inventory')"); pump(0.3);
        js(@"const o = op('Inventory'); o.querySelector('.opblock-summary-control').click(); (await until(() => o.querySelector('.try-out__btn'))).click(); (await until(() => o.querySelector('.execute'))).click()");
        expect(@"a real https API answers", @"op('Inventory').innerText.includes('slideshow')", @"op('Inventory').innerText");
    }

    activate(301);

    // ── The request bridge ──
    expectJS(@"GET keeps custom and Cookie headers", @"const r = await fetch('http://localhost:8941/x?a=1', { headers: { 'X-A': 'b', Cookie: 'c=d' } }); return await r.text()", @"\"cookie\": \"c=d\"");
    expectJS(@"redirect to another site drops credentials", @"const r = await fetch('http://localhost:8941/away', { headers: { 'X-Api-Key': 'SECRET', Authorization: 'SECRET' } }); const t = await r.text(); return t.includes('8942') && !t.includes('SECRET') ? 'good' : t", @"good");
    expectJS(@"redirect on the same site keeps them", @"return await (await fetch('http://localhost:8941/near', { headers: { 'X-Api-Key': 'SECRET' } })).text()", @"SECRET");
    expectJS(@"redirect to a file returns no file content", @"return (await fetch('http://localhost:8941/to-file').then(r => r.text(), () => '')).includes('localhost') ? 'leaked' : 'good'", @"good");
    expectJS(@"cookies are not remembered", @"await fetch('http://localhost:8941/cookie'); return (await (await fetch('http://localhost:8941/x')).text()).includes('kept') ? 'kept' : 'good'", @"good");
    expectJS(@"204 and 404", @"return (await fetch('http://localhost:8941/empty')).status + ' ' + (await fetch('http://localhost:8941/missing')).status", @"204 404");
    expectJS(@"binary responses arrive intact", @"const b = new Uint8Array(await (await fetch('http://localhost:8941/binary')).arrayBuffer()); return b.length + ' ' + b.every((x, i) => x === i)", @"256 true");
    expectJS(@"file uploads", @"const f = new FormData(); f.append('a', new Blob(['hello']), 'h.txt'); return await (await fetch('http://localhost:8941/x', { method: 'POST', headers: { 'Content-Type': 'multipart/form-data' }, body: f })).text()", @"boundary=");
    expectJS(@"unreachable server gives a reason", @"return await fetch('http://localhost:9').then(() => 'no', e => e.message)", @"connect");
    expectJS(@"plain http to other hosts is explained", @"return await fetch('http://example.com/').then(() => 'no', e => e.message)", @"localhost");
    expectJS(@"file addresses are refused", @"return await fetch('file:///etc/hosts').then(() => 'no', e => e.message)", @"Can't load");
    expectJS(@"reading outside the spec's folder is refused", @"return JSON.stringify(await PanelBridge.post({ type: 'readFile', path: '/Library/Preferences/x.json' }))", @"outside");
    expectJS(@"traversal is refused", [NSString stringWithFormat:@"return JSON.stringify(await PanelBridge.post({ type: 'readFile', path: '%@/multi/../outside.yaml' }))", work], @"outside");
    [[NSFileManager defaultManager] createSymbolicLinkAtPath:[work stringByAppendingPathComponent:@"multi/link.yaml"] withDestinationPath:[work stringByAppendingPathComponent:@"outside.yaml"] error:nil];
    expectJS(@"a link to outside is refused", [NSString stringWithFormat:@"return JSON.stringify(await PanelBridge.post({ type: 'readFile', path: '%@/multi/link.yaml' }))", work], @"outside");
    [[NSFileManager defaultManager] createDirectoryAtPath:[work stringByAppendingPathComponent:@".git"] withIntermediateDirectories:YES attributes:nil error:nil];
    expectJS(@"a Git repository is allowed as a whole", [NSString stringWithFormat:@"return JSON.stringify(await PanelBridge.post({ type: 'readFile', path: '%@/outside.yaml' }))", work], @"\"status\":200");

    // ── Hostile specs ──
    open(400, @"", @"openapi: 3.0.3\ninfo:\n  title: Evil\n  version: \"1\"\n  description: \"<img src=x onerror='window.pwned=1'><script>window.pwned=1</script>[x](javascript:window.pwned=1) safe text\"\npaths: { '/<b>x': { get: { operationId: '<i>', responses: { '<u>': {} } } } }\n");
    expect(@"page scripts in a spec do not run", @"txt().includes('safe text') && !window.pwned");
    js(@"const s = document.createElement('script'); s.textContent = 'window.pwned = 2'; document.body.append(s)");
    expect(@"inline scripts are blocked outright", @"!window.pwned", @"window.pwned");

    // ── Appearance and closing ──
    gWindow.appearance = [NSAppearance appearanceNamed:NSAppearanceNameDarkAqua];
    expect(@"follows dark mode", @"document.documentElement.classList.contains('dark-mode')");
    expect(@"page background is dark", @"getComputedStyle(document.body).backgroundColor === 'rgb(28, 32, 34)'", @"getComputedStyle(document.body).backgroundColor");
    gWindow.appearance = [NSAppearance appearanceNamed:NSAppearanceNameAqua];
    expect(@"and back to light", @"!document.documentElement.classList.contains('dark-mode')");
    [gPanel removeFromSuperview]; pump(0.3);
    check(gCheck == 0, @"closing with X unticks the menu item");
    f[0]._pFunc(); pump(0.5);
    check(gCheck == 1, @"toggle shows it again");
    f[1]._pFunc();
    expect(@"Refresh redraws", @"txt().includes('Evil')");
    expect(@"no uncaught page errors", @"errors.length === 0", @"errors.join('; ')");
    if (argc > 4) {   // optional: save a picture of each theme
        activate(300);
        for (NSString *look in @[@"light", @"dark"]) {
            gWindow.appearance = [NSAppearance appearanceNamed:[look isEqual:@"dark"] ? NSAppearanceNameDarkAqua : NSAppearanceNameAqua];
            NSDate *from = [NSDate date];
            expect([look stringByAppendingString:@" theme is applied for the picture"], [NSString stringWithFormat:@"document.documentElement.classList.contains('dark-mode') === %@", [look isEqual:@"dark"] ? @"true" : @"false"]);
            printf("      after %.2f s\n", -from.timeIntervalSinceNow);
            pump(1); __block BOOL done = NO;
            [web() takeSnapshotWithConfiguration:nil completionHandler:^(NSImage *i, NSError *e) {
                NSBitmapImageRep *r = [NSBitmapImageRep imageRepWithData:i.TIFFRepresentation];
                [[r representationUsingType:NSBitmapImageFileTypePNG properties:@{}] writeToFile:[NSString stringWithFormat:@"%s/%@.png", argv[4], look] atomically:YES]; done = YES; }];
            while (!done) pump(0.05);
        }
    }
    send(NPPN_SHUTDOWN); pump(0.2);
    printf("\n%d passed, %d failed\n", gPassed, gFailed);
    return gFailed ? 1 : 0;
  }
}
