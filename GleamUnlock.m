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
+ (void)pokeUntilReady;
+ (BOOL)forceActive;
@end

__attribute__((constructor))
static void gleam_unlock_init(void) {

    // SuperwallKit boots on a background queue off applicationDidFinishLaunching;
    // give it a beat before we touch the singleton, then keep retrying until
    // the class exists (handles cold start ordering without a hard sleep).
    dispatch_async(dispatch_get_main_queue(), ^{
        [GleamUnlockPoke pokeUntilReady];
    });
}

@implementation GleamUnlockPoke

+ (void)pokeUntilReady {
    if ([self forceActive]) {
        NSLog(@"[GleamUnlock] subscriptionStatus forced active — paywalls gated open");
        return;
    }
    // Superwall.configure() runs async during RN bridge init — class exists
    // immediately (statically linked), but the shared instance may not be
    // fully configured yet. Retry on a short interval instead of racing it.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                    dispatch_get_main_queue(), ^{
        [self pokeUntilReady];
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
