// Drives the GUI with simulated mouse events, in a window that is never shown:
//  - a press on an option block selects the option under the pointer as it slides, until release;
//    off the block the last one stays
//  - one press is one host gesture, also when the window closes or hides during it
//  - host modulation keeps showing during a press, and none shows when there is none
#import <AppKit/AppKit.h>
#import <objc/runtime.h>
#include <clap/clap.h>
#include <cstdio>
#include <cstring>
#include <vector>
#include "plugin.hpp"
#include "gui/polar_gui.hpp"

using polar_clap::PolarPlugin;
namespace pc = polar_clap;

static int g_failures = 0;
#define CHECK(cond, ...) do { if (!(cond)) { ++g_failures; printf("  FAIL (line %d): ", __LINE__); printf(__VA_ARGS__); printf("\n"); } } while (0)

static int g_flushRequests = 0;
static void CLAP_ABI noop(const clap_host_t*) {}
static const clap_host_params_t kHostParams = {
    [](const clap_host_t*, clap_param_rescan_flags) {}, [](const clap_host_t*, clap_id, clap_param_clear_flags) {},
    [](const clap_host_t*) { ++g_flushRequests; }};
static const void* CLAP_ABI extension(const clap_host_t*, const char* id) { return strcmp(id, CLAP_EXT_PARAMS) ? nullptr : &kHostParams; }
static const clap_host_t kHost = {CLAP_VERSION, nullptr, "gui test", "test", "", "1.0", extension, noop, noop, noop};

struct Event { uint16_t type; clap_id id; double value; };
static std::vector<Event> drain(PolarPlugin* pl) {
    std::vector<Event> events;
    clap_output_events_t out{&events, [](const clap_output_events_t* list, const clap_event_header_t* h) {
        Event e{h->type, 0, 0};
        if (h->type == CLAP_EVENT_PARAM_VALUE) { auto* v = reinterpret_cast<const clap_event_param_value_t*>(h); e.id = v->param_id; e.value = v->value; }
        else e.id = reinterpret_cast<const clap_event_param_gesture_t*>(h)->param_id;
        static_cast<std::vector<Event>*>(list->ctx)->push_back(e);
        return true;
    }};
    pl->flushParams(nullptr, &out);
    return events;
}
// One gesture on `id`: begin, exactly these values, end.
static bool oneGesture(const std::vector<Event>& e, clap_id id, const std::vector<double>& values) {
    if (e.size() != values.size() + 2) return false;
    for (const Event& x : e) if (x.id != id) return false;
    for (size_t i = 0; i < values.size(); ++i) if (e[i + 1].type != CLAP_EVENT_PARAM_VALUE || e[i + 1].value != values[i]) return false;
    return e.front().type == CLAP_EVENT_PARAM_GESTURE_BEGIN && e.back().type == CLAP_EVENT_PARAM_GESTURE_END;
}

static NSView* control(NSView* parent, pc::ParamId id) {
    NSString* name = [NSString stringWithUTF8String:pc::kParams[id].name];
    for (NSView* v in parent.subviews.firstObject.subviews) if ([v.toolTip isEqualToString:name]) return v;
    return nil;
}
static void mouse(NSEventType type, NSView* v, NSPoint local, int clicks = 1) {
    NSEvent* e = [NSEvent mouseEventWithType:type location:[v convertPoint:local toView:nil] modifierFlags:0 timestamp:0
                                windowNumber:v.window.windowNumber context:nil eventNumber:0 clickCount:clicks pressure:1];
    if (type == NSEventTypeLeftMouseDown) [v mouseDown:e];
    else if (type == NSEventTypeLeftMouseDragged) [v mouseDragged:e];
    else [v mouseUp:e];
}
static void down(NSView* v, NSPoint p, int clicks = 1) { mouse(NSEventTypeLeftMouseDown, v, p, clicks); }
static void drag(NSView* v, NSPoint p) { mouse(NSEventTypeLeftMouseDragged, v, p); }
static void up(NSView* v, NSPoint p) { mouse(NSEventTypeLeftMouseUp, v, p); }
static float shown(NSView* v, const char* ivar) {
    return *reinterpret_cast<float*>(reinterpret_cast<char*>(v) + ivar_getOffset(class_getInstanceVariable([v class], ivar)));
}
static void tick(PolarPlugin* pl) { [(id)pl->guiState performSelector:NSSelectorFromString(@"tick:") withObject:nil]; }

static void process(PolarPlugin* pl) {
    float z[64] = {}, l[64], r[64];
    float *in[2] = {z, z}, *out[2] = {l, r};
    clap_audio_buffer_t ib{}, ob{};
    ib.data32 = in; ib.channel_count = 2; ob.data32 = out; ob.channel_count = 2;
    clap_process_t pr{};
    pr.frames_count = 64; pr.audio_inputs = &ib; pr.audio_inputs_count = 1; pr.audio_outputs = &ob; pr.audio_outputs_count = 1;
    pl->process(&pr);
}
static void modulate(PolarPlugin* pl, pc::ParamId id, double amount) {
    clap_event_param_mod_t ev{};
    ev.header = {sizeof(ev), 0, CLAP_CORE_EVENT_SPACE_ID, CLAP_EVENT_PARAM_MOD, 0};
    ev.param_id = id; ev.note_id = -1; ev.port_index = -1; ev.channel = -1; ev.key = -1; ev.amount = amount;
    pl->handleEvent(&ev.header);
    process(pl);
}

int main() {
    @autoreleasepool {
        [NSApplication sharedApplication];
        NSWindow* window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 1086, 478) styleMask:NSWindowStyleMaskBorderless
                                                         backing:NSBackingStoreBuffered defer:YES];
        window.releasedWhenClosed = NO;
        NSView* parent = window.contentView;
        clap_plugin_t* cp = PolarPlugin::create(&kHost);
        cp->init(cp);
        PolarPlugin* pl = PolarPlugin::fromClap(cp);
        cp->activate(cp, 48000, 1, 512);
        auto open = [&] { pc::gui::create(*pl); pc::gui::setParent(*pl, (const void*)parent); };
        open();
        drain(pl);

        const struct { pc::ParamId id; bool vertical; } blocks[] = {
            {pc::P_SPEED, true}, {pc::P_ALGORITHM, true}, {pc::P_LFO_WAVE, false}, {pc::P_FILTER_MODE, false}};
        for (const auto& block : blocks) {
            const pc::ParamDesc& d = pc::kParams[block.id];
            const int n = (int)(d.max - d.min) + 1;
            NSView* v = control(parent, block.id);
            CHECK(v, "%s: no control", d.name);
            if (!v) continue;
            const CGFloat W = v.bounds.size.width, H = v.bounds.size.height;
            auto at = [&](int k) { return block.vertical ? NSMakePoint(W / 2, (k + 0.5) * H / n) : NSMakePoint((k + 0.5) * W / n, H / 2); };
            auto beside = [&](int k) { NSPoint p = at(k); if (block.vertical) p.x = W + 5; else p.y = H + 5; return p; };
            auto beyond = [&](double side) { return block.vertical ? NSMakePoint(W / 2, side < 0 ? -5 : H + 5) : NSMakePoint(side < 0 ? -5 : W + 5, H / 2); };
            auto base = [&] { return (int)pl->uiBase(block.id); };
            auto unmodulated = [&] { return shown(v, "mShownBase") == pl->uiBase(block.id) && shown(v, "mShownValue") == shown(v, "mShownBase"); };

            pl->uiSetValue(block.id, (float)(n - 1));
            tick(pl); drain(pl);
            std::vector<double> sent;
            for (int k = 0; k < n; ++k) {  // forward, one option at a time, all before the release
                if (k == 0) down(v, at(k)); else drag(v, at(k));
                sent.push_back(k);
                CHECK(base() == k, "%s: pointer on option %d, selected %d", d.name, k, base());
                CHECK(unmodulated(), "%s: option %d shows modulation there is none of", d.name, k);
                tick(pl);
                CHECK(unmodulated(), "%s: option %d shows modulation after a refresh", d.name, k);
            }
            for (int k = n - 2; k >= 1; --k) { drag(v, at(k)); sent.push_back(k); CHECK(base() == k, "%s: back to option %d, selected %d", d.name, k, base()); }
            drag(v, at(n - 1)); sent.push_back(n - 1);  // a fast jump over the options between
            CHECK(base() == n - 1, "%s: jump to the last option", d.name);
            drag(v, at(n - 1)); drag(v, NSMakePoint(at(n - 1).x + 1, at(n - 1).y + 1));
            for (NSPoint p : {beside(0), beyond(-1), beyond(1)}) { drag(v, p); CHECK(base() == n - 1, "%s: off the block the last option stays, got %d", d.name, base()); }
            drag(v, at(1)); sent.push_back(1);
            CHECK(base() == 1, "%s: sliding back onto the block picks up again", d.name);
            up(v, beside(0));
            drag(v, at(0));
            CHECK(base() == 1, "%s: nothing is selected after the release", d.name);
            CHECK(oneGesture(drain(pl), block.id, sent), "%s: a slide must be one gesture with each change once", d.name);

            down(v, at(0)); up(v, at(0));
            CHECK(base() == 0 && oneGesture(drain(pl), block.id, {0}), "%s: a click selects, as one gesture", d.name);
            down(v, at(1), 1); up(v, at(1)); drain(pl);
            down(v, at(1), 2); up(v, at(1));
            CHECK(base() == 1 && oneGesture(drain(pl), block.id, {}), "%s: a double-click keeps the option (no default)", d.name);
            for (int k = 0; k < n; ++k) {  // the whole cell belongs to its option
                const double e = 0.02;
                for (double f : {e, 1 - e}) {
                    const NSPoint p = block.vertical ? NSMakePoint(W / 2, (k + f) * H / n) : NSMakePoint((k + f) * W / n, H / 2);
                    down(v, p); up(v, p);
                    CHECK(base() == k, "%s: edge of option %d selects %d", d.name, k, base());
                }
            }
            drain(pl);
        }
        printf("option blocks slide while pressed: ok\n");

        // Sliding out of one block into another changes neither.
        NSView* speed = control(parent, pc::P_SPEED);
        NSView* algorithm = control(parent, pc::P_ALGORITHM);
        {
            const float before = pl->uiBase(pc::P_ALGORITHM);
            down(speed, NSMakePoint(50, 10));
            drag(speed, [algorithm convertPoint:NSMakePoint(50, 74) toView:speed]);
            up(speed, NSMakePoint(50, 10));
            CHECK(pl->uiBase(pc::P_ALGORITHM) == before && pl->uiBase(pc::P_SPEED) == 0.f, "a slide must stay in its block");
            drain(pl);
        }

        // Host modulation shows live during a press, clamped to the options there are.
        {
            const CGFloat row = algorithm.bounds.size.height / 4;
            auto at = [&](int k) { return NSMakePoint(40, (k + 0.5) * row); };
            down(algorithm, at(1));
            for (int amount = 1; amount <= 2; ++amount) {
                modulate(pl, pc::P_ALGORITHM, amount);
                tick(pl);
                CHECK(shown(algorithm, "mShownBase") == 1.f && shown(algorithm, "mShownValue") == 1.f + amount, "modulation %d during a press shows %g",
                      amount, shown(algorithm, "mShownValue"));
            }
            drag(algorithm, at(3));
            CHECK(shown(algorithm, "mShownValue") == 3.f, "the effective option must exist: %g", shown(algorithm, "mShownValue"));
            up(algorithm, at(3));
            modulate(pl, pc::P_ALGORITHM, 1.4);
            down(algorithm, at(0));
            CHECK(shown(algorithm, "mShownValue") == 1.f, "stepped modulation rounds: %g", shown(algorithm, "mShownValue"));
            up(algorithm, at(0));
            modulate(pl, pc::P_ALGORITHM, 0);
            drain(pl);
        }
        // Automation from the host during a press does not move the display; the next slide wins.
        {
            down(algorithm, NSMakePoint(40, 10));
            clap_event_param_value_t ev{};
            ev.header = {sizeof(ev), 0, CLAP_CORE_EVENT_SPACE_ID, CLAP_EVENT_PARAM_VALUE, 0};
            ev.param_id = pc::P_ALGORITHM; ev.note_id = -1; ev.port_index = -1; ev.channel = -1; ev.key = -1; ev.value = 3;
            pl->handleEvent(&ev.header);
            tick(pl);
            CHECK(shown(algorithm, "mShownBase") == 0.f, "the press owns the shown option");
            drag(algorithm, NSMakePoint(40, 31));
            up(algorithm, NSMakePoint(40, 31));
            CHECK(pl->uiBase(pc::P_ALGORITHM) == 1.f, "the slide wins over automation");
            drain(pl);
        }
        printf("slides, modulation and automation: ok\n");

        // A press ends once, however it ends.
        const NSPoint p0 = NSMakePoint(40, 10), p2 = NSMakePoint(40, 52);
        pl->uiSetValue(pc::P_ALGORITHM, 3); drain(pl);
        down(algorithm, p0); drag(algorithm, p2);
        pc::gui::show(*pl, false);
        CHECK(oneGesture(drain(pl), pc::P_ALGORITHM, {0, 2}), "hiding the window must end the press");
        drag(algorithm, p0); up(algorithm, p0);
        CHECK(drain(pl).empty() && pl->uiBase(pc::P_ALGORITHM) == 2.f, "nothing more after hiding");
        pc::gui::show(*pl, true);
        down(algorithm, p0); down(algorithm, p2); up(algorithm, p2);  // the first release never arrived
        auto lost = drain(pl);
        CHECK(lost.size() == 6 && lost[0].type == CLAP_EVENT_PARAM_GESTURE_BEGIN && lost[2].type == CLAP_EVENT_PARAM_GESTURE_END &&
              lost[3].type == CLAP_EVENT_PARAM_GESTURE_BEGIN && lost[5].type == CLAP_EVENT_PARAM_GESTURE_END, "a lost release must not nest gestures");
        down(algorithm, p0);
        pc::gui::destroy(*pl);
        CHECK(oneGesture(drain(pl), pc::P_ALGORITHM, {0}), "closing the window must end the press");
        open();

        // Knobs, sliders and switches as before, and a knob's drag also ends with the window.
        NSView* pitch = control(parent, pc::P_PITCH_1);
        down(pitch, NSMakePoint(20, 40)); drag(pitch, NSMakePoint(20, 20)); up(pitch, NSMakePoint(20, 20));
        auto e = drain(pl);
        CHECK(e.size() == 3 && oneGesture(e, pc::P_PITCH_1, {e[1].value}) && std::fabs(e[1].value - 7.2) < 1e-3, "knob drag");
        down(pitch, NSMakePoint(20, 40), 2); up(pitch, NSMakePoint(20, 40));
        CHECK(pl->uiBase(pc::P_PITCH_1) == 0.f && oneGesture(drain(pl), pc::P_PITCH_1, {0}), "knob double-click: default");
        NSView* attack = control(parent, pc::P_ATTACK);
        down(attack, NSMakePoint(20, 60)); drag(attack, NSMakePoint(20, 51)); up(attack, NSMakePoint(20, 51));
        e = drain(pl);
        CHECK(e.size() == 3 && std::fabs(e[1].value - (pc::kParams[pc::P_ATTACK].def + 0.1)) < 1e-3, "slider drag");
        NSView* stereo = control(parent, pc::P_STEREO);
        const double on = pl->uiBase(pc::P_STEREO) >= 0.5f ? 0 : 1;
        down(stereo, NSMakePoint(5, 9)); drag(stereo, NSMakePoint(40, 9)); up(stereo, NSMakePoint(40, 9));
        CHECK(oneGesture(drain(pl), pc::P_STEREO, {on}), "a switch is one tap, and does not slide");
        down(pitch, NSMakePoint(20, 40)); drag(pitch, NSMakePoint(20, 20));
        pc::gui::destroy(*pl);
        e = drain(pl);
        CHECK(e.size() == 3 && e.back().type == CLAP_EVENT_PARAM_GESTURE_END, "closing the window must end a knob drag");
        open();

        // The plugin dies with its window open and pressed: no call back into the host.
        down(control(parent, pc::P_ALGORITHM), p2);
        const int requests = g_flushRequests;
        cp->deactivate(cp);
        cp->destroy(cp);
        CHECK(g_flushRequests == requests, "the destructor must not call the host");
        CHECK(parent.subviews.count == 0, "the panel must be gone");
        printf("gestures end once: ok\n");
        [window release];
    }
    printf(g_failures ? "\n%d FAILURE(S)\n" : "\nGUI TESTS PASSED\n", g_failures);
    return g_failures ? 1 : 0;
}
