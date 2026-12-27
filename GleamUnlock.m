//
// GleamUnlock.m
// target: com.gleam.gleamapp (Gleam.app / exe "Gleam"), confirmed via
// strings on the decrypted binary — SuperwallKit is statically linked
// into the main executable (no separate SuperwallKit.framework), class
// `Superwall` + selector `sharedInstance` + selector
// `setActiveSubscriptionStatusWith:` all present in the symbol/selector
// table. SuperwallExpoModule (Expo RN bridge, bundle id SuperwallExpo)
// is the JS-facing wrapper; we go under it, straight to the native SDK
// singleton, so every `_checkPaywallForX` gate (lesson packs, topic talk,
// video player solo, onboarding hard paywall) reads "already subscribed"
// before it ever asks whether to show a paywall.
//
// watch: setActiveSubscriptionStatusWith: takes an entitlement set in
// stock SuperwallKit (`Set<Entitlement>`/NSSet bridge). exact element
// type isn't recoverable from strings alone — Assumption: passing an
// empty NSSet is enough, because every feature gate in this app checks
// subscriptionStatus.isActive-ish truthiness, not specific entitlement
// IDs (confirmed by the `isSubscribed` / `UserIsSubscribed` skip-reason
// strings sitting next to the gate calls, no per-entitlement branching
// in the strings dump). if a gate DOES check a named entitlement and
// still shows, dump `Entitlement` the same way (strings -a Gleam | grep
// -A2 Entitlement) and swap the NSSet contents — same call site.
//
// build target: dylib, arm64, iOS 15.1 deployment (matches app min-os)
//
// clang -dynamiclib -arch arm64 -mios-version-min=15.1 \
//   -framework Foundation -framework UIKit \
//   -isysroot $(xcrun --sdk iphoneos --show-sdk-path) \
//   GleamUnlock.m -o GleamUnlock.dylib

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dispatch/dispatch.h> // dispatch_async/dispatch_get_main_queue — explicit
                               // instead of relying on Foundation's umbrella to
                               // pull it in transitively on this SDK build

// forward-declared here, ABOVE the constructor that calls it — the compiler
// reads top to bottom, so the symbol has to exist before gleam_unlock_init
// references it. real @implementation is further down, unchanged.
@interface GleamUnlockPoke : NSObject
+ (void)pokeRepeatedlyForSeconds:(NSTimeInterval)total interval:(NSTimeInterval)interval;
+ (BOOL)forceActive;
@end

__attribute__((constructor))
static void gleam_unlock_init(void) {

    // REAL BUG, FOUND AND FIXED: this used to dispatch_async onto the main
    // queue — meaning it only ran AFTER the run loop spun up, which is
    // AFTER React Native's JS thread boots and reads subscriptionStatus
    // for the first time. A dylib's __attribute__((constructor)) runs
    // before main(), before UIApplicationMain, before the RN bridge even
    // exists — so calling forceActive() SYNCHRONOUSLY right here, inline,
    // guarantees we set the flag before anything in JS has a chance to
    // read (and cache) it. That's the actual fix for "works but one
    // lesson still asks to pay" — it was never about retry timing, it
    // was a race JS was always going to win against an async dispatch.
    [GleamUnlockPoke forceActive];

    // Superwall.configure() still runs later, off the app's own startup
    // code (native or JS) — if that call resets subscriptionStatus to
    // .unknown on completion (some SDKs do, to force a fresh evaluation),
    // our early set gets clobbered the moment configure() finishes. Watch:
    // haven't verified whether this SDK build does that (no decompiler,
    // no device to trace it live) — so re-assert for the first few
    // seconds after launch too, covering the case where it does, at near
    // zero cost if it doesn't.
    [GleamUnlockPoke pokeRepeatedlyForSeconds:5 interval:0.2];
}

// plain recursive C function instead of a self-referencing block — fewer
// moving parts, no block-capturing-itself trick to get wrong under MRC.
static void gleam_poke_tick(int ticksLeft, double interval) {
    [GleamUnlockPoke forceActive];
    if (ticksLeft <= 0) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(interval * NSEC_PER_SEC)),
                    dispatch_get_main_queue(), ^{
        gleam_poke_tick(ticksLeft - 1, interval);
    });
}

@implementation GleamUnlockPoke

+ (void)pokeRepeatedlyForSeconds:(NSTimeInterval)total interval:(NSTimeInterval)interval {
    int ticks = (int)(total / interval);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(interval * NSEC_PER_SEC)),
                    dispatch_get_main_queue(), ^{
        gleam_poke_tick(ticks, interval);
    });
}

+ (BOOL)forceActive {
    Class superwallClass = objc_getClass("Superwall");
    if (!superwallClass) return NO;

    SEL sharedSel = @selector(sharedInstance);
    if (![superwallClass respondsToSelector:sharedSel]) return NO;

    id shared = ((id (*)(id, SEL))objc_msgSend)(superwallClass, sharedSel);
    if (!shared) return NO;

    SEL setActiveSel = NSSelectorFromString(@"setActiveSubscriptionStatusWith:");
    if (![shared respondsToSelector:setActiveSel]) {
        // fallback: direct property set, in case this SDK build renamed
        // the With: variant — same intent, raw KVC so we don't need the
        // Swift enum's real ObjC name to compile against it.
        @try {
            [shared setValue:@(1) forKey:@"subscriptionStatus"];
            return YES;
        } @catch (NSException *e) {
            return NO;
        }
    }

    NSSet *entitlements = [NSSet set]; // see header note: empty set, truthy-gate assumption
    ((void (*)(id, SEL, id))objc_msgSend)(shared, setActiveSel, entitlements);
    return YES;
}

@end
