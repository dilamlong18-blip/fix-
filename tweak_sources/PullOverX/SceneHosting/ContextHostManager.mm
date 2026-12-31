#import "Shared/POSceneResolver.h"
#import "ContextHostManager.h"
#import "POSplitSessionController.h"
#import "Shared/POApplicationHelper.h"
#import "PrivateInterfaces/FBSOrientationObserver.h"
#import <objc/message.h>
#import <objc/runtime.h>
#include <dlfcn.h>
#include <signal.h>
#include <stdlib.h>

extern "C" {
#import "Bridge.h"
}

enum {
    kPOBKSProcessAssertionPreventTaskSuspend = (1 << 0),
    kPOBKSProcessAssertionPreventTaskThrottleDown = (1 << 1),
    kPOBKSProcessAssertionWantsForegroundResourcePriority = (1 << 3),
    kPOBKSProcessAssertionPreventThrottleDownUI = (1 << 5),
    kPOBKSProcessAssertionReasonBackgroundUI = 7,
};

@interface RBSTarget : NSObject
+ (instancetype)targetWithPid:(int)pid;
@end

@interface RBSLegacyAttribute : NSObject
+ (instancetype)attributeWithReason:(NSUInteger)reason flags:(NSUInteger)flags;
@end

@interface RBSAssertion : NSObject
- (instancetype)initWithExplanation:(NSString *)explanation target:(id)target attributes:(NSArray *)attributes;
- (BOOL)acquireWithError:(NSError **)error;
- (void)invalidate;
@end

static NSString * const kPORequester = @"com.mlgm.pulloverx";

static BOOL POIsIOS26SceneLayerHostContainerView(UIView *view) {
    if (!view) {
        return NO;
    }
    Class containerClass = NSClassFromString(@"_UISceneLayerHostContainerView");
    return (containerClass && [view isKindOfClass:containerClass]) ||
        [NSStringFromClass(view.class) isEqualToString:@"_UISceneLayerHostContainerView"];
}

static void POInvalidateIOS26SceneLayerHostContainersInView(UIView *view) {
    if (!view) {
        return;
    }
    if (POIsIOS26SceneLayerHostContainerView(view)) {
        SEL invalidateSelector = NSSelectorFromString(@"invalidate");
        if ([view respondsToSelector:invalidateSelector]) {
            @try {
                ((void (*)(id, SEL))objc_msgSend)(view, invalidateSelector);
            } @catch (__unused NSException *exception) {
            }
        }
        return;
    }
    NSArray<UIView *> *subviews = [view.subviews copy];
    for (UIView *subview in subviews) {
        POInvalidateIOS26SceneLayerHostContainersInView(subview);
    }
}

static UIInterfaceOrientation POSoleInterfaceOrientationInMask(UIInterfaceOrientationMask mask) {
    UIInterfaceOrientation resolvedOrientation = UIInterfaceOrientationUnknown;
    const UIInterfaceOrientation candidates[] = {
        UIInterfaceOrientationPortrait,
        UIInterfaceOrientationPortraitUpsideDown,
        UIInterfaceOrientationLandscapeLeft,
        UIInterfaceOrientationLandscapeRight,
    };
    for (UIInterfaceOrientation orientation : candidates) {
        if (!POOrientationMaskContainsOrientation(mask, orientation)) {
            continue;
        }
        if (POIsConcreteInterfaceOrientation(resolvedOrientation)) {
            return UIInterfaceOrientationUnknown;
        }
        resolvedOrientation = orientation;
    }
    return resolvedOrientation;
}

static id POClientSettingsForScene(FBScene *scene) {
    SEL selector = NSSelectorFromString(@"clientSettings");
    return scene && [scene respondsToSelector:selector]
        ? ((id (*)(id, SEL))objc_msgSend)(scene, selector)
        : nil;
}

static UIInterfaceOrientation POEffectiveInterfaceOrientationFromClientSettings(id settings) {
    SEL effectiveSelector = NSSelectorFromString(@"sb_effectiveInterfaceOrientation");
    if (settings && [settings respondsToSelector:effectiveSelector]) {
        UIInterfaceOrientation orientation =
            (UIInterfaceOrientation)((NSInteger (*)(id, SEL))objc_msgSend)(settings, effectiveSelector);
        if (POIsConcreteInterfaceOrientation(orientation)) {
            return orientation;
        }
    }
    return POInterfaceOrientationFromSettings(settings);
}

static UIInterfaceOrientation POPreferredInterfaceOrientationFromClientSettings(id settings) {
    SEL selector = NSSelectorFromString(@"preferredInterfaceOrientation");
    if (settings && [settings respondsToSelector:selector]) {
        return (UIInterfaceOrientation)((NSInteger (*)(id, SEL))objc_msgSend)(settings, selector);
    }
    return UIInterfaceOrientationUnknown;
}

static UIInterfaceOrientationMask POSupportedInterfaceOrientationsFromClientSettings(id settings) {
    SEL selector = NSSelectorFromString(@"supportedInterfaceOrientations");
    return settings && [settings respondsToSelector:selector]
        ? (UIInterfaceOrientationMask)((NSUInteger (*)(id, SEL))objc_msgSend)(settings, selector)
        : 0;
}

static UIInterfaceOrientation PORuntimeInterfaceOrientationFromClientSettings(id settings) {
    UIInterfaceOrientation effectiveOrientation =
        POEffectiveInterfaceOrientationFromClientSettings(settings);
    UIInterfaceOrientation preferredOrientation =
        POPreferredInterfaceOrientationFromClientSettings(settings);
    UIInterfaceOrientationMask supportedMask =
        POSupportedInterfaceOrientationsFromClientSettings(settings);

    if (POIsConcreteInterfaceOrientation(effectiveOrientation) &&
        (supportedMask == 0 || POOrientationMaskContainsOrientation(supportedMask, effectiveOrientation))) {
        return effectiveOrientation;
    }
    if (POIsConcreteInterfaceOrientation(preferredOrientation) &&
        (supportedMask == 0 || POOrientationMaskContainsOrientation(supportedMask, preferredOrientation))) {
        return preferredOrientation;
    }
    if (supportedMask != 0) {
        return POSoleInterfaceOrientationInMask(supportedMask);
    }
    return UIInterfaceOrientationUnknown;
}

static BOOL POClientOrientationContractNeedsForegroundReconciliation(
    id settings,
    UIInterfaceOrientation targetOrientation) {
    if (!settings || !POIsConcreteInterfaceOrientation(targetOrientation)) {
        return NO;
    }
    UIInterfaceOrientation effectiveOrientation =
        POEffectiveInterfaceOrientationFromClientSettings(settings);
    if (!POIsConcreteInterfaceOrientation(effectiveOrientation)) {
        effectiveOrientation = POInterfaceOrientationFromSettings(settings);
    }
    UIInterfaceOrientationMask supportedMask =
        POSupportedInterfaceOrientationsFromClientSettings(settings);
    if (!POIsConcreteInterfaceOrientation(effectiveOrientation) || supportedMask == 0 ||
        POOrientationMaskContainsOrientation(supportedMask, effectiveOrientation)) {
        return NO;
    }
    UIInterfaceOrientation resolvedOrientation =
        PORuntimeInterfaceOrientationFromClientSettings(settings);
    return POIsConcreteInterfaceOrientation(resolvedOrientation) &&
        POOrientationCategoriesMatch(resolvedOrientation, targetOrientation);
}

static UIInterfaceOrientation POLiveLeadingInterfaceOrientationFromClientSettings(
    id settings,
    UIInterfaceOrientation currentHostedOrientation) {
    UIInterfaceOrientation interfaceOrientation = POInterfaceOrientationFromSettings(settings);
    UIInterfaceOrientation effectiveOrientation = POEffectiveInterfaceOrientationFromClientSettings(settings);
    UIInterfaceOrientation preferredOrientation = POPreferredInterfaceOrientationFromClientSettings(settings);
    UIInterfaceOrientationMask supportedMask = POSupportedInterfaceOrientationsFromClientSettings(settings);

    if (!POIsConcreteInterfaceOrientation(interfaceOrientation) ||
        !POIsConcreteInterfaceOrientation(effectiveOrientation) ||
        !POOrientationCategoriesMatch(interfaceOrientation, effectiveOrientation) ||
        !POIsConcreteInterfaceOrientation(currentHostedOrientation) ||
        POOrientationCategoriesMatch(effectiveOrientation, currentHostedOrientation) ||
        supportedMask == 0 ||
        POOrientationMaskContainsOrientation(supportedMask, effectiveOrientation)) {
        return UIInterfaceOrientationUnknown;
    }
    if (POIsConcreteInterfaceOrientation(preferredOrientation) &&
        !POOrientationCategoriesMatch(preferredOrientation, effectiveOrientation)) {
        return UIInterfaceOrientationUnknown;
    }
    return effectiveOrientation;
}

static NSString *POSceneIdentityStringFromGetter(id settings, Method method, SEL selector) {
    if (!settings || !method || method_getNumberOfArguments(method) != 2) {
        return nil;
    }
    char *returnType = method_copyReturnType(method);
    if (!returnType) {
        return nil;
    }
    BOOL supported = returnType[0] == '@' && returnType[1] != '?';
    free(returnType);
    if (!supported) return nil;
    @try {
        id value = ((id (*)(id, SEL))objc_msgSend)(settings, selector);
        return [value isKindOfClass:[NSString class]] && [value length] > 0 ? value : nil;
    } @catch (__unused NSException *exception) {
        return nil;
    }
}

static NSString *POSceneIdentityStringForKey(id settings, NSString *key) {
    Class cls = object_getClass(settings);
    if (!cls || key.length == 0) {
        return nil;
    }
    NSString *capitalizedKey = [[[key substringToIndex:1] uppercaseString]
        stringByAppendingString:[key substringFromIndex:1]];
    for (NSString *name in @[ [@"get" stringByAppendingString:capitalizedKey],
                              key, [@"is" stringByAppendingString:capitalizedKey] ]) {
        Method method = class_getInstanceMethod(cls, NSSelectorFromString(name));
        if (method) {
            return POSceneIdentityStringFromGetter(settings, method, NSSelectorFromString(name));
        }
    }
    if (![cls accessInstanceVariablesDirectly]) {
        return nil;
    }
    for (NSString *name in @[ [@"_" stringByAppendingString:key],
                              [@"_is" stringByAppendingString:capitalizedKey],
                              key, [@"is" stringByAppendingString:capitalizedKey] ]) {
        Ivar ivar = class_getInstanceVariable(cls, name.UTF8String);
        if (!ivar) {
            continue;
        }
        const char *type = ivar_getTypeEncoding(ivar);
        if (!type || type[0] != '@' || type[1] == '?') {
            return nil;
        }
        id value = object_getIvar(settings, ivar);
        return [value isKindOfClass:[NSString class]] && [value length] > 0 ? value : nil;
    }
    return nil;
}

static BOOL POObjectShallowGraphMentionsBundleIdentifier(id object, NSString *bundleIdentifier) {
    if (!object || bundleIdentifier.length == 0) {
        return NO;
    }
    NSString *description = [object description];
    if ([description containsString:bundleIdentifier]) {
        return YES;
    }

    for (Class cls = object_getClass(object); cls && cls != [NSObject class]; cls = class_getSuperclass(cls)) {
        unsigned int count = 0;
        Ivar *ivars = class_copyIvarList(cls, &count);
        for (unsigned int index = 0; index < count; index++) {
            Ivar ivar = ivars[index];
            const char *type = ivar_getTypeEncoding(ivar);
            if (!type || type[0] != '@') {
                continue;
            }
            id value = object_getIvar(object, ivar);
            if (!value) {
                continue;
            }
            if ([value isKindOfClass:[NSString class]] &&
                POSceneIdentifierMatchesBundleIdentifier((NSString *)value, bundleIdentifier)) {
                free(ivars);
                return YES;
            }
            NSString *valueDescription = [value description];
            if ([valueDescription containsString:bundleIdentifier]) {
                free(ivars);
                return YES;
            }
        }
        free(ivars);
    }
    return NO;
}

static UIDeviceOrientation PODeviceOrientationForInterface(UIInterfaceOrientation orientation) {
    switch (orientation) {
        case UIInterfaceOrientationPortrait: return UIDeviceOrientationPortrait;
        case UIInterfaceOrientationPortraitUpsideDown: return UIDeviceOrientationPortraitUpsideDown;
        case UIInterfaceOrientationLandscapeLeft: return UIDeviceOrientationLandscapeRight;
        case UIInterfaceOrientationLandscapeRight: return UIDeviceOrientationLandscapeLeft;
        default: return UIDeviceOrientationUnknown;
    }
}

static void POSetDeviceOrientationOnSettings(id settings, UIInterfaceOrientation orientation) {
    SEL selector = NSSelectorFromString(@"setDeviceOrientation:");
    if (!settings || !POIsConcreteInterfaceOrientation(orientation) ||
        ![settings respondsToSelector:selector]) {
        return;
    }

    UIDeviceOrientation deviceOrientation = PODeviceOrientationForInterface(orientation);
    SEL getter = NSSelectorFromString(@"deviceOrientation");
    UIDeviceOrientation currentOrientation = [settings respondsToSelector:getter]
        ? (UIDeviceOrientation)((long long (*)(id, SEL))objc_msgSend)(settings, getter)
        : (UIDeviceOrientation)-1;
    if (currentOrientation != deviceOrientation) {
        ((void (*)(id, SEL, NSInteger))objc_msgSend)(settings, selector, (NSInteger)deviceOrientation);
    }
}

static void POSetInterfaceOrientationOnSettings(id settings, UIInterfaceOrientation orientation) {
    SEL selector = NSSelectorFromString(@"setInterfaceOrientation:");
    if (!settings || !POIsConcreteInterfaceOrientation(orientation) ||
        ![settings respondsToSelector:selector]) {
        return;
    }

    POSetDeviceOrientationOnSettings(settings, orientation);
    if (POInterfaceOrientationFromSettings(settings) == orientation) {
        return;
    }
    ((void (*)(id, SEL, NSInteger))objc_msgSend)(settings, selector, (NSInteger)orientation);
}

static UIInterfaceOrientation POCurrentSystemInterfaceOrientation(void) {
    POSplitSessionController *splitSession = [POSplitSessionController sharedInstance];
    id scene = splitSession.isActive ? splitSession.baseScene : nil;
    if (!scene) [ContextHostManager foregroundBundleWithScene:&scene];
    UIInterfaceOrientation source = POSceneInterfaceOrientation(scene);
    if (POIsConcreteInterfaceOrientation(source)) return source;
    source = POInterfaceOrientationFromSettings(POClientSettingsForScene(scene));
    if (POIsConcreteInterfaceOrientation(source)) return source;
    source = POSceneInterfaceOrientation(POMainDisplayScene());
    if (POIsConcreteInterfaceOrientation(source)) return source;

    id application = UIApplication.sharedApplication;
    SEL springBoardOrientationSelector = NSSelectorFromString(@"activeInterfaceOrientation");
    if (application && [application respondsToSelector:springBoardOrientationSelector]) {
        UIInterfaceOrientation orientation =
            (UIInterfaceOrientation)((long long (*)(id, SEL))objc_msgSend)(application,
                                                                           springBoardOrientationSelector);
        if (POIsConcreteInterfaceOrientation(orientation)) {
            return orientation;
        }
    }

    Class observerClass = NSClassFromString(@"FBSOrientationObserver");
    id observer = observerClass ? [[observerClass alloc] init] : nil;
    SEL activeSelector = NSSelectorFromString(@"activeInterfaceOrientation");
    if (observer && [observer respondsToSelector:activeSelector]) {
        UIInterfaceOrientation orientation =
            (UIInterfaceOrientation)((long long (*)(id, SEL))objc_msgSend)(observer, activeSelector);
        SEL invalidateSelector = NSSelectorFromString(@"invalidate");
        if ([observer respondsToSelector:invalidateSelector]) {
            ((void (*)(id, SEL))objc_msgSend)(observer, invalidateSelector);
        }
        if (POIsConcreteInterfaceOrientation(orientation)) {
            return orientation;
        }
    }
    return UIInterfaceOrientationUnknown;
}

static CGRect POCanonicalApplicationSceneFrame(id settings) {
    id displayConfiguration = nil;
    SEL displaySelector = NSSelectorFromString(@"displayConfiguration");
    if (settings && [settings respondsToSelector:displaySelector]) {
        displayConfiguration = ((id (*)(id, SEL))objc_msgSend)(settings, displaySelector);
    }
    if (!displayConfiguration && [UIScreen.mainScreen respondsToSelector:displaySelector]) {
        displayConfiguration = ((id (*)(id, SEL))objc_msgSend)(UIScreen.mainScreen, displaySelector);
    }
    SEL boundsSelector = NSSelectorFromString(@"bounds");
    if (displayConfiguration && [displayConfiguration respondsToSelector:boundsSelector]) {
        CGRect bounds = ((CGRect (*)(id, SEL))objc_msgSend)(displayConfiguration, boundsSelector);
        if (CGRectGetWidth(bounds) > 0 && CGRectGetHeight(bounds) > 0) {
            return CGRectMake(0, 0, CGRectGetWidth(bounds), CGRectGetHeight(bounds));
        }
    }
    CGSize screenSize = UIScreen.mainScreen.bounds.size;
    return CGRectMake(0, 0,
                      MIN(screenSize.width, screenSize.height),
                      MAX(screenSize.width, screenSize.height));
}

static CGSize POHostedCanvasSizeForOrientation(UIInterfaceOrientation orientation) {
    CGSize display = POCanonicalApplicationSceneFrame(nil).size;
    CGSize portrait = CGSizeMake(MIN(display.width, display.height), MAX(display.width, display.height));
    return POCanvasInOrientation(portrait, orientation);
}

static CGRect POInitialSceneFrame(id settings, UIInterfaceOrientation orientation) {
    if (PODeviceIdiom() == UIUserInterfaceIdiomPhone ||
        POSystemMajorVersion() == 15) {
        return POCanonicalApplicationSceneFrame(settings);
    }
    return (CGRect){CGPointZero, POHostedCanvasSizeForOrientation(orientation)};
}

static BOOL POSceneSizesMatch(CGSize lhs, CGSize rhs) {
    return fabs(lhs.width - rhs.width) <= 0.5 && fabs(lhs.height - rhs.height) <= 0.5;
}

static CGRect PONativeSceneFrame(id settings) {
    CGRect frame = [settings frame];
    if (PODeviceIdiom() == UIUserInterfaceIdiomPhone) {
        CGRect display = POCanonicalApplicationSceneFrame(settings);
        CGSize rotated = CGSizeMake(display.size.height, display.size.width);
        if (!POSceneSizesMatch(frame.size, display.size) && !POSceneSizesMatch(frame.size, rotated)) {
            return display;
        }
    }
    return frame;
}


static NSInteger POOrientationDegrees(UIInterfaceOrientation orientation) {
    switch (orientation) {
        case UIInterfaceOrientationLandscapeLeft: return 90;
        case UIInterfaceOrientationLandscapeRight: return -90;
        case UIInterfaceOrientationPortraitUpsideDown: return 180;
        case UIInterfaceOrientationPortrait:
        default: return 0;
    }
}

static void POApplyIOS26HostTransformer(UIView *hostView,
                                       UIInterfaceOrientation sourceOrientation,
                                       UIInterfaceOrientation targetOrientation) {
    if (!hostView || POSystemMajorVersion() < 26 ||
        !POIsConcreteInterfaceOrientation(sourceOrientation) ||
        !POIsConcreteInterfaceOrientation(targetOrientation)) {
        return;
    }

    SEL setTransformerSelector = NSSelectorFromString(@"setTransformer:");
    Class transformClass = NSClassFromString(@"UITransform");
    Class mutableTransformerClass = NSClassFromString(@"UIMutableTransformer");
    SEL rotationSelector = NSSelectorFromString(@"rotationWithDegrees:");
    SEL addTransformSelector = NSSelectorFromString(@"addTransform:reason:");
    if (!transformClass || !mutableTransformerClass || ![hostView respondsToSelector:setTransformerSelector] ||
        ![transformClass respondsToSelector:rotationSelector] ||
        ![mutableTransformerClass instancesRespondToSelector:addTransformSelector]) {
        return;
    }

    NSInteger degrees = POOrientationDegrees(targetOrientation) - POOrientationDegrees(sourceOrientation);
    while (degrees > 180) degrees -= 360;
    while (degrees < -180) degrees += 360;
    id transform = ((id (*)(id, SEL, NSInteger))objc_msgSend)(transformClass,
                                                               rotationSelector,
                                                               degrees);
    id transformer = [[mutableTransformerClass alloc] init];
    if (!transform || !transformer) {
        return;
    }
    ((void (*)(id, SEL, id, id))objc_msgSend)(transformer,
                                             addTransformSelector,
                                             transform,
                                             @"PullOverX presentation orientation");
    ((void (*)(id, SEL, id))objc_msgSend)(hostView, setTransformerSelector, transformer);
}

static void POClearHostedOrientationMapFromSettings(id settings) {
    SEL setResolverSelector = NSSelectorFromString(@"setInterfaceOrientationMapResolver:");
    if (settings && [settings respondsToSelector:setResolverSelector]) {
        ((void (*)(id, SEL, id))objc_msgSend)(settings, setResolverSelector, nil);
    }
}

static void POSetForegroundFlags(id settings, BOOL foreground) {
    if ([settings respondsToSelector:@selector(setForeground:)]) [settings setForeground:foreground];
    if ([settings respondsToSelector:@selector(setBackgrounded:)]) [settings setBackgrounded:!foreground];
}

static void POConfigureHostedPhoneSettings(UIMutableApplicationSceneSettings *settings) {
    if (@available(iOS 27.0, *)) {
        POClearHostedOrientationMapFromSettings(settings);
        if ([settings respondsToSelector:@selector(setInterfaceOrientationMode:)]) {
            static const NSInteger orientationModeAlwaysAll = 2;
            [settings setInterfaceOrientationMode:orientationModeAlwaysAll];
        }
        if ([settings respondsToSelector:@selector(setPreferredKeyboardNamespaceIdentifier:)]) {
            [settings setPreferredKeyboardNamespaceIdentifier:nil];
        }
        if ([settings respondsToSelector:@selector(setSceneFrameInKeyboardReferenceSpace:)]) {
            [settings setSceneFrameInKeyboardReferenceSpace:CGRectZero];
        }
    }
}

static void POApplyCrossOrientationMapToSettings(id settings,
                                                 UIInterfaceOrientation hostedOrientation) {
    UIInterfaceOrientation targetOrientation = POCurrentSystemInterfaceOrientation();
    if (!settings || !POIsConcreteInterfaceOrientation(targetOrientation) ||
        !POIsConcreteInterfaceOrientation(hostedOrientation) ||
        POOrientationCategoriesMatch(targetOrientation, hostedOrientation)) {
        return;
    }

    Class resolverClass = NSClassFromString(@"BSCanonicalOrientationMapResolver");
    SEL initSelector = NSSelectorFromString(@"initWithTargetOrientation:currentOrientation:");
    SEL setModeSelector = NSSelectorFromString(@"setInterfaceOrientationMode:");
    SEL setResolverSelector = NSSelectorFromString(@"setInterfaceOrientationMapResolver:");
    if (!resolverClass || ![resolverClass instancesRespondToSelector:initSelector] ||
        ![settings respondsToSelector:setModeSelector] ||
        ![settings respondsToSelector:setResolverSelector]) {
        return;
    }

    id resolver = ((id (*)(id, SEL, NSInteger, NSInteger))objc_msgSend)(
        [resolverClass alloc],
        initSelector,
        (NSInteger)targetOrientation,
        (NSInteger)hostedOrientation);
    if (!resolver) {
        return;
    }

    ((void (*)(id, SEL, NSInteger))objc_msgSend)(settings, setModeSelector, 1);
    ((void (*)(id, SEL, id))objc_msgSend)(settings, setResolverSelector, resolver);
}


static SBApplication *applicationForID(NSString *applicationID);

static void POConfigureIOS26ScenePresentationContext(UIView *hostView) {
    if (!hostView || POSystemMajorVersion() < 26) {
        return;
    }

    SEL setContextSelector = NSSelectorFromString(@"setCurrentPresentationContext:");
    Class contextClass = NSClassFromString(@"UIScenePresentationContext");
    SEL initSelector = NSSelectorFromString(@"_initWithDefaultValues");
    if (!contextClass || ![hostView respondsToSelector:setContextSelector] ||
        ![contextClass instancesRespondToSelector:initSelector]) {
        return;
    }

    id context = ((id (*)(id, SEL))objc_msgSend)([contextClass alloc], initSelector);
    if (!context) {
        return;
    }
    ((void (*)(id, SEL, id))objc_msgSend)(hostView, setContextSelector, context);

    SEL setStopsHitSelector = NSSelectorFromString(@"setStopsHitTestTransformAccumulation:");
    SEL setStopsSecureSelector = NSSelectorFromString(@"setStopsSecureSuperlayersValidation:");
    SEL setZombifiesSelector = NSSelectorFromString(@"setZombifiesHostedContext:");
    if ([hostView respondsToSelector:setStopsHitSelector]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(hostView, setStopsHitSelector, YES);
    }
    if ([hostView respondsToSelector:setStopsSecureSelector]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(hostView, setStopsSecureSelector, YES);
    }
    if ([hostView respondsToSelector:setZombifiesSelector]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(hostView, setZombifiesSelector, YES);
    }
}

static id POCreateIOS26ScenePresentationContext(UIInterfaceOrientation sourceOrientation,
                                                UIInterfaceOrientation targetOrientation) {
    if (POSystemMajorVersion() < 26) {
        return nil;
    }
    Class contextClass = NSClassFromString(@"UIScenePresentationContext");
    SEL initSelector = NSSelectorFromString(@"_initWithDefaultValues");
    if (!contextClass || ![contextClass instancesRespondToSelector:initSelector]) {
        return nil;
    }

    id context = ((id (*)(id, SEL))objc_msgSend)([contextClass alloc], initSelector);
    if (!context) {
        return nil;
    }

    SEL setStopsHitSelector = NSSelectorFromString(@"setStopsHitTestTransformAccumulation:");
    SEL setStopsSecureSelector = NSSelectorFromString(@"setStopsSecureSuperlayersValidation:");
    SEL setZombifiesSelector = NSSelectorFromString(@"setZombifiesHostedContext:");
    SEL setResizesSelector = NSSelectorFromString(@"setResizesHostedContext:");
    if ([context respondsToSelector:setStopsHitSelector]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(context, setStopsHitSelector, YES);
    }
    if ([context respondsToSelector:setStopsSecureSelector]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(context, setStopsSecureSelector, YES);
    }
    if ([context respondsToSelector:setZombifiesSelector]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(context, setZombifiesSelector, YES);
    }
    if ([context respondsToSelector:setResizesSelector]) {
        ((void (*)(id, SEL, BOOL))objc_msgSend)(context, setResizesSelector, YES);
    }

    SEL rotationSelector = NSSelectorFromString(@"rotationWithDegrees:");
    Class transformClass = NSClassFromString(@"UITransform");
    Class mutableTransformerClass = NSClassFromString(@"UIMutableTransformer");
    SEL addTransformSelector = NSSelectorFromString(@"addTransform:reason:");
    if (transformClass && mutableTransformerClass &&
        [transformClass respondsToSelector:rotationSelector] &&
        [mutableTransformerClass instancesRespondToSelector:addTransformSelector] &&
        POIsConcreteInterfaceOrientation(sourceOrientation) &&
        POIsConcreteInterfaceOrientation(targetOrientation)) {
        NSInteger degrees = POOrientationDegrees(targetOrientation) -
            POOrientationDegrees(sourceOrientation);
        while (degrees > 180) degrees -= 360;
        while (degrees < -180) degrees += 360;
        id transform = ((id (*)(id, SEL, NSInteger))objc_msgSend)(transformClass,
                                                                   rotationSelector,
                                                                   degrees);
        id transformer = [[mutableTransformerClass alloc] init];
        if (transform && transformer) {
            ((void (*)(id, SEL, id, id))objc_msgSend)(transformer,
                                                     addTransformSelector,
                                                     transform,
                                                     @"PullOverX presentation orientation");
            id mutableContext = [context respondsToSelector:@selector(mutableCopy)]
                ? [context mutableCopy]
                : nil;
            id configuredContext = mutableContext ?: context;
            if ([configuredContext respondsToSelector:setStopsHitSelector]) {
                ((void (*)(id, SEL, BOOL))objc_msgSend)(configuredContext, setStopsHitSelector, YES);
            }
            if ([configuredContext respondsToSelector:setStopsSecureSelector]) {
                ((void (*)(id, SEL, BOOL))objc_msgSend)(configuredContext, setStopsSecureSelector, YES);
            }
            if ([configuredContext respondsToSelector:setZombifiesSelector]) {
                ((void (*)(id, SEL, BOOL))objc_msgSend)(configuredContext, setZombifiesSelector, YES);
            }
            if ([configuredContext respondsToSelector:setResizesSelector]) {
                ((void (*)(id, SEL, BOOL))objc_msgSend)(configuredContext, setResizesSelector, YES);
            }
            SEL setHostTransformerSelector = NSSelectorFromString(@"setHostTransformer:");
            if ([configuredContext respondsToSelector:setHostTransformerSelector]) {
                ((void (*)(id, SEL, id))objc_msgSend)(configuredContext,
                                                      setHostTransformerSelector,
                                                      transformer);
            } else {
                @try {
                    [configuredContext setValue:transformer forKey:@"transformer"];
                } @catch (__unused NSException *exception) {
                }
            }
            context = configuredContext;
        }
    }
    return context;
}

static void PONormalizeIOS26PresentationContainerGeometry(UIView *container) {
    if (!container || POSystemMajorVersion() < 26) {
        return;
    }

    [UIView performWithoutAnimation:^{
        for (UIView *canvasView in container.subviews) {
            canvasView.frame = container.bounds;
            canvasView.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                UIViewAutoresizingFlexibleHeight;
            for (UIView *hostView in canvasView.subviews) {
                hostView.frame = canvasView.bounds;
                hostView.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                    UIViewAutoresizingFlexibleHeight;
            }
        }
    }];
}

@interface UIMutableApplicationSceneSettings (POHostedValues)
- (BOOL)isBackgrounded;
- (BOOL)backgrounded;
- (unsigned long long)deactivationReasons;
- (UIDeviceOrientation)deviceOrientation;
- (CGRect)frame;
- (NSInteger)interfaceOrientationMode;
- (id)interfaceOrientationMapResolver;
- (NSString *)preferredKeyboardNamespaceIdentifier;
- (CGRect)sceneFrameInKeyboardReferenceSpace;
@end

// 系统接管时仅撤销浮窗仍在使用的覆盖值，保留新前台状态。
static void PORestorePhoneOverrides(UIMutableApplicationSceneSettings *settings,
                                    UIMutableApplicationSceneSettings *original) {
    if (!original) return;
    if ([settings respondsToSelector:@selector(setInterfaceOrientationMode:)] &&
        [settings respondsToSelector:@selector(interfaceOrientationMode)] &&
        [original respondsToSelector:@selector(interfaceOrientationMode)] &&
        settings.interfaceOrientationMode == 2) {
        [settings setInterfaceOrientationMode:original.interfaceOrientationMode];
    }
    if ([settings respondsToSelector:@selector(setPreferredKeyboardNamespaceIdentifier:)] &&
        [settings respondsToSelector:@selector(preferredKeyboardNamespaceIdentifier)] &&
        [original respondsToSelector:@selector(preferredKeyboardNamespaceIdentifier)] &&
        !settings.preferredKeyboardNamespaceIdentifier) {
        [settings setPreferredKeyboardNamespaceIdentifier:original.preferredKeyboardNamespaceIdentifier];
    }
    if ([settings respondsToSelector:@selector(setSceneFrameInKeyboardReferenceSpace:)] &&
        [settings respondsToSelector:@selector(sceneFrameInKeyboardReferenceSpace)] &&
        [original respondsToSelector:@selector(sceneFrameInKeyboardReferenceSpace)] &&
        CGRectEqualToRect(settings.sceneFrameInKeyboardReferenceSpace, CGRectZero)) {
        [settings setSceneFrameInKeyboardReferenceSpace:original.sceneFrameInKeyboardReferenceSpace];
    }
}

typedef NS_ENUM(NSUInteger, POLeaseEnd) {
    POLeaseEndClosed,
    POLeaseEndDiscard,
    POLeaseEndNativeTakeover,
};

@interface ContextHostManager () {
    BOOL _observingPublication;
    BOOL _layerRefreshPending;
    BOOL _awaitingForegroundCompletion;
}
@property (nonatomic, strong) FBScene *hostedScene;
@property (nonatomic, strong) FBSceneLayerManager *hostedLayerManager;
@property (nonatomic, strong) FBSceneHostManager *hostedFallbackHostManager;
@property (nonatomic, copy) NSString *hostedBundleId;
@property (nonatomic, assign) BOOL observingLayers;
@property (nonatomic) POWindowGeometry windowGeometry;
@property (nonatomic) CGFloat viewportKeyboardHeight;
@property (nonatomic) UIEdgeInsets originalPortraitInsets;
@property (nonatomic, assign) UIInterfaceOrientation hostedInterfaceOrientation;
@property (nonatomic, assign) UIInterfaceOrientation activeSurfaceSourceOrientation;
@property (nonatomic, assign) BOOL runtimeHostedOrientationAuthorityActive;
@property (nonatomic, assign) BOOL runtimeClientOrientationBaselineEstablished;
@property (nonatomic, assign) BOOL retainedRuntimeSourceRebasePending;
@property (nonatomic, strong) FBScene *observedClientSettingsScene;
@property (nonatomic, strong) FBScene *observedContentStateScene;
@property (nonatomic, assign, getter=isForegroundLeaseActive) BOOL foregroundLeaseActive;
@property (nonatomic, assign) NSUInteger activeLeaseGeneration;
@property (nonatomic, strong) id processAssertion;
@property (nonatomic, strong) id keyboardFocusRule;
@property (nonatomic, strong) FBScene *publishedScene;
@property (nonatomic, strong) UIView *publishedSceneStack;
@property (nonatomic, assign) NSUInteger publishedGeneration;
@property (nonatomic, strong) id ios26PresentationContext;
@property (nonatomic, strong) UIView *ios26PresentationContainer;
@property (nonatomic, copy) NSArray<FBSceneLayer *> *publishedMainLayers;
@property (nonatomic, strong) id publishedKeyboardLayer;
@property (nonatomic, strong) UIView *publishedKeyboardStack;
@property (nonatomic, assign) CGSize publishedSceneStackSize;
@property (nonatomic, assign) UIInterfaceOrientation publishedSceneStackOrientation;
@property (nonatomic, assign) BOOL forceNextPublishedSceneStackRebuild;
@property (nonatomic, strong) FBScene *ownedHostedScene;
@property (nonatomic, copy) NSString *ownedHostedBundleId;
@property (nonatomic, assign) int ownedHostedProcessPID;
@property (nonatomic, assign) BOOL ownedHostedSceneServerFrameCanonicalized;
@property (nonatomic, assign) BOOL ownedHostedSceneCapabilityProven;
@property (nonatomic, strong) FBScene *systemHostedSnapshotScene;
@property (nonatomic, strong) id systemHostedOriginalSettings;
@property (nonatomic, assign) CGRect systemHostedOriginalFrame;
@property (nonatomic, assign) BOOL systemHostedInitialFrameApplied;
@property (nonatomic, assign) BOOL systemHostedServerFrameCanonicalized;
@property (nonatomic, copy) NSString *pendingRemnantReconnectBundleId;
@property (nonatomic, copy) NSString *remnantReconnectClaimBundleId;
@property (nonatomic, copy) NSString *ownedCanonicalSceneAwaitingLeaseBundleId;
@property (nonatomic, strong) NSMutableDictionary<NSString *, NSNumber *> *bootstrappedProcessPIDs;
@property (nonatomic, assign) BOOL ios26HostedContentRecoveryPending;
@property (nonatomic, assign) NSUInteger ios26HostedContentRecoveryToken;
@property (nonatomic, assign) BOOL ios26HostedContentAwaitingInvalidation;
@property (nonatomic, assign) BOOL ios26HostedContentUnavailableNotified;
@property (nonatomic, assign) CFTimeInterval ios26HostedContentStableSince;
- (void)acquireProcessAssertionForBundleId:(NSString *)bundleId;
- (void)releaseProcessAssertion;
- (int)pidForBundleId:(NSString *)bundleId;
- (UIInterfaceOrientation)preferredHostedInterfaceOrientation;
- (BOOL)isHostedGeometryReadyForScene:(FBScene *)scene bundleId:(NSString *)bundleId;
- (BOOL)isHostedSceneContentReadyForPublication:(FBScene *)scene;
- (void)setForeground:(BOOL)foreground forScene:(FBScene *)scene;
- (void)finishForegroundActivationForScene:(FBScene *)scene
                                  bundleId:(NSString *)bundleId
                                generation:(NSUInteger)generation;
- (void)publishPresentationForScene:(FBScene *)scene bundleId:(NSString *)bundleId generation:(NSUInteger)generation;
- (BOOL)shouldRetainHostedServerFrameForScene:(FBScene *)scene;
- (BOOL)usesIOS15PresentationOnlyRuntimeSourceRebaseForScene:(FBScene *)scene;
- (void)enforceHostedServerFrameOnSettings:(id)settings scene:(FBScene *)scene;
- (void)restoreSystemInterfaceOrientationForScene:(FBScene *)scene bundleId:(NSString *)bundleId;
- (void)captureSystemHostedSettingsIfNeededForScene:(FBScene *)scene;
- (void)prepareSystemHostedInitialGeometryIfNeededForScene:(FBScene *)scene
                                                  bundleId:(NSString *)bundleId;
- (void)canonicalizeSystemHostedSceneServerFrameIfNeededForScene:(FBScene *)scene;
- (BOOL)restoreSystemHostedSettingsSnapshotIfPossibleForScene:(FBScene *)scene;
- (void)clearSystemHostedSettingsSnapshot;
- (void)mutateSettingsForScene:(FBScene *)scene
                     withBlock:(void (^)(id settings))block
                    completion:(dispatch_block_t)completion;
- (void)mutateSettingsForScene:(FBScene *)scene
                     withBlock:(void (^)(id settings))block
             transitionContext:(id)transitionContext
                    completion:(dispatch_block_t)completion;
- (void)scheduleHostedOrientationPublicationForScene:(FBScene *)scene;
- (void)handleHostedClientSettingsUpdateForScene:(FBScene *)scene;
- (BOOL)rebaseHostedSurfaceForCurrentOrientation;
- (void)startObservingHostedSceneEvents:(FBScene *)scene;
- (void)stopObservingHostedSceneEvents;
- (void)ensureLeaseResourcesForScene:(FBScene *)scene
                            bundleId:(NSString *)bundleId
                          generation:(NSUInteger)generation;
- (void)canonicalizeOwnedHostedSceneServerFrameIfNeededForScene:(FBScene *)scene;
- (void)publishUpdatedSceneStacks;
- (void)publishUpdatedSceneStacksFromObservation:(BOOL)observed;
- (void)endForegroundLease:(POLeaseEnd)reason;
- (void)invalidateIOS26PresentationContainersInSceneStack:(UIView *)sceneStack;
- (BOOL)isCanonicalDefaultScene:(FBScene *)scene bundleId:(NSString *)bundleId;
- (FBScene *)canonicalDefaultSceneForBundleId:(NSString *)bundleId;
- (void)relinquishOwnedHostedSceneCacheForBundleId:(NSString *)bundleId;
- (void)invalidateStaleCanonicalSceneWithoutProcess:(FBScene *)scene bundleId:(NSString *)bundleId;
- (void)scheduleIOS26HostedContentRecoveryForScene:(FBScene *)scene
                                          bundleId:(NSString *)bundleId
                                        generation:(NSUInteger)generation
                                             token:(NSUInteger)token
                                           attempt:(NSUInteger)attempt;
@end

@implementation ContextHostManager

static BOOL POMainLayerIdentitiesEqual(NSArray<FBSceneLayer *> *lhs,
                                       NSArray<FBSceneLayer *> *rhs) {
    if (lhs == rhs) {
        return YES;
    }
    if (lhs.count != rhs.count) {
        return NO;
    }
    for (NSUInteger index = 0; index < lhs.count; index++) {
        if (lhs[index] != rhs[index]) {
            return NO;
        }
    }
    return YES;
}

#pragma mark - public methods
+ (instancetype)sharedInstance{
    static dispatch_once_t onceToken;
    static ContextHostManager *sharedInstance = nil;
    dispatch_once(&onceToken, ^{
        sharedInstance = [ContextHostManager new];
    });
    return sharedInstance;
}

- (BOOL)usesBottomAlignedViewport {
    if (@available(iOS 27.0, *)) {
        return self.windowGeometry.portraitViewport.width > 0 &&
            PODeviceIdiom() == UIUserInterfaceIdiomPhone;
    }
    return NO;
}

- (UIEdgeInsets)portraitViewportInsets {
    UIEdgeInsets insets = self.originalPortraitInsets;
    if ([self usesBottomAlignedViewport]) insets.bottom = 0;
    return insets;
}

- (CGRect)hostedKeyboardFrame {
    if (!self.isForegroundLeaseActive) return CGRectZero;
    Class cls = NSClassFromString(@"UIKeyboardSceneDelegate");
    _UIRemoteKeyboards *client = [cls respondsToSelector:@selector(automaticKeyboardArbiterClient)]
        ? [cls automaticKeyboardArbiterClient] : nil;
    if (@available(iOS 27.0, *)) {
        if (!self.keyboardFocusRule) return CGRectZero;
        SBKeyboardFocusCoordinator *focus = UIApplication.sharedApplication.keyboardFocusController;
        if (![focus respondsToSelector:@selector(sceneWithFocusIncludingSpringBoard)] ||
            focus.sceneWithFocusIncludingSpringBoard != self.hostedScene ||
            ![client respondsToSelector:@selector(keyboardVisible)] || !client.keyboardVisible) return CGRectZero;
        return [client respondsToSelector:@selector(keyboardPosition)] ? client.keyboardPosition : CGRectZero;
    }
    return [client respondsToSelector:@selector(keyboardFrameIncludingRemoteIAV)]
        ? client.keyboardFrameIncludingRemoteIAV : CGRectZero;
}

- (void)updateViewportForKeyboardLayer:(BOOL)present {
    if (!self.isForegroundLeaseActive || [self usesBottomAlignedViewport]) return;
    CGFloat height = 0;
    CGSize viewport = self.windowGeometry.portraitViewport;
    if (present && viewport.width > 0 && UIInterfaceOrientationIsPortrait(self.hostedInterfaceOrientation)) {
        CGRect frame = self.hostedKeyboardFrame;
        CGSize screen = POHostedCanvasSizeForOrientation(UIInterfaceOrientationPortrait);
        if (!CGRectIsEmpty(frame) && fabs(frame.size.width - screen.width) <= 1) {
            height = MIN(viewport.height, frame.size.height * viewport.width / screen.width);
        }
    }
    if (fabs(height - self.viewportKeyboardHeight) <= 0.5) return;
    self.viewportKeyboardHeight = height;
    FBScene *scene = self.hostedScene;
    [self mutateSettingsForScene:scene withBlock:^(id settings) {
        [self enforceHostedServerFrameOnSettings:settings scene:scene];
    }];
}

- (CGSize)hostedCanvasSizeForOrientation:(UIInterfaceOrientation)orientation {
    return POSceneCanvas(self.windowGeometry, orientation, self.portraitViewportInsets);
}

- (void)setWindowGeometry:(POWindowGeometry)geometry forBundleId:(NSString *)bundleId {
    FBScene *scene = self.hostedScene;
    if (!self.isForegroundLeaseActive || ![self.hostedBundleId isEqualToString:bundleId]) return;
    POWindowGeometry previous = self.windowGeometry;
    self.windowGeometry = geometry;
    CGSize size = geometry.portraitViewport;
    if (CGSizeEqualToSize(previous.portraitViewport, size) &&
        CGSizeEqualToSize(previous.nativePortraitSize, geometry.nativePortraitSize)) return;
    self.viewportKeyboardHeight = 0;
    [self mutateSettingsForScene:scene withBlock:^(id settings) {
        if (CGSizeEqualToSize(size, CGSizeZero)) {
            CGRect frame = scene == self.systemHostedSnapshotScene && !CGRectIsEmpty(self.systemHostedOriginalFrame)
                ? self.systemHostedOriginalFrame : POCanonicalApplicationSceneFrame(settings);
            [settings setFrame:frame];
            [settings setSafeAreaInsetsPortrait:self.portraitViewportInsets];
        }
        [self enforceHostedServerFrameOnSettings:settings scene:scene];
    }];
    [self publishUpdatedSceneStacks];
}

- (void)setPresentationInterfaceOrientation:(UIInterfaceOrientation)orientation {
    if (_presentationInterfaceOrientation != orientation) self.ios26HostedContentStableSince = 0;
    _presentationInterfaceOrientation = orientation;
    if (POSystemMajorVersion() < 26 ||
        !self.publishedSceneStack ||
        !POIsConcreteInterfaceOrientation(self.publishedSceneStackOrientation) ||
        !POIsConcreteInterfaceOrientation(orientation)) {
        return;
    }
    if (self.ios26PresentationContainer) {
        SEL setContextSelector = NSSelectorFromString(@"_setPresentationContext:");
        id context = POCreateIOS26ScenePresentationContext(self.publishedSceneStackOrientation,
                                                           orientation);
        if (context && [self.ios26PresentationContainer respondsToSelector:setContextSelector]) {
            UIView *container = self.ios26PresentationContainer;
            UIView *sceneStack = self.publishedSceneStack;
            [UIView performWithoutAnimation:^{
                self.ios26PresentationContext = context;
                ((void (*)(id, SEL, id))objc_msgSend)(container, setContextSelector, context);
                container.frame = sceneStack.bounds;
                [container setNeedsLayout];
                [container layoutIfNeeded];
                PONormalizeIOS26PresentationContainerGeometry(container);
            }];
            self.forceNextPublishedSceneStackRebuild = NO;
            return;
        }

        self.forceNextPublishedSceneStackRebuild = YES;
        [self refreshPresentationForCurrentOrientation];
        return;
    }
    for (UIView *hostView in self.publishedSceneStack.subviews) {
        POApplyIOS26HostTransformer(hostView, self.publishedSceneStackOrientation, orientation);
    }
}

- (void)refreshPresentationForCurrentOrientation {
    if (POSystemMajorVersion() < 26 ||
        !self.forceNextPublishedSceneStackRebuild ||
        !self.publishedSceneStack ||
        !self.ios26PresentationContainer) {
        return;
    }
    [self publishUpdatedSceneStacks];
}

- (id)backgroundView {
    return nil;
}

- (id)identifier {
    return self.hostedBundleId ?: kPORequester;
}

- (id)presentationContextForSceneLayerHostContainerView {
    return self.ios26PresentationContext;
}

- (void)invalidateIOS26PresentationContainersInSceneStack:(UIView *)sceneStack {
    if (!sceneStack) {
        return;
    }
    UIView *container = self.ios26PresentationContainer;
    BOOL published = self.publishedSceneStack == sceneStack;
    if (container && (published || [container isDescendantOfView:sceneStack])) {
        POInvalidateIOS26SceneLayerHostContainersInView(container);
        [container removeFromSuperview];
        self.ios26PresentationContainer = nil;
        self.ios26PresentationContext = nil;
    } else if (POSystemMajorVersion() >= 26) {
        POInvalidateIOS26SceneLayerHostContainersInView(sceneStack);
    }
    if (published) {
        self.publishedSceneStack = nil;
        self.publishedGeneration = 0;
        self.publishedMainLayers = nil;
        self.publishedScene = nil;
        self.publishedSceneStackSize = CGSizeZero;
        self.publishedSceneStackOrientation = UIInterfaceOrientationUnknown;
        self.ios26HostedContentStableSince = 0;
    }
}

- (void)recoverIOS26HostedContentAfterOrientationChange {
    if (POSystemMajorVersion() < 26 ||
        !self.isForegroundLeaseActive || !self.hostedScene ||
        self.activeLeaseGeneration == 0) {
        return;
    }

    FBScene *scene = self.hostedScene;
    NSString *bundleId = [self.hostedBundleId copy];
    NSUInteger generation = self.activeLeaseGeneration;
    if (self.ios26HostedContentRecoveryPending) return;
    if ([self sceneHasRenderableMainLayer:scene] &&
        [self isHostedSceneContentReadyForPublication:scene]) {
        self.ios26HostedContentAwaitingInvalidation = YES;
        return;
    }
    self.ios26HostedContentAwaitingInvalidation = NO;
    self.ios26HostedContentRecoveryPending = YES;
    self.ios26HostedContentStableSince = 0;
    NSUInteger token = ++self.ios26HostedContentRecoveryToken;

    [self setForeground:YES forScene:scene];
    [self scheduleIOS26HostedContentRecoveryForScene:scene
                                             bundleId:bundleId
                                           generation:generation
                                                token:token
                                              attempt:0];
}

- (void)scheduleIOS26HostedContentRecoveryForScene:(FBScene *)scene
                                          bundleId:(NSString *)bundleId
                                        generation:(NSUInteger)generation
                                             token:(NSUInteger)token
                                           attempt:(NSUInteger)attempt {
    static const NSTimeInterval delays[] = {
        0.016, 0.033, 0.066, 0.12, 0.25, 0.5, 1.0, 2.0, 4.0, 8.0
    };
    static const NSUInteger delayCount = sizeof(delays) / sizeof(delays[0]);
    if (attempt >= delayCount) return;

    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(delays[attempt] * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!scene || !strongSelf || !strongSelf.ios26HostedContentRecoveryPending ||
            strongSelf.ios26HostedContentRecoveryToken != token ||
            !strongSelf.isForegroundLeaseActive || strongSelf.hostedScene != scene ||
            strongSelf.activeLeaseGeneration != generation ||
            ![strongSelf.hostedBundleId isEqualToString:bundleId]) {
            return;
        }

        if ([strongSelf isHostedSceneContentReadyForPublication:scene]) {
            [strongSelf publishUpdatedSceneStacks];
        }
        if (strongSelf.ios26HostedContentRecoveryPending &&
            strongSelf.ios26HostedContentRecoveryToken == token) {
            [strongSelf scheduleIOS26HostedContentRecoveryForScene:scene
                                                            bundleId:bundleId
                                                          generation:generation
                                                               token:token
                                                             attempt:attempt + 1];
        }
    });
}

+ (NSString *)activeHostedBundleId{
    ContextHostManager *manager = [self sharedInstance];
    return manager.isForegroundLeaseActive ? manager.hostedBundleId : nil;
}

- (NSString *)activeHostedBundleId{
    return self.isForegroundLeaseActive ? self.hostedBundleId : nil;
}

+ (NSString *)sceneIdentityStringFromSettings:(id)settings {
    Method method = class_getInstanceMethod(object_getClass(settings), @selector(identifier));
    NSString *identifier = POSceneIdentityStringFromGetter(settings, method, @selector(identifier));
    return identifier;
}

+ (NSString *)privateSceneIdentityStringFromSettings:(id)settings {
    for (NSString *key in @[ @"_identifier", @"_sceneIdentifier", @"_bundleIdentifier", @"_persistentIdentifier" ]) {
        NSString *identifier = POSceneIdentityStringForKey(settings, key);
        if (identifier) {
            return identifier;
        }
    }
    return nil;
}

+ (BOOL)shouldKeepForegroundForIdentifier:(NSString *)identifier{
    if (identifier.length == 0) {
        return NO;
    }
    POSplitSessionController *splitSession = [POSplitSessionController sharedInstance];
    if (splitSession.isActive && splitSession.baseSceneRequiresForegroundProtection &&
        splitSession.baseSceneIdentifier.length > 0 &&
        [identifier isEqualToString:splitSession.baseSceneIdentifier]) {
        return YES;
    }
    ContextHostManager *manager = [self sharedInstance];
    if (!manager.isForegroundLeaseActive) {
        return NO;
    }
    NSString *bundleId = manager.hostedBundleId;
    if (bundleId.length == 0) {
        return NO;
    }
    return POSceneIdentifierMatchesBundleIdentifier(identifier, bundleId);
}

- (BOOL)isActiveHostedScene:(FBScene *)scene {
    return scene && self.isForegroundLeaseActive && self.hostedScene == scene;
}

// 已符合托管条件的系统更新原样转发，避免再次触发三个前台状态回调。
- (BOOL)canForwardSettingsUnchanged:(UIMutableApplicationSceneSettings *)settings forScene:(FBScene *)scene {
    NSUInteger generation = self.activeLeaseGeneration;
    if (![self isActiveHostedScene:scene] || !generation || self.publishedGeneration != generation) return NO;
    if (!self.runtimeHostedOrientationAuthorityActive || self.ios26HostedContentRecoveryPending ||
        self.ios26HostedContentAwaitingInvalidation || !settings || POSystemMajorVersion() < 16 ||
        PODeviceIdiom() != UIUserInterfaceIdiomPhone || self.windowGeometry.portraitViewport.width > 0) return NO;
    UIInterfaceOrientation orientation = self.hostedInterfaceOrientation;
    if (!POIsConcreteInterfaceOrientation(orientation)) return NO;
    @try {
        if ([settings respondsToSelector:@selector(isBackgrounded)]) {
            if ([settings isBackgrounded]) return NO;
        } else if (![settings respondsToSelector:@selector(backgrounded)] || [settings backgrounded]) return NO;
        if (![settings respondsToSelector:@selector(isForeground)] || ![settings isForeground] ||
            ![settings respondsToSelector:@selector(deactivationReasons)] || [settings deactivationReasons] ||
            POInterfaceOrientationFromSettings(settings) != orientation ||
            ![settings respondsToSelector:@selector(deviceOrientation)] ||
            [settings deviceOrientation] != PODeviceOrientationForInterface(orientation) ||
            !CGRectEqualToRect([settings frame], (CGRect){CGPointZero, self.windowGeometry.nativePortraitSize})) return NO;
        if (@available(iOS 27.0, *)) {
            if (![settings respondsToSelector:@selector(interfaceOrientationMode)] || [settings interfaceOrientationMode] != 2 ||
                ![settings respondsToSelector:@selector(interfaceOrientationMapResolver)] || [settings interfaceOrientationMapResolver] ||
                ![settings respondsToSelector:@selector(preferredKeyboardNamespaceIdentifier)] || [settings preferredKeyboardNamespaceIdentifier] ||
                ![settings respondsToSelector:@selector(sceneFrameInKeyboardReferenceSpace)] ||
                !CGRectEqualToRect([settings sceneFrameInKeyboardReferenceSpace], CGRectZero)) return NO;
        }
        if (self.activeLeaseGeneration != generation || ![self isActiveHostedScene:scene] ||
            self.hostedInterfaceOrientation != orientation) return NO;
        return YES;
    } @catch (__unused NSException *exception) {
        return NO;
    }
}

- (id)foregroundSettings:(id)settings forScene:(FBScene *)scene {
    @try {
        if ([self canForwardSettingsUnchanged:settings forScene:scene]) return settings;
        id updated = [settings mutableCopy] ?: settings;
        if ([updated respondsToSelector:@selector(setForeground:)]) [updated setForeground:YES];
        if ([updated respondsToSelector:@selector(setBackgrounded:)]) [updated setBackgrounded:NO];
        if ([updated respondsToSelector:@selector(setDeactivationReasons:)]) [updated setDeactivationReasons:0];
        [ContextHostManager reconcileHostedInterfaceOrientationInSettings:updated forScene:scene];
        return updated;
    } @catch (__unused NSException *exception) {
        return settings;
    }
}

+ (BOOL)shouldKeepForegroundForScene:(FBScene *)scene{
    if (!scene) {
        return NO;
    }
    ContextHostManager *manager = [self sharedInstance];
    if ([manager isActiveHostedScene:scene]) return YES;
    POSplitSessionController *splitSession = [POSplitSessionController sharedInstance];
    if (splitSession.baseSceneRequiresForegroundProtection && [splitSession matchesBaseScene:scene]) {
        return YES;
    }
    if (!manager.isForegroundLeaseActive) return NO;
    NSString *identifier = nil;
    if ([scene respondsToSelector:@selector(identifier)]) {
        identifier = [scene identifier];
    }
    return [self shouldKeepForegroundForIdentifier:identifier];
}

+ (id)prepareNativeSceneSettingsIfNeeded:(id)settings forScene:(FBScene *)scene {
    ContextHostManager *manager = [self sharedInstance];
    if (!settings || !scene || manager.isForegroundLeaseActive ||
        scene != manager.ownedHostedScene || manager.ownedHostedBundleId.length == 0) {
        return settings;
    }
    BOOL foreground = NO;
    SEL foregroundSelector = NSSelectorFromString(@"isForeground");
    if ([settings respondsToSelector:foregroundSelector]) {
        foreground = ((BOOL (*)(id, SEL))objc_msgSend)(settings, foregroundSelector);
    }
    if (!foreground) {
        return settings;
    }

    NSString *bundleId = [manager.ownedHostedBundleId copy];
    if (![manager isCanonicalDefaultScene:scene bundleId:bundleId]) {
        return settings;
    }
    if ([manager.ownedCanonicalSceneAwaitingLeaseBundleId isEqualToString:bundleId]) {
        return settings;
    }

    id mutableSettings = [settings mutableCopy] ?: settings;
    CGRect canonicalFrame = POCanonicalApplicationSceneFrame(mutableSettings);
    SEL setFrameSelector = NSSelectorFromString(@"setFrame:");
    if ([mutableSettings respondsToSelector:setFrameSelector]) {
        ((void (*)(id, SEL, CGRect))objc_msgSend)(mutableSettings, setFrameSelector, canonicalFrame);
    }
    POClearHostedOrientationMapFromSettings(mutableSettings);

    UIInterfaceOrientation requestedOrientation = POInterfaceOrientationFromSettings(mutableSettings);
    UIInterfaceOrientationMask supportedMask = [POApplicationHelper supportedInterfaceOrientationsForBundleId:bundleId];
    if (!POOrientationMaskContainsOrientation(supportedMask, requestedOrientation)) {
        UIInterfaceOrientation nativeOrientation = POHostedOrientation(supportedMask, UIInterfaceOrientationUnknown);
        if (POIsConcreteInterfaceOrientation(nativeOrientation)) {
            POSetInterfaceOrientationOnSettings(mutableSettings, nativeOrientation);
        }
    }

    [manager relinquishOwnedHostedSceneCacheForBundleId:bundleId];
    return mutableSettings;
}

+ (id)primePendingSceneRemnantSettings:(id)settings remnant:(id)remnant {
    ContextHostManager *manager = [self sharedInstance];
    NSString *bundleId = manager.pendingRemnantReconnectBundleId;
    if (!settings || !remnant || bundleId.length == 0) {
        return settings;
    }

    NSString *settingsIdentity = [self sceneIdentityStringFromSettings:settings] ?:
        [self privateSceneIdentityStringFromSettings:settings];
    BOOL matches = POSceneIdentifierMatchesBundleIdentifier(settingsIdentity, bundleId) ||
        POObjectShallowGraphMentionsBundleIdentifier(remnant, bundleId);
    if (!matches) {
        return settings;
    }

    UIInterfaceOrientation targetOrientation = [manager preferredHostedInterfaceOrientationForBundleId:bundleId];
    if (!POIsConcreteInterfaceOrientation(targetOrientation) ||
        ![manager requiresOwnedHostedSceneForBundleId:bundleId]) {
        manager.pendingRemnantReconnectBundleId = nil;
        return settings;
    }

    id mutableSettings = [settings mutableCopy] ?: settings;
    CGRect sceneFrame = POInitialSceneFrame(mutableSettings, targetOrientation);
    SEL setFrameSelector = NSSelectorFromString(@"setFrame:");
    if ([mutableSettings respondsToSelector:setFrameSelector]) {
        ((void (*)(id, SEL, CGRect))objc_msgSend)(mutableSettings, setFrameSelector, sceneFrame);
    }
    if ([mutableSettings respondsToSelector:@selector(setForeground:)]) {
        [mutableSettings setForeground:YES];
    }
    if ([mutableSettings respondsToSelector:@selector(setBackgrounded:)]) {
        [mutableSettings setBackgrounded:NO];
    }
    if ([mutableSettings respondsToSelector:@selector(setDeactivationReasons:)]) {
        [mutableSettings setDeactivationReasons:0];
    }
    POSetInterfaceOrientationOnSettings(mutableSettings, targetOrientation);
    POApplyCrossOrientationMapToSettings(mutableSettings, targetOrientation);
    manager.remnantReconnectClaimBundleId = [bundleId copy];
    return mutableSettings;
}

+ (void)completePendingSceneRemnantReconnect:(FBScene *)scene {
    ContextHostManager *manager = [self sharedInstance];
    NSString *bundleId = manager.remnantReconnectClaimBundleId;
    if (bundleId.length == 0) {
        return;
    }

    NSString *identifier = scene && [scene respondsToSelector:@selector(identifier)]
        ? [scene identifier]
        : nil;
    BOOL matches = scene && POSceneIdentifierMatchesBundleIdentifier(identifier, bundleId);
    if (matches) {
        if (manager.ownedHostedScene && manager.ownedHostedScene != scene) {
            NSString *oldBundleId = [manager.ownedHostedBundleId copy];
            if ([manager isCanonicalDefaultScene:manager.ownedHostedScene bundleId:oldBundleId]) {
                [manager relinquishOwnedHostedSceneCacheForBundleId:oldBundleId];
            } else {
                [manager abandonOwnedHostedSceneForBundleId:oldBundleId];
            }
        }
        manager.ownedHostedScene = scene;
        manager.ownedHostedBundleId = [bundleId copy];
        manager.ownedHostedSceneServerFrameCanonicalized =
            POSystemMajorVersion() == 15;
        manager.ownedHostedSceneCapabilityProven = NO;
        manager.ownedHostedProcessPID = [manager pidForBundleId:bundleId];
        manager.ownedCanonicalSceneAwaitingLeaseBundleId = [bundleId copy];
        manager.pendingRemnantReconnectBundleId = nil;
    }
    manager.remnantReconnectClaimBundleId = nil;
}

+ (void)reconcileHostedInterfaceOrientationInSettings:(id)settings forScene:(FBScene *)scene {
    ContextHostManager *manager = [self sharedInstance];
    if (!manager.isForegroundLeaseActive || scene != manager.hostedScene) {
        return;
    }
    UIInterfaceOrientation desiredOrientation = manager.hostedInterfaceOrientation;
    BOOL usesDeviceOrientation = manager.runtimeHostedOrientationAuthorityActive &&
        POSystemMajorVersion() == 15;
    if (usesDeviceOrientation || !POIsConcreteInterfaceOrientation(desiredOrientation)) {
        desiredOrientation = [manager preferredHostedInterfaceOrientationForBundleId:manager.hostedBundleId];
    }
    if (manager.runtimeHostedOrientationAuthorityActive) {
        if (usesDeviceOrientation) {
            POSetDeviceOrientationOnSettings(settings, desiredOrientation);
        } else {
            POSetInterfaceOrientationOnSettings(settings, desiredOrientation);
        }
        [manager enforceHostedServerFrameOnSettings:settings scene:scene];
        return;
    }

    if (!POIsConcreteInterfaceOrientation(desiredOrientation)) {
        return;
    }

    BOOL orientationChanged = desiredOrientation != manager.hostedInterfaceOrientation;
    if (orientationChanged) {
        manager.hostedInterfaceOrientation = desiredOrientation;
    }
    POSetInterfaceOrientationOnSettings(settings, desiredOrientation);
    [manager enforceHostedServerFrameOnSettings:settings scene:scene];
    if (!orientationChanged) {
        return;
    }

    [manager scheduleHostedOrientationPublicationForScene:scene];
}

- (BOOL)isHostedGeometryReadyForScene:(FBScene *)scene bundleId:(NSString *)bundleId {
    UIInterfaceOrientation desiredOrientation = self.hostedInterfaceOrientation;
    BOOL usesIOS15GeometryContract =
        POSystemMajorVersion() == 15;
    if (!POIsConcreteInterfaceOrientation(desiredOrientation)) return YES;
    UIInterfaceOrientation systemOrientation = POCurrentSystemInterfaceOrientation();
    BOOL matchesSystem = POOrientationCategoriesMatch(systemOrientation, desiredOrientation);
    if (matchesSystem && (self.runtimeHostedOrientationAuthorityActive ||
        POSystemMajorVersion() < 27)) return YES;

    id clientSettings = POClientSettingsForScene(scene);
    UIInterfaceOrientation effectiveOrientation = POEffectiveInterfaceOrientationFromClientSettings(clientSettings);
    if (matchesSystem && !POIsConcreteInterfaceOrientation(effectiveOrientation)) return YES;
    UIInterfaceOrientationMask clientMask = POSupportedInterfaceOrientationsFromClientSettings(clientSettings);
    if (!usesIOS15GeometryContract && !clientMask) {
        clientMask = [POApplicationHelper supportedInterfaceOrientationsForBundleId:bundleId];
    }
    UIInterfaceOrientation preferredOrientation =
        POPreferredInterfaceOrientationFromClientSettings(clientSettings);
    UIInterfaceOrientation clientOrientation = UIInterfaceOrientationUnknown;
    if (POIsConcreteInterfaceOrientation(effectiveOrientation) &&
        (clientMask == 0 || POOrientationMaskContainsOrientation(clientMask, effectiveOrientation))) {
        clientOrientation = effectiveOrientation;
    } else if (POIsConcreteInterfaceOrientation(preferredOrientation) &&
               (clientMask == 0 || POOrientationMaskContainsOrientation(clientMask, preferredOrientation))) {
        clientOrientation = preferredOrientation;
    }

    UIInterfaceOrientation serverOrientation = UIInterfaceOrientationUnknown;
    @try {
        id sceneSettings = [scene respondsToSelector:@selector(settings)] ? [scene settings] : nil;
        serverOrientation = POInterfaceOrientationFromSettings(sceneSettings);
    } @catch (NSException *exception) {
    }

    BOOL clientOrientationCompatible =
        POOrientationCategoriesMatch(clientOrientation, desiredOrientation);
    BOOL serverOrientationCompatible = self.runtimeHostedOrientationAuthorityActive ||
        !POIsConcreteInterfaceOrientation(serverOrientation) ||
        POOrientationCategoriesMatch(serverOrientation, desiredOrientation);
    return clientOrientationCompatible && serverOrientationCompatible;
}

- (BOOL)isHostedSceneContentReadyForPublication:(FBScene *)scene {
    if (!scene) {
        return NO;
    }
    SEL contentStateSelector = NSSelectorFromString(@"contentState");
    if (![scene respondsToSelector:contentStateSelector]) {
        return YES;
    }
    NSInteger contentState = ((NSInteger (*)(id, SEL))objc_msgSend)(scene, contentStateSelector);
    return contentState == 2;
}

-(FBScene *)probeSceneForBundleId:(NSString *)bundleId{
    if (bundleId.length == 0) {
        return nil;
    }
    if (self.ownedHostedScene && [self.ownedHostedBundleId isEqualToString:bundleId]) {
        BOOL valid = ![self.ownedHostedScene respondsToSelector:@selector(isValid)] ||
            [(id)self.ownedHostedScene isValid];
        BOOL processAlive = [self isProcessRunningForBundleId:bundleId];
        if (valid && processAlive) {
            return self.ownedHostedScene;
        }
        [self abandonOwnedHostedSceneForBundleId:bundleId];
    }
    FBScene *scene = [self sceneForBundleId:bundleId];
    if (scene && [scene respondsToSelector:@selector(isValid)] && ![(id)scene isValid]) {
        return nil;
    }
    if (scene) {
        [self.bootstrappedProcessPIDs removeObjectForKey:bundleId];
    }
    return scene;
}

-(BOOL)isProcessRunningForBundleId:(NSString *)bundleId{
    return bundleId.length > 0 && [self pidForBundleId:bundleId] > 0;
}

-(int)processIdentifierForBundleId:(NSString *)bundleId{
    return bundleId.length > 0 ? [self pidForBundleId:bundleId] : 0;
}

- (UIInterfaceOrientation)preferredHostedInterfaceOrientationForBundleId:(NSString *)bundleId {
    UIInterfaceOrientationMask mask = [POApplicationHelper supportedInterfaceOrientationsForBundleId:bundleId];
    if (mask & (UIInterfaceOrientationMaskPortrait | UIInterfaceOrientationMaskPortraitUpsideDown)) {
        return POHostedOrientation(mask, UIInterfaceOrientationUnknown);
    }
    return POHostedOrientation(mask, POCurrentSystemInterfaceOrientation());
}

- (BOOL)requiresCrossOrientationHostingForBundleId:(NSString *)bundleId {
    UIInterfaceOrientation system = POCurrentSystemInterfaceOrientation();
    UIInterfaceOrientationMask mask = [POApplicationHelper supportedInterfaceOrientationsForBundleId:bundleId];
    return POIsConcreteInterfaceOrientation(system) && !POOrientationCategoriesMatch(system, POHostedOrientation(mask, system));
}

- (BOOL)requiresOwnedHostedSceneForBundleId:(NSString *)bundleId {
    UIInterfaceOrientationMask mask = [POApplicationHelper supportedInterfaceOrientationsForBundleId:bundleId];
    CGSize canonical = POCanonicalApplicationSceneFrame(nil).size;
    CGSize portrait = CGSizeMake(MIN(canonical.width, canonical.height), MAX(canonical.width, canonical.height));
    UIInterfaceOrientation target = POHostedOrientation(mask, UIInterfaceOrientationUnknown);
    if (POSceneSizesMatch(POCanvasInOrientation(portrait, target), canonical)) return NO;
    UIInterfaceOrientation system = POCurrentSystemInterfaceOrientation();
    return POIsConcreteInterfaceOrientation(system) && !POOrientationCategoriesMatch(system, target);
}

-(void)requestProcessBootstrapForBundleId:(NSString *)bundleId{
    if (bundleId.length == 0 ||
        ![POApplicationHelper isUserFacingApplicationBundleId:bundleId] ||
        [self isProcessRunningForBundleId:bundleId]) {
        return;
    }
    @try {
        Class identityClass = NSClassFromString(@"RBSProcessIdentity");
        Class contextClass = NSClassFromString(@"FBMutableProcessExecutionContext");
        Class processManagerClass = NSClassFromString(@"FBProcessManager");
        id identity = [identityClass identityForEmbeddedApplicationIdentifier:bundleId];
        id context = [contextClass new];
        [context setIdentity:identity];

        id processManager = [processManagerClass sharedInstance];
        id process = nil;
        SEL modernBootstrapSelector = NSSelectorFromString(@"_bootstrapProcessWithExecutionContext:synchronously:error:");
        SEL legacyBootstrapSelector = NSSelectorFromString(@"_bootstrapProcessWithIdentity:executionContext:");
        if ([processManager respondsToSelector:modernBootstrapSelector]) {
            NSError *error = nil;
            BOOL synchronousBootstrap =
                POSystemMajorVersion() != 15;
            process = ((id (*)(id, SEL, id, BOOL, NSError **))objc_msgSend)(
                processManager, modernBootstrapSelector, context, synchronousBootstrap, &error);
        } else if ([processManager respondsToSelector:legacyBootstrapSelector]) {
            process = ((id (*)(id, SEL, id, id))objc_msgSend)(
                processManager, legacyBootstrapSelector, identity, context);
        }

        int pid = 0;
        SEL pidSelector = NSSelectorFromString(@"pid");
        if ([process respondsToSelector:pidSelector]) {
            pid = ((int (*)(id, SEL))objc_msgSend)(process, pidSelector);
        }
        if (pid <= 0) {
            pid = [self pidForBundleId:bundleId];
        }
        if (process && pid > 0) {
            if (!self.bootstrappedProcessPIDs) {
                self.bootstrappedProcessPIDs = [NSMutableDictionary dictionary];
            }
            self.bootstrappedProcessPIDs[bundleId] = @(pid);
            if (self.ownedHostedScene && [self.ownedHostedBundleId isEqualToString:bundleId]) {
                self.ownedHostedProcessPID = pid;
            }
        }
    } @catch (NSException *exception) {
    }
}

-(void)requestPreparationForBundleId:(NSString *)bundleId{
    if (bundleId.length == 0 ||
        ![POApplicationHelper isUserFacingApplicationBundleId:bundleId]) {
        return;
    }
    if ([self requiresOwnedHostedSceneForBundleId:bundleId]) {
        [self requestProcessBootstrapForBundleId:bundleId];
        return;
    }
    [self requestSystemDefaultScenePreparationForBundleId:bundleId];
}

-(void)requestSystemDefaultScenePreparationForBundleId:(NSString *)bundleId{
    if (bundleId.length == 0 ||
        ![POApplicationHelper isUserFacingApplicationBundleId:bundleId]) {
        return;
    }
    if ([self.pendingRemnantReconnectBundleId isEqualToString:bundleId]) {
        self.pendingRemnantReconnectBundleId = nil;
        self.remnantReconnectClaimBundleId = nil;
    }
    [[UIApplication sharedApplication] launchApplicationWithIdentifier:bundleId suspended:YES];
}

-(void)requestCrossOrientationSystemDefaultScenePreparationForBundleId:(NSString *)bundleId{
    if (bundleId.length == 0 ||
        ![POApplicationHelper isUserFacingApplicationBundleId:bundleId]) {
        return;
    }
    [self prepareHostingIntentForBundleId:bundleId];
    [[UIApplication sharedApplication] launchApplicationWithIdentifier:bundleId suspended:YES];
}

-(void)prepareHostingIntentForBundleId:(NSString *)bundleId{
    self.pendingRemnantReconnectBundleId = nil;
    self.remnantReconnectClaimBundleId = nil;
    self.ownedCanonicalSceneAwaitingLeaseBundleId = nil;
    if (bundleId.length == 0 ||
        ![POApplicationHelper isUserFacingApplicationBundleId:bundleId]) {
        return;
    }

    if (self.isForegroundLeaseActive && [self.hostedBundleId isEqualToString:bundleId]) {
        BOOL processAlive = [self isProcessRunningForBundleId:bundleId];
        BOOL sceneValid = self.hostedScene != nil &&
            (![self.hostedScene respondsToSelector:@selector(isValid)] || [(id)self.hostedScene isValid]);
        if (!processAlive || !sceneValid) {
            [self endForegroundLease:POLeaseEndDiscard];
        }
    }

    if (self.ownedHostedScene && ![self.ownedHostedBundleId isEqualToString:bundleId]) {
        NSString *oldBundleId = [self.ownedHostedBundleId copy];
        if ([self isCanonicalDefaultScene:self.ownedHostedScene bundleId:oldBundleId]) {
            [self relinquishOwnedHostedSceneCacheForBundleId:oldBundleId];
        } else {
            [self abandonOwnedHostedSceneForBundleId:oldBundleId];
        }
    }

    if (![self requiresOwnedHostedSceneForBundleId:bundleId]) {
        return;
    }

    BOOL processRunning = [self isProcessRunningForBundleId:bundleId];
    if (!processRunning) {
        self.pendingRemnantReconnectBundleId = [bundleId copy];
    }
    FBScene *existingScene = [self canonicalDefaultSceneForBundleId:bundleId];
    BOOL validExistingScene = existingScene != nil &&
        (![existingScene respondsToSelector:@selector(isValid)] || [(id)existingScene isValid]);

    if (processRunning && validExistingScene) {
        return;
    }

    if (!processRunning && validExistingScene) {
        [self invalidateStaleCanonicalSceneWithoutProcess:existingScene bundleId:bundleId];
    }
}

-(BOOL)isOwnedHostedScene:(FBScene *)scene bundleId:(NSString *)bundleId{
    return scene && scene == self.ownedHostedScene && bundleId.length > 0 &&
        [self.ownedHostedBundleId isEqualToString:bundleId];
}

-(FBScene *)createHostedSceneForBundleId:(NSString *)bundleId{
    if (bundleId.length == 0 ||
        ![POApplicationHelper isUserFacingApplicationBundleId:bundleId] ||
        ![self requiresOwnedHostedSceneForBundleId:bundleId]) {
        return nil;
    }
    if (POSystemMajorVersion() < 26 &&
        ![self isProcessRunningForBundleId:bundleId]) {
        return nil;
    }
    if (self.ownedHostedScene && [self.ownedHostedBundleId isEqualToString:bundleId]) {
        BOOL valid = ![self.ownedHostedScene respondsToSelector:@selector(isValid)] ||
            [(id)self.ownedHostedScene isValid];
        if (valid && [self isProcessRunningForBundleId:bundleId]) {
            return self.ownedHostedScene;
        }
        [self abandonOwnedHostedSceneForBundleId:bundleId];
    }
    if (self.ownedHostedScene) {
        NSString *oldBundleId = [self.ownedHostedBundleId copy];
        if ([self isCanonicalDefaultScene:self.ownedHostedScene bundleId:oldBundleId]) {
            [self relinquishOwnedHostedSceneCacheForBundleId:oldBundleId];
        } else {
            [self abandonOwnedHostedSceneForBundleId:oldBundleId];
        }
    }

    UIInterfaceOrientation orientation = [self preferredHostedInterfaceOrientationForBundleId:bundleId];
    if (!POIsConcreteInterfaceOrientation(orientation)) {
        return nil;
    }

    FBScene *existingScene = [self canonicalDefaultSceneForBundleId:bundleId];
    NSString *existingIdentifier = [existingScene respondsToSelector:@selector(identifier)]
        ? [existingScene identifier]
        : nil;
    BOOL existingSceneValid = existingScene &&
        (![existingScene respondsToSelector:@selector(isValid)] || [(id)existingScene isValid]);
    BOOL existingSceneMatchesBundle =
        POSceneIdentifierMatchesBundleIdentifier(existingIdentifier, bundleId);
    if (existingSceneValid && existingSceneMatchesBundle) {
        id clientSettings = POClientSettingsForScene(existingScene);
        UIInterfaceOrientation clientOrientation = POEffectiveInterfaceOrientationFromClientSettings(clientSettings);
        if (!POIsConcreteInterfaceOrientation(clientOrientation)) {
            clientOrientation = POInterfaceOrientationFromSettings(clientSettings);
        }
        if (!POIsConcreteInterfaceOrientation(clientOrientation)) {
            clientOrientation = POPreferredInterfaceOrientationFromClientSettings(clientSettings);
        }

        BOOL clientCompatible = POIsConcreteInterfaceOrientation(clientOrientation) &&
            POOrientationCategoriesMatch(clientOrientation, orientation);
        if (clientCompatible) {
            BOOL canonicalDefault = [self isCanonicalDefaultScene:existingScene bundleId:bundleId];
            self.ownedHostedScene = existingScene;
            self.ownedHostedBundleId = [bundleId copy];
            self.ownedCanonicalSceneAwaitingLeaseBundleId = canonicalDefault ? [bundleId copy] : nil;
            self.ownedHostedSceneServerFrameCanonicalized =
                POSystemMajorVersion() == 15 && canonicalDefault;
            self.ownedHostedSceneCapabilityProven = NO;
            self.ownedHostedProcessPID = 0;
            return existingScene;
        }

        if (existingScene == self.systemHostedSnapshotScene) {
            [self clearSystemHostedSettingsSnapshot];
        }
        SEL invalidateSelector = NSSelectorFromString(@"invalidate");
        if ([existingScene respondsToSelector:invalidateSelector]) {
            ((void (*)(id, SEL))objc_msgSend)(existingScene, invalidateSelector);
        }
    }

    @try {
        Class definitionClass = NSClassFromString(@"FBSMutableSceneDefinition");
        Class sceneIdentityClass = NSClassFromString(@"FBSSceneIdentity");
        Class clientIdentityClass = NSClassFromString(@"FBSSceneClientIdentity");
        Class parametersClass = NSClassFromString(@"FBSMutableSceneParameters");
        Class sceneManagerClass = NSClassFromString(@"FBSceneManager");
        id definition = [definitionClass definition];
        NSString *identifier = [NSString stringWithFormat:@"sceneID:%@-default", bundleId];
        [definition setIdentity:[sceneIdentityClass identityForIdentifier:identifier]];
        [definition setClientIdentity:[clientIdentityClass identityForBundleID:bundleId]];
        id specification = [UIApplicationSceneSpecification specification];
        [definition setSpecification:specification];

        id parameters = [parametersClass parametersForSpecification:specification];
        UIMutableApplicationSceneSettings *settings = [UIMutableApplicationSceneSettings new];
        SEL displayConfigurationSelector = NSSelectorFromString(@"displayConfiguration");
        if ([UIScreen.mainScreen respondsToSelector:displayConfigurationSelector]) {
            id displayConfiguration = ((id (*)(id, SEL))objc_msgSend)(UIScreen.mainScreen,
                                                                      displayConfigurationSelector);
            [settings setDisplayConfiguration:displayConfiguration];
        }
        [settings setFrame:POInitialSceneFrame(settings, orientation)];
        [settings setForeground:YES];
        if ([settings respondsToSelector:@selector(setBackgrounded:)]) {
            [settings setBackgrounded:NO];
        }
        [settings setDeviceOrientationEventsEnabled:YES];
        POSetInterfaceOrientationOnSettings(settings, orientation);
        POApplyCrossOrientationMapToSettings(settings, orientation);
        [parameters setSettings:settings];

        UIMutableApplicationSceneClientSettings *clientSettings =
            [UIMutableApplicationSceneClientSettings new];
        [clientSettings setInterfaceOrientation:orientation];
        [parameters setClientSettings:clientSettings];

        id scene = [[sceneManagerClass sharedInstance] createSceneWithDefinition:definition
                                                               initialParameters:parameters];
        if (!scene) {
            return nil;
        }
        self.ownedHostedScene = scene;
        self.ownedHostedBundleId = [bundleId copy];
        self.ownedCanonicalSceneAwaitingLeaseBundleId =
            [self isCanonicalDefaultScene:scene bundleId:bundleId] ? [bundleId copy] : nil;
        self.ownedHostedSceneServerFrameCanonicalized =
            POSystemMajorVersion() == 15;
        self.ownedHostedSceneCapabilityProven = NO;
        NSNumber *bootstrappedPID = self.bootstrappedProcessPIDs[bundleId];
        int currentPID = [self pidForBundleId:bundleId];
        self.ownedHostedProcessPID = bootstrappedPID.intValue == currentPID ? currentPID : 0;
        return scene;
    } @catch (NSException *exception) {
        return nil;
    }
}

-(void)activateScene:(FBScene *)scene
         forBundleId:(NSString *)bundleId
          generation:(NSUInteger)generation{
    if ([self isForegroundLeaseActiveForScene:scene bundleId:bundleId generation:generation]) {
        if (_awaitingForegroundCompletion && ![self sceneHasRenderableMainLayer:scene]) return;
        [self publishPresentationForScene:scene bundleId:bundleId generation:generation];
        return;
    }
    if (!scene || bundleId.length == 0 || generation == 0 ||
        ![POApplicationHelper isUserFacingApplicationBundleId:bundleId]) {
        return;
    }
    if ([self requiresOwnedHostedSceneForBundleId:bundleId] &&
        ![self isCanonicalDefaultScene:scene bundleId:bundleId]) {
        return;
    }
    if ([scene respondsToSelector:@selector(isValid)] && ![(id)scene isValid]) {
        return;
    }

    BOOL sameHostIdentity = self.isForegroundLeaseActive &&
        self.hostedScene == scene && [self.hostedBundleId isEqualToString:bundleId];
    if (sameHostIdentity) {
        [self resetContentRecovery];
        self.activeLeaseGeneration = generation;
        if (!POIsConcreteInterfaceOrientation(self.hostedInterfaceOrientation)) {
            self.hostedInterfaceOrientation = [self preferredHostedInterfaceOrientation];
            [self setForeground:YES forScene:scene];
        }

        [self ensureLeaseResourcesForScene:scene bundleId:bundleId generation:generation];
        [self publishPresentationForScene:scene bundleId:bundleId generation:generation];
        return;
    }

    if (self.isForegroundLeaseActive) {
        [self releaseForegroundLeaseForTargetSwitch];
    } else {
        [self releaseProcessAssertion];
        [self stopObservingLayerManager];
        if (self.hostedFallbackHostManager) {
            [self.hostedFallbackHostManager disableHostingForRequester:kPORequester];
        }
    }

    UIInterfaceOrientation activationTargetOrientation = [self preferredHostedInterfaceOrientation];
    id activationClientSettings = POClientSettingsForScene(scene);
    UIInterfaceOrientationMask supported = POSupportedInterfaceOrientationsFromClientSettings(activationClientSettings);
    if (POSystemMajorVersion() >= 16 && supported &&
        !POOrientationMaskContainsOrientation(supported, activationTargetOrientation)) {
        UIInterfaceOrientation requested = PORuntimeInterfaceOrientationFromClientSettings(activationClientSettings);
        if (POIsConcreteInterfaceOrientation(requested)) activationTargetOrientation = requested;
    }
    self.windowGeometry = [self.sceneDelegate windowGeometryForBundleId:bundleId];

    [self prepareSystemDefaultSceneForHosting:scene bundleId:bundleId];
    self.foregroundLeaseActive = YES;
    self.activeLeaseGeneration = generation;
    self.hostedScene = scene;
    id sceneSettings = scene.settings;
    self.originalPortraitInsets = [sceneSettings respondsToSelector:@selector(safeAreaInsetsPortrait)]
        ? [sceneSettings safeAreaInsetsPortrait] : UIEdgeInsetsZero;
    self.hostedBundleId = [bundleId copy];
    if (scene == self.ownedHostedScene &&
        [self.ownedCanonicalSceneAwaitingLeaseBundleId isEqualToString:bundleId]) {
        self.ownedCanonicalSceneAwaitingLeaseBundleId = nil;
    }
    [self startObservingHostedSceneEvents:scene];
    self.hostedLayerManager = nil;
    self.hostedFallbackHostManager = nil;
    self.activeSurfaceSourceOrientation = self.windowGeometry.cardOrientation;
    self.hostedInterfaceOrientation = POIsConcreteInterfaceOrientation(activationTargetOrientation)
        ? activationTargetOrientation
        : self.activeSurfaceSourceOrientation;

    BOOL restoringRetainedRuntimeContract =
        POIsConcreteInterfaceOrientation(self.hostedInterfaceOrientation) &&
        POIsConcreteInterfaceOrientation(self.activeSurfaceSourceOrientation) &&
        !POOrientationCategoriesMatch(self.hostedInterfaceOrientation,
                                      self.activeSurfaceSourceOrientation);
    self.runtimeHostedOrientationAuthorityActive = restoringRetainedRuntimeContract;
    self.runtimeClientOrientationBaselineEstablished =
        POIsConcreteInterfaceOrientation(PORuntimeInterfaceOrientationFromClientSettings(
            POClientSettingsForScene(scene)));
    self.retainedRuntimeSourceRebasePending = restoringRetainedRuntimeContract;
    if (scene == self.ownedHostedScene) {
        self.ownedHostedSceneServerFrameCanonicalized =
            POSystemMajorVersion() == 15;
        [self clearSystemHostedSettingsSnapshot];
    }

    BOOL needsForegroundReconciliation =
        POClientOrientationContractNeedsForegroundReconciliation(
            activationClientSettings,
            self.hostedInterfaceOrientation);
    if (needsForegroundReconciliation) {
        _awaitingForegroundCompletion = YES;
        __weak typeof(self) weakSelf = self;
        [self mutateSettingsForScene:scene withBlock:^(id settings){
            POSetForegroundFlags(settings, YES);
        } completion:^{
            __strong typeof(weakSelf) strongSelf = weakSelf;
            if (!strongSelf || !strongSelf.isForegroundLeaseActive ||
                strongSelf.hostedScene != scene ||
                strongSelf.activeLeaseGeneration != generation ||
                ![strongSelf.hostedBundleId isEqualToString:bundleId]) {
                return;
            }
            [strongSelf finishForegroundActivationForScene:scene
                                                  bundleId:bundleId
                                                generation:generation];
        }];
        return;
    }

    [self finishForegroundActivationForScene:scene bundleId:bundleId generation:generation];
}

- (void)finishForegroundActivationForScene:(FBScene *)scene
                                  bundleId:(NSString *)bundleId
                                generation:(NSUInteger)generation {
    if (!scene || bundleId.length == 0 || generation == 0 ||
        !self.isForegroundLeaseActive || self.hostedScene != scene ||
        self.activeLeaseGeneration != generation ||
        ![self.hostedBundleId isEqualToString:bundleId]) {
        return;
    }

    _awaitingForegroundCompletion = NO;
    [self setForeground:YES forScene:scene];
    [self ensureLeaseResourcesForScene:scene bundleId:bundleId generation:generation];
    [self publishPresentationForScene:scene bundleId:bundleId generation:generation];
}

- (void)publishPresentationForScene:(FBScene *)scene bundleId:(NSString *)bundleId generation:(NSUInteger)generation {
    if (!scene || ![self isForegroundLeaseActiveForScene:scene bundleId:bundleId generation:generation]) return;
    FBSceneLayerManager *layerManager = [self layerManagerForScene:scene];
    if (![self isForegroundLeaseActiveForScene:scene bundleId:bundleId generation:generation]) return;
    if (layerManager) {
        if (self.hostedFallbackHostManager) {
            [self.hostedFallbackHostManager disableHostingForRequester:kPORequester];
            if (![self isForegroundLeaseActiveForScene:scene bundleId:bundleId generation:generation]) return;
            self.hostedFallbackHostManager = nil;
        }
        [self observeLayerManager:layerManager];
        [self publishUpdatedSceneStacks];
        return;
    }

    if (self.hostedLayerManager) {
        [self stopObservingLayerManager];
        self.hostedLayerManager = nil;
    }
    FBSceneHostManager *hostManager = self.hostedFallbackHostManager;
    if (!hostManager) {
        hostManager = [self hostManagerForScene:scene];
        if (!hostManager || ![self isForegroundLeaseActiveForScene:scene bundleId:bundleId generation:generation]) return;
        self.hostedFallbackHostManager = hostManager;
        [hostManager enableHostingForRequester:kPORequester orderFront:YES];
        if (![self isForegroundLeaseActiveForScene:scene bundleId:bundleId generation:generation]) return;
    }
    UIView *hostView = [hostManager hostViewForRequester:kPORequester enableAndOrderFront:YES];
    if (!hostView || ![self isForegroundLeaseActiveForScene:scene bundleId:bundleId generation:generation]) return;
    id<ContextHostManagerExternalSceneDelegate> delegate = self.sceneDelegate;
    if ([delegate respondsToSelector:@selector(contextManager:scene:sceneStackDidChange:hostGeneration:)]) {
        [delegate contextManager:self scene:scene sceneStackDidChange:hostView hostGeneration:generation];
    }
    [self ensureLeaseResourcesForScene:scene bundleId:bundleId generation:generation];
}

-(BOOL)isForegroundLeaseActiveForScene:(FBScene *)scene
                              bundleId:(NSString *)bundleId
                            generation:(NSUInteger)generation{
    return self.isForegroundLeaseActive && generation != 0 &&
        generation == self.activeLeaseGeneration && scene == self.hostedScene &&
        [self.hostedBundleId isEqualToString:bundleId];
}

-(void)releaseForegroundLease{
    [self endForegroundLease:POLeaseEndClosed];
}

-(void)releaseForegroundLeaseForNativeTakeover{
    [self endForegroundLease:POLeaseEndNativeTakeover];
}

-(void)releaseForegroundLeaseDiscardingOwnedScene{
    self.pendingRemnantReconnectBundleId = nil;
    self.remnantReconnectClaimBundleId = nil;
    self.ownedCanonicalSceneAwaitingLeaseBundleId = nil;
    NSString *cachedOwnedBundleId = [self.ownedHostedBundleId copy];
    [self endForegroundLease:POLeaseEndDiscard];
    if (cachedOwnedBundleId.length > 0 && self.ownedHostedScene) {
        if ([self isCanonicalDefaultScene:self.ownedHostedScene bundleId:cachedOwnedBundleId]) {
            [self relinquishOwnedHostedSceneCacheForBundleId:cachedOwnedBundleId];
        } else {
            [self abandonOwnedHostedSceneForBundleId:cachedOwnedBundleId];
        }
    }
}

-(void)releaseForegroundLeaseForTargetSwitch{
    [self endForegroundLease:POLeaseEndDiscard];
}

-(BOOL)isCanonicalDefaultScene:(FBScene *)scene bundleId:(NSString *)bundleId{
    if (!scene || bundleId.length == 0) {
        return NO;
    }
    NSString *identifier = [scene respondsToSelector:@selector(identifier)] ? [scene identifier] : nil;
    if (identifier.length == 0) {
        return NO;
    }
    NSString *canonicalIdentifier = [NSString stringWithFormat:@"sceneID:%@-default", bundleId];
    NSString *bareCanonicalIdentifier = [NSString stringWithFormat:@"%@-default", bundleId];
    return [identifier isEqualToString:canonicalIdentifier] ||
        [identifier isEqualToString:bareCanonicalIdentifier];
}

- (FBScene *)canonicalDefaultSceneForBundleId:(NSString *)bundleId {
    if (bundleId.length == 0) {
        return nil;
    }

    NSString *identifier = [NSString stringWithFormat:@"sceneID:%@-default", bundleId];
    FBScene *scene = POSceneWithIdentifier(identifier);
    if (!scene || ![self isCanonicalDefaultScene:scene bundleId:bundleId]) {
        return nil;
    }
    if ([scene respondsToSelector:@selector(isValid)] && ![(id)scene isValid]) {
        return nil;
    }
    return scene;
}

-(void)relinquishOwnedHostedSceneCacheForBundleId:(NSString *)bundleId{
    if (bundleId.length == 0 || !self.ownedHostedScene ||
        ![self.ownedHostedBundleId isEqualToString:bundleId]) {
        return;
    }
    self.ownedHostedScene = nil;
    self.ownedHostedBundleId = nil;
    self.ownedHostedProcessPID = 0;
    self.ownedHostedSceneServerFrameCanonicalized = NO;
    self.ownedHostedSceneCapabilityProven = NO;
    if ([self.ownedCanonicalSceneAwaitingLeaseBundleId isEqualToString:bundleId]) {
        self.ownedCanonicalSceneAwaitingLeaseBundleId = nil;
    }
    [self.bootstrappedProcessPIDs removeObjectForKey:bundleId];
    if (!self.isForegroundLeaseActive) {
        [self releaseProcessAssertion];
    }
}

-(void)invalidateStaleCanonicalSceneWithoutProcess:(FBScene *)scene bundleId:(NSString *)bundleId{
    if (!scene || bundleId.length == 0 || [self isProcessRunningForBundleId:bundleId]) {
        return;
    }
    if (scene == self.ownedHostedScene && [self.ownedHostedBundleId isEqualToString:bundleId]) {
        self.ownedHostedScene = nil;
        self.ownedHostedBundleId = nil;
        self.ownedHostedProcessPID = 0;
        self.ownedHostedSceneServerFrameCanonicalized = NO;
        self.ownedHostedSceneCapabilityProven = NO;
        [self releaseProcessAssertion];
    }
    [self.bootstrappedProcessPIDs removeObjectForKey:bundleId];
    SEL invalidateSelector = NSSelectorFromString(@"invalidate");
    if ([scene respondsToSelector:invalidateSelector]) {
        ((void (*)(id, SEL))objc_msgSend)(scene, invalidateSelector);
    }
}

-(void)abandonOwnedHostedSceneForBundleId:(NSString *)bundleId{
    if (bundleId.length == 0 || !self.ownedHostedScene ||
        ![self.ownedHostedBundleId isEqualToString:bundleId]) {
        return;
    }

    if (self.isForegroundLeaseActive && self.hostedScene == self.ownedHostedScene) {
        [self endForegroundLease:POLeaseEndDiscard];
        return;
    }

    FBScene *scene = self.ownedHostedScene;
    int ownedProcessPID = self.ownedHostedProcessPID;
    self.ownedHostedScene = nil;
    self.ownedHostedBundleId = nil;
    self.ownedHostedProcessPID = 0;
    self.ownedHostedSceneServerFrameCanonicalized = NO;
    self.ownedHostedSceneCapabilityProven = NO;
    if ([self.ownedCanonicalSceneAwaitingLeaseBundleId isEqualToString:bundleId]) {
        self.ownedCanonicalSceneAwaitingLeaseBundleId = nil;
    }

    NSNumber *bootstrappedPID = self.bootstrappedProcessPIDs[bundleId];
    if (bootstrappedPID.intValue == ownedProcessPID) {
        [self.bootstrappedProcessPIDs removeObjectForKey:bundleId];
    }

    SEL invalidateSelector = NSSelectorFromString(@"invalidate");
    if ([scene respondsToSelector:invalidateSelector]) {
        ((void (*)(id, SEL))objc_msgSend)(scene, invalidateSelector);
    }
    if (ownedProcessPID > 0 && [self pidForBundleId:bundleId] == ownedProcessPID) {
        rl_c("kill", 2, (uint64_t)(uint32_t)ownedProcessPID, (uint64_t)SIGKILL);
    }
}

- (void)resetContentRecovery {
    _awaitingForegroundCompletion = NO;
    _observingPublication = NO;
    _layerRefreshPending = NO;
    self.publishedGeneration = 0;
    self.ios26HostedContentStableSince = 0;
    self.ios26HostedContentRecoveryPending = NO;
    self.ios26HostedContentRecoveryToken += 1;
    self.ios26HostedContentAwaitingInvalidation = NO;
    self.ios26HostedContentUnavailableNotified = NO;
}

- (void)endForegroundLease:(POLeaseEnd)reason {
    FBScene *scene = self.hostedScene;
    NSString *hostedId = [self.hostedBundleId copy];
    BOOL discardOwnedScene = reason == POLeaseEndDiscard;
    [self resetContentRecovery];
    self.foregroundLeaseActive = NO;
    self.activeLeaseGeneration = 0;
    [self stopObservingLayerManager];
    [self stopObservingHostedSceneEvents];
    UIView *stack = self.publishedSceneStack;
    [self invalidateIOS26PresentationContainersInSceneStack:stack];
    [stack removeFromSuperview];
    [self.publishedKeyboardStack removeFromSuperview];
    if ([self.pendingRemnantReconnectBundleId isEqualToString:hostedId]) {
        self.pendingRemnantReconnectBundleId = nil;
    }
    if ([self.remnantReconnectClaimBundleId isEqualToString:hostedId]) {
        self.remnantReconnectClaimBundleId = nil;
    }
    if ([self.ownedCanonicalSceneAwaitingLeaseBundleId isEqualToString:hostedId]) {
        self.ownedCanonicalSceneAwaitingLeaseBundleId = nil;
    }
    BOOL ownsScene = scene && scene == self.ownedHostedScene;
    BOOL restoreGeometry = self.windowGeometry.portraitViewport.width > 0;
    UIEdgeInsets originalInsets = self.originalPortraitInsets;
    int ownedProcessPID = ownsScene ? self.ownedHostedProcessPID : 0;
    [self.keyboardFocusRule invalidate];
    self.keyboardFocusRule = nil;
    self.publishedKeyboardLayer = nil;
    self.publishedKeyboardStack = nil;
    [self releaseProcessAssertion];
    if (self.hostedFallbackHostManager) {
        [self.hostedFallbackHostManager disableHostingForRequester:kPORequester];
    }

    self.hostedScene = nil;
    self.viewportKeyboardHeight = 0;
    self.hostedLayerManager = nil;
    self.hostedFallbackHostManager = nil;
    self.hostedBundleId = nil;
    self.hostedInterfaceOrientation = UIInterfaceOrientationUnknown;
    self.activeSurfaceSourceOrientation = UIInterfaceOrientationUnknown;
    self.runtimeHostedOrientationAuthorityActive = NO;
    self.runtimeClientOrientationBaselineEstablished = NO;
    self.retainedRuntimeSourceRebasePending = NO;
    self.forceNextPublishedSceneStackRebuild = NO;
    if (!scene || ([scene respondsToSelector:@selector(isValid)] && ![(id)scene isValid])) {
        if (ownsScene) [self relinquishOwnedHostedSceneCacheForBundleId:hostedId];
        [self clearSystemHostedSettingsSnapshot];
        return;
    }
    BOOL handingOff = reason == POLeaseEndNativeTakeover ||
        [hostedId isEqualToString:[POApplicationHelper frontMostBundleId]];
    BOOL restorePhoneSettings = POSystemMajorVersion() >= 27 &&
        PODeviceIdiom() == UIUserInterfaceIdiomPhone;
    if (handingOff) {
        if (ownsScene) [self relinquishOwnedHostedSceneCacheForBundleId:hostedId];
        id original = restorePhoneSettings && scene == self.systemHostedSnapshotScene
            ? self.systemHostedOriginalSettings : nil;
        [self clearSystemHostedSettingsSnapshot];
        BOOL restoreFrame = restoreGeometry || ownsScene || POSystemMajorVersion() == 15;
        if (restoreFrame || original) {
            [self mutateSettingsForScene:scene withBlock:^(id settings) {
                if (restoreFrame) {
                    [settings setFrame:POCanonicalApplicationSceneFrame(settings)];
                    if (restoreGeometry) [settings setSafeAreaInsetsPortrait:originalInsets];
                    POClearHostedOrientationMapFromSettings(settings);
                }
                PORestorePhoneOverrides(settings, original);
            }];
        }
        return;
    }
    BOOL shouldRestoreSystemSnapshot = !ownsScene &&
        (restoreGeometry || restorePhoneSettings ||
         POSystemMajorVersion() == 15 ||
         discardOwnedScene);
    BOOL restoredSystemSnapshot = shouldRestoreSystemSnapshot &&
        [self restoreSystemHostedSettingsSnapshotIfPossibleForScene:scene];
    [self clearSystemHostedSettingsSnapshot];
    if (restoredSystemSnapshot) return;
    if (shouldRestoreSystemSnapshot) {
        [self restoreSystemInterfaceOrientationForScene:scene bundleId:hostedId];
        return;
    }
    BOOL discardCanonical = ownsScene && discardOwnedScene && [self isCanonicalDefaultScene:scene bundleId:hostedId];
    if (discardCanonical || (ownsScene && !discardOwnedScene && restoreGeometry)) {
        [self mutateSettingsForScene:scene withBlock:^(id settings) {
            POSetForegroundFlags(settings, NO);
            [settings setFrame:POCanonicalApplicationSceneFrame(settings)];
            if (restoreGeometry) [settings setSafeAreaInsetsPortrait:originalInsets];
            if (discardCanonical) POClearHostedOrientationMapFromSettings(settings);
        }];
    } else {
        [self setForeground:NO forScene:scene];
    }
    if (ownsScene && discardOwnedScene) {
        self.ownedHostedScene = nil;
        self.ownedHostedBundleId = nil;
        self.ownedHostedProcessPID = 0;
        self.ownedHostedSceneServerFrameCanonicalized = NO;
        self.ownedHostedSceneCapabilityProven = NO;
        [self.bootstrappedProcessPIDs removeObjectForKey:hostedId];
        if (!discardCanonical) {
            SEL invalidateSelector = NSSelectorFromString(@"invalidate");
            if ([scene respondsToSelector:invalidateSelector]) {
                ((void (*)(id, SEL))objc_msgSend)(scene, invalidateSelector);
            }
            if (ownedProcessPID > 0 && [self pidForBundleId:hostedId] == ownedProcessPID) {
                rl_c("kill", 2, (uint64_t)(uint32_t)ownedProcessPID, (uint64_t)SIGKILL);
            }
        }
    }
}

#pragma mark - scene helpers

+ (NSString *)foregroundBundleWithScene:(id *)scene {
    id current = nil;
    NSString *bundle = POFrontmostBundleIdentifier(&current);
    if (bundle.length && !current) current = [self.sharedInstance sceneForBundleId:bundle];
    *scene = current;
    return bundle;
}

- (FBScene *)sceneForBundleId:(NSString *)bundleId{
    Class fbm = NSClassFromString(@"FBSceneManager");
    id mgr = [fbm respondsToSelector:@selector(sharedInstance)] ? [fbm sharedInstance] : nil;
    __block FBScene *bestScene = nil;
    __block NSInteger bestScore = NSIntegerMin;

    if (mgr && [mgr respondsToSelector:@selector(enumerateScenesWithBlock:)] && bundleId) {
        [mgr enumerateScenesWithBlock:^(id scene, BOOL *stop) {
            NSString *ident = nil;
            if ([scene respondsToSelector:@selector(identifier)]) {
                ident = [scene identifier];
            }
            if (!POSceneIdentifierMatchesBundleIdentifier(ident, bundleId)) {
                return;
            }
            BOOL reportsValidity = [scene respondsToSelector:@selector(isValid)];
            if (reportsValidity && ![scene isValid]) {
                return;
            }

            BOOL canonicalDefault = [self isCanonicalDefaultScene:scene bundleId:bundleId];
            NSInteger score = canonicalDefault
                ? 1000
                : ([ident hasPrefix:[bundleId stringByAppendingString:@"-"]] ? 100 : 10);
            if (reportsValidity) {
                score += 10;
            }
            if ([scene respondsToSelector:@selector(isActive)] && [scene isActive]) {
                score += 5;
            }
            if (score > bestScore) {
                bestScore = score;
                bestScene = scene;
            }
        }];
    }
    if (bestScene) {
        return bestScene;
    }

    return POApplicationMainScene(applicationForID(bundleId), bundleId);
}

- (FBSceneHostManager *)hostManagerForScene:(FBScene *)scene{
    @try {
        id hm = [scene hostManager];
        if (hm) return (FBSceneHostManager *)hm;
    } @catch (NSException *e) {
    }
    return nil;
}

- (FBSceneLayerManager *)layerManagerForScene:(FBScene *)scene{
    if (!scene) return nil;
    @try {
        if ([scene respondsToSelector:@selector(layerManager)]) {
            return [scene layerManager];
        }
        return [scene valueForKey:@"_layerManager"];
    } @catch (NSException *exception) {
        return nil;
    }
}

-(NSArray *)layersForScene:(FBScene *)scene{
    @try {
        id layers = [self layerManagerForScene:scene].layers;
        if ([layers respondsToSelector:@selector(array)]) return [layers array];
        if ([layers isKindOfClass:NSArray.class]) return layers;
    } @catch (__unused NSException *exception) {
    }
    return nil;
}

typedef NS_ENUM(NSUInteger, POLayerKind) {
    POLayerUnknown, POLayerMain, POLayerKeyboard, POLayerExternal
};

static POLayerKind POClassifyLayer(id layer) {
    @try {
        if ([layer respondsToSelector:@selector(isKeyboardLayer)] && [layer isKeyboardLayer]) return POLayerKeyboard;
        if ([layer respondsToSelector:@selector(externalSceneID)] && [layer externalSceneID]) return POLayerExternal;
        return POLayerMain;
    } @catch (__unused NSException *exception) {
        return POLayerUnknown;
    }
}

-(BOOL)sceneHasRenderableMainLayer:(FBScene *)scene{
    for (id layer in [self layersForScene:scene]) {
        if (POClassifyLayer(layer) == POLayerMain) return YES;
    }
    return NO;
}

-(BOOL)isHostedPresentationContentStableForBundleId:(NSString *)bundleId
                                    minimumDuration:(NSTimeInterval)minimumDuration{
    if (POSystemMajorVersion() < 26) {
        return YES;
    }

    FBScene *scene = self.hostedScene;
    BOOL ready = bundleId.length > 0 && self.isForegroundLeaseActive &&
        [self.hostedBundleId isEqualToString:bundleId] && scene && scene == self.publishedScene &&
        !self.ios26HostedContentRecoveryPending && [self isHostedSceneContentReadyForPublication:scene] &&
        [self sceneHasRenderableMainLayer:scene];
    UIView *container = self.ios26PresentationContainer;
    if (ready && !container) {
        UIView *host = self.publishedSceneStack.subviews.firstObject;
        if ([host isKindOfClass:NSClassFromString(@"_UIContextLayerHostView")]) container = host;
    }
    if (ready && (!container || container.hidden || container.alpha <= 0.0 || !container.window)) {
        ready = NO;
    }
    if (ready && container) {
        SEL hasContentSelector = NSSelectorFromString(@"hasContent");
        if ([container respondsToSelector:hasContentSelector]) {
            @try {
                ready = ((BOOL (*)(id, SEL))objc_msgSend)(container, hasContentSelector);
            } @catch (__unused NSException *exception) {
                ready = NO;
            }
        }
    }

    if (!ready) {
        self.ios26HostedContentStableSince = 0;
        return NO;
    }

    CFTimeInterval now = CACurrentMediaTime();
    if (self.ios26HostedContentStableSince <= 0) {
        self.ios26HostedContentStableSince = now;
        return minimumDuration <= 0;
    }
    return minimumDuration <= 0 || now - self.ios26HostedContentStableSince >= minimumDuration;
}

-(UIImage *)captureSnapshotImageForActiveBundleId:(NSString *)bundleId
                                 sourceOrientation:(UIInterfaceOrientation *)capturedOrientation{
    UIInterfaceOrientation sourceOrientation = [self hostedPresentationSourceOrientation];
    if (bundleId.length == 0 || !self.isForegroundLeaseActive || !self.hostedScene ||
        ![self.hostedBundleId isEqualToString:bundleId]) {
        return nil;
    }

    FBScene *scene = self.hostedScene;
    BOOL hasRenderableMainLayer = [self sceneHasRenderableMainLayer:scene];
    BOOL contentReady = [self isHostedSceneContentReadyForPublication:scene];
    if (!hasRenderableMainLayer || !contentReady) {
        return nil;
    }

    UIImage *resultImage = nil;
    @autoreleasepool {
        @try {
            Class snapshotContextClass = NSClassFromString(@"FBSceneSnapshotContext");
            SEL initContextSelector = NSSelectorFromString(@"initWithScene:");
            SEL createSnapshotSelector = NSSelectorFromString(@"createSnapshotWithContext:");
            SEL prefixedCreateSnapshotSelector = NSSelectorFromString(@"prui_createSnapshotWithContext:");
            SEL alternatePrefixedCreateSnapshotSelector = NSSelectorFromString(@"pruis_createSnapshotWithContext:");
            SEL configuredContextSelector = NSSelectorFromString(@"prui_snapshotContextConfiguredWithOptions:");
            SEL sceneSnapshotContextSelector = NSSelectorFromString(@"snapshotContext");
            BOOL usesIOS26SnapshotSelector =
                POSystemMajorVersion() >= 26;
            if (usesIOS26SnapshotSelector && [scene respondsToSelector:prefixedCreateSnapshotSelector]) {
                createSnapshotSelector = prefixedCreateSnapshotSelector;
            } else if (usesIOS26SnapshotSelector &&
                       [scene respondsToSelector:alternatePrefixedCreateSnapshotSelector]) {
                createSnapshotSelector = alternatePrefixedCreateSnapshotSelector;
            }
            if (![scene respondsToSelector:createSnapshotSelector]) {
                return nil;
            }

            id snapshotContext = nil;
            if (usesIOS26SnapshotSelector) {
                if ([scene respondsToSelector:configuredContextSelector]) {
                    snapshotContext = ((id (*)(id, SEL, NSInteger))objc_msgSend)(scene,
                                                                                  configuredContextSelector,
                                                                                  0);
                }
                if (!snapshotContext && [scene respondsToSelector:sceneSnapshotContextSelector]) {
                    snapshotContext = ((id (*)(id, SEL))objc_msgSend)(scene, sceneSnapshotContextSelector);
                }
            } else {
                if (!snapshotContextClass ||
                    ![snapshotContextClass instancesRespondToSelector:initContextSelector]) {
                    return nil;
                }
                snapshotContext = ((id (*)(id, SEL, id))objc_msgSend)([snapshotContextClass alloc],
                                                                      initContextSelector,
                                                                      scene);
                SEL setOrientationSelector = NSSelectorFromString(@"setOrientation:");
                if (snapshotContext && [snapshotContext respondsToSelector:setOrientationSelector]) {
                    ((void (*)(id, SEL, NSInteger))objc_msgSend)(snapshotContext,
                                                                 setOrientationSelector,
                                                                 1);
                }
            }
            if (!snapshotContext) {
                return nil;
            }

            SEL setScaleSelector = NSSelectorFromString(@"setScale:");
            if ([snapshotContext respondsToSelector:setScaleSelector]) {
                ((void (*)(id, SEL, CGFloat))objc_msgSend)(snapshotContext, setScaleSelector, 1.0);
            }

            CGSize logicalSize = POIsConcreteInterfaceOrientation(sourceOrientation)
                ? [self hostedCanvasSizeForOrientation:sourceOrientation]
                : CGSizeZero;
            if (logicalSize.width <= 0 || logicalSize.height <= 0) {
                id sceneSettings = [scene respondsToSelector:@selector(settings)] ? [scene settings] : nil;
                SEL sceneFrameSelector = NSSelectorFromString(@"frame");
                if ([sceneSettings respondsToSelector:sceneFrameSelector]) {
                    logicalSize = ((CGRect (*)(id, SEL))objc_msgSend)(sceneSettings, sceneFrameSelector).size;
                }
            }
            SEL setSnapshotFrameSelector = NSSelectorFromString(@"setFrame:");
            if (logicalSize.width > 0 && logicalSize.height > 0 &&
                [snapshotContext respondsToSelector:setSnapshotFrameSelector]) {
                ((void (*)(id, SEL, CGRect))objc_msgSend)(snapshotContext,
                                                          setSnapshotFrameSelector,
                                                          (CGRect){ CGPointZero, logicalSize });
            }

            SEL settingsSelector = NSSelectorFromString(@"settings");
            SEL setSettingsSelector = NSSelectorFromString(@"setSettings:");
            if ([snapshotContext respondsToSelector:settingsSelector] &&
                [snapshotContext respondsToSelector:setSettingsSelector]) {
                id contextSettings = ((id (*)(id, SEL))objc_msgSend)(snapshotContext, settingsSelector);
                id referenceSettings = [contextSettings mutableCopy];
                SEL setInterfaceOrientationSelector = NSSelectorFromString(@"setInterfaceOrientation:");
                if (referenceSettings && [referenceSettings respondsToSelector:setInterfaceOrientationSelector]) {
                    ((void (*)(id, SEL, NSInteger))objc_msgSend)(referenceSettings,
                                                                 setInterfaceOrientationSelector,
                                                                 (NSInteger)UIInterfaceOrientationPortrait);
                    ((void (*)(id, SEL, id))objc_msgSend)(snapshotContext,
                                                           setSettingsSelector,
                                                           referenceSettings);
                }
            }

            id snapshot = ((id (*)(id, SEL, id))objc_msgSend)(scene,
                                                              createSnapshotSelector,
                                                              snapshotContext);
            if (!snapshot && usesIOS26SnapshotSelector &&
                createSnapshotSelector != alternatePrefixedCreateSnapshotSelector &&
                [scene respondsToSelector:alternatePrefixedCreateSnapshotSelector]) {
                snapshot = ((id (*)(id, SEL, id))objc_msgSend)(scene,
                                                                alternatePrefixedCreateSnapshotSelector,
                                                                snapshotContext);
            }
            if (!snapshot && usesIOS26SnapshotSelector &&
                createSnapshotSelector != NSSelectorFromString(@"createSnapshotWithContext:") &&
                [scene respondsToSelector:NSSelectorFromString(@"createSnapshotWithContext:")]) {
                snapshot = ((id (*)(id, SEL, id))objc_msgSend)(scene,
                                                                NSSelectorFromString(@"createSnapshotWithContext:"),
                                                                snapshotContext);
            }
            if (!snapshot) {
                return nil;
            }

            SEL protectedSelector = NSSelectorFromString(@"hasProtectedContent");
            if ([snapshot respondsToSelector:protectedSelector] &&
                ((BOOL (*)(id, SEL))objc_msgSend)(snapshot, protectedSelector)) {
                return nil;
            }

            SEL captureSelector = NSSelectorFromString(@"capture");
            if (![snapshot respondsToSelector:captureSelector] ||
                !((BOOL (*)(id, SEL))objc_msgSend)(snapshot, captureSelector)) {
                return nil;
            }

            SEL imageSelector = NSSelectorFromString(@"CGImage");
            if (![snapshot respondsToSelector:imageSelector]) {
                return nil;
            }
            CGImageRef imageRef = ((CGImageRef (*)(id, SEL))objc_msgSend)(snapshot, imageSelector);
            if (!imageRef) {
                return nil;
            }

            CGFloat pixelWidth = (CGFloat)rl_c("CGImageGetWidth", 1, (uint64_t)imageRef);
            CGFloat pixelHeight = (CGFloat)rl_c("CGImageGetHeight", 1, (uint64_t)imageRef);
            CGFloat imageScale = UIScreen.mainScreen.scale;
            if (logicalSize.width > 0 && logicalSize.height > 0) {
                CGFloat scaleX = pixelWidth / logicalSize.width;
                CGFloat scaleY = pixelHeight / logicalSize.height;
                CGFloat tolerance = MAX(0.05, MIN(scaleX, scaleY) * 0.03);
                if (isfinite(scaleX) && isfinite(scaleY) && scaleX > 0 && scaleY > 0 &&
                    fabs(scaleX - scaleY) <= tolerance) {
                    imageScale = (scaleX + scaleY) * 0.5;
                }
            }
            if (!isfinite(imageScale) || imageScale <= 0) {
                imageScale = 1.0;
            }

            UIImage *rawImage = [UIImage imageWithCGImage:imageRef
                                                    scale:imageScale
                                              orientation:UIImageOrientationUp];
            CGSize pointSize = rawImage.size;
            if (rawImage && imageScale > 1.25 &&
                pointSize.width > 0 && pointSize.height > 0 &&
                isfinite(pointSize.width) && isfinite(pointSize.height) &&
                [rawImage respondsToSelector:@selector(imageByPreparingThumbnailOfSize:)]) {
                UIImage *thumbnail = [rawImage imageByPreparingThumbnailOfSize:pointSize];
                if (thumbnail && thumbnail.size.width > 0 && thumbnail.size.height > 0) {
                    resultImage = thumbnail;
                }
            }
            if (!resultImage) {
                resultImage = rawImage;
            }
        } @catch (NSException *exception) {
            return nil;
        }
    }

    rl_purge_proxy_ring();
    if (resultImage && capturedOrientation) {
        *capturedOrientation = sourceOrientation;
    }
    return resultImage;
}

-(BOOL)isOwnedHostedSceneCapabilityProven:(FBScene *)scene bundleId:(NSString *)bundleId{
    return scene && scene == self.ownedHostedScene && bundleId.length > 0 &&
        [self.ownedHostedBundleId isEqualToString:bundleId] && self.ownedHostedSceneCapabilityProven;
}

-(UIInterfaceOrientation)publishedSourceOrientationForScene:(FBScene *)scene{
    return scene && self.publishedScene == scene &&
        POIsConcreteInterfaceOrientation(self.publishedSceneStackOrientation)
        ? self.publishedSceneStackOrientation
        : UIInterfaceOrientationUnknown;
}

-(CGSize)publishedSourceCanvasSizeForScene:(FBScene *)scene{
    return scene && self.publishedScene == scene
        ? self.publishedSceneStackSize
        : CGSizeZero;
}

-(UIInterfaceOrientation)currentSystemInterfaceOrientation{
    return POCurrentSystemInterfaceOrientation();
}

- (BOOL)rebaseHostedSurfaceForCurrentOrientation {
    NSUInteger generation = self.activeLeaseGeneration;
    if (!self.isForegroundLeaseActive || !self.hostedScene || generation == 0 ||
        !POIsConcreteInterfaceOrientation(self.hostedInterfaceOrientation) ||
        !POIsConcreteInterfaceOrientation(self.activeSurfaceSourceOrientation)) {
        return NO;
    }

    FBScene *scene = self.hostedScene;
    UIInterfaceOrientation targetOrientation = self.hostedInterfaceOrientation;
    BOOL presentationOnlyRuntimeRebase =
        [self usesIOS15PresentationOnlyRuntimeSourceRebaseForScene:scene];
    if (self.activeSurfaceSourceOrientation == targetOrientation) {
        return NO;
    }

    CGSize targetCanvas = [self hostedCanvasSizeForOrientation:targetOrientation];
    if (targetCanvas.width <= 0 || targetCanvas.height <= 0) {
        return NO;
    }

    self.viewportKeyboardHeight = 0;
    self.activeSurfaceSourceOrientation = targetOrientation;
    self.retainedRuntimeSourceRebasePending = NO;
    if (scene == self.ownedHostedScene) {
        self.ownedHostedSceneServerFrameCanonicalized = presentationOnlyRuntimeRebase;
    } else if (scene == self.systemHostedSnapshotScene && !presentationOnlyRuntimeRebase) {
        self.systemHostedInitialFrameApplied = YES;
        self.systemHostedServerFrameCanonicalized = NO;
    }

    if (presentationOnlyRuntimeRebase) {
        if (scene == self.ownedHostedScene) {
            self.ownedHostedSceneServerFrameCanonicalized = YES;
        } else if (scene == self.systemHostedSnapshotScene) {
            self.systemHostedInitialFrameApplied = NO;
            self.systemHostedServerFrameCanonicalized = YES;
        }
        if (self.windowGeometry.portraitViewport.width == 0) {
            [self publishUpdatedSceneStacks];
            return YES;
        }
        targetCanvas = UIInterfaceOrientationIsLandscape(targetOrientation)
            ? self.windowGeometry.nativePortraitSize : targetCanvas;
    }

    __weak typeof(self) weakSelf = self;
    [self mutateSettingsForScene:scene withBlock:^(id settings){
        if (PODeviceIdiom() == UIUserInterfaceIdiomPhone) {
            [self enforceHostedServerFrameOnSettings:settings scene:scene];
        } else {
            [settings setFrame:(CGRect){CGPointZero, targetCanvas}];
            if (self.windowGeometry.portraitViewport.width > 0)
                [settings setSafeAreaInsetsPortrait:self.portraitViewportInsets];
        }
    } completion:^{
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf || !strongSelf.isForegroundLeaseActive ||
            strongSelf.hostedScene != scene || strongSelf.activeLeaseGeneration != generation) {
            return;
        }
        [strongSelf publishUpdatedSceneStacks];
    }];
    return YES;
}

- (UIInterfaceOrientation)preferredHostedInterfaceOrientation {
    id<ContextHostManagerExternalSceneDelegate> delegate = self.sceneDelegate;
    UIInterfaceOrientation orientation = UIInterfaceOrientationPortrait;
    if ([delegate respondsToSelector:@selector(contextManagerPreferredHostedInterfaceOrientation:)]) {
        orientation = [delegate contextManagerPreferredHostedInterfaceOrientation:self];
    }
    return POIsConcreteInterfaceOrientation(orientation)
        ? orientation
        : UIInterfaceOrientationPortrait;
}

- (UIInterfaceOrientation)hostedPresentationSourceOrientation {
    if (POSystemMajorVersion() >= 16 && self.runtimeHostedOrientationAuthorityActive) {
        UIInterfaceOrientation axes = POInterfaceOrientationFromSettings(self.hostedScene.settings);
        if (POIsConcreteInterfaceOrientation(axes)) return axes;
    }
    if (POIsConcreteInterfaceOrientation(self.activeSurfaceSourceOrientation)) {
        return self.activeSurfaceSourceOrientation;
    }
    UIInterfaceOrientation sourceOrientation =
        [self preferredHostedInterfaceOrientationForBundleId:self.hostedBundleId];
    if (POIsConcreteInterfaceOrientation(sourceOrientation)) {
        return sourceOrientation;
    }
    return POIsConcreteInterfaceOrientation(self.hostedInterfaceOrientation)
        ? self.hostedInterfaceOrientation
        : UIInterfaceOrientationPortrait;
}

- (BOOL)shouldRetainHostedServerFrameForScene:(FBScene *)scene {
    if (!scene || !self.isForegroundLeaseActive || scene != self.hostedScene ||
        self.hostedBundleId.length == 0 || !POIsConcreteInterfaceOrientation(self.hostedInterfaceOrientation)) {
        return NO;
    }

    UIInterfaceOrientation sourceOrientation = [self hostedPresentationSourceOrientation];
    CGSize hostedCanvas = POHostedCanvasSizeForOrientation(sourceOrientation);

    if (scene == self.ownedHostedScene) {
        if (POSystemMajorVersion() == 15) {
            return NO;
        }
        return !self.ownedHostedSceneServerFrameCanonicalized &&
            !POSceneSizesMatch(hostedCanvas, POCanonicalApplicationSceneFrame(nil).size);
    }
    if (scene == self.systemHostedSnapshotScene && self.systemHostedOriginalSettings &&
        self.systemHostedInitialFrameApplied) {
        return !self.systemHostedServerFrameCanonicalized &&
            !POSceneSizesMatch(hostedCanvas, self.systemHostedOriginalFrame.size);
    }
    return NO;
}

- (BOOL)usesIOS15PresentationOnlyRuntimeSourceRebaseForScene:(FBScene *)scene {
    if (POSystemMajorVersion() != 15 ||
        !self.runtimeHostedOrientationAuthorityActive || !scene || self.hostedBundleId.length == 0) {
        return NO;
    }
    return scene == self.ownedHostedScene || scene == self.systemHostedSnapshotScene;
}

- (void)enforceHostedServerFrameOnSettings:(id)settings scene:(FBScene *)scene {
    if (!settings) {
        return;
    }
    if (PODeviceIdiom() == UIUserInterfaceIdiomPhone) {
        POConfigureHostedPhoneSettings(settings);
        CGRect frame = (CGRect){CGPointZero, [self hostedCanvasSizeForOrientation:UIInterfaceOrientationPortrait]};
        if ([self usesBottomAlignedViewport]) {
            frame.origin.y = self.windowGeometry.nativePortraitSize.height - CGRectGetHeight(frame);
        }
        if (!CGRectEqualToRect([settings frame], frame)) [settings setFrame:frame];
        if (self.windowGeometry.portraitViewport.width > 0) {
            UIEdgeInsets insets = self.portraitViewportInsets;
            if (UIInterfaceOrientationIsPortrait([self hostedPresentationSourceOrientation])) insets.bottom += self.viewportKeyboardHeight;
            [settings setSafeAreaInsetsPortrait:insets];
        }
        return;
    }
    UIInterfaceOrientation source = [self hostedPresentationSourceOrientation];
    if (self.windowGeometry.portraitViewport.width > 0 && UIInterfaceOrientationIsPortrait(source)) {
        [settings setFrame:(CGRect){CGPointZero, [self hostedCanvasSizeForOrientation:source]}];
        UIEdgeInsets insets = self.portraitViewportInsets;
        insets.bottom += self.viewportKeyboardHeight;
        [settings setSafeAreaInsetsPortrait:insets];
        return;
    }
    if (POSystemMajorVersion() == 15 &&
        scene == self.ownedHostedScene) {
        CGRect canonicalFrame = POCanonicalApplicationSceneFrame(settings);
        CGRect currentFrame = CGRectZero;
        SEL frameSelector = NSSelectorFromString(@"frame");
        if ([settings respondsToSelector:frameSelector]) {
            currentFrame = ((CGRect (*)(id, SEL))objc_msgSend)(settings, frameSelector);
        }
        if (!POSceneSizesMatch(currentFrame.size, canonicalFrame.size)) {
            SEL setFrameSelector = NSSelectorFromString(@"setFrame:");
            if ([settings respondsToSelector:setFrameSelector]) {
                ((void (*)(id, SEL, CGRect))objc_msgSend)(settings, setFrameSelector, canonicalFrame);
            }
        }
        self.ownedHostedSceneServerFrameCanonicalized = YES;
        return;
    }
    if (![self shouldRetainHostedServerFrameForScene:scene]) {
        CGRect nativeFrame = PONativeSceneFrame(settings);
        if (!CGRectEqualToRect([settings frame], nativeFrame)) [settings setFrame:nativeFrame];
        return;
    }

    UIInterfaceOrientation sourceOrientation = [self hostedPresentationSourceOrientation];
    CGSize hostedCanvas = POHostedCanvasSizeForOrientation(sourceOrientation);

    CGRect hostedFrame = (CGRect){ CGPointZero, hostedCanvas };
    CGRect currentFrame = CGRectZero;
    SEL frameSelector = NSSelectorFromString(@"frame");
    if ([settings respondsToSelector:frameSelector]) {
        currentFrame = ((CGRect (*)(id, SEL))objc_msgSend)(settings, frameSelector);
    }
    if (!POSceneSizesMatch(currentFrame.size, hostedCanvas)) {
        SEL setFrameSelector = NSSelectorFromString(@"setFrame:");
        if ([settings respondsToSelector:setFrameSelector]) {
            ((void (*)(id, SEL, CGRect))objc_msgSend)(settings, setFrameSelector, hostedFrame);
        }
    }

    if (scene == self.ownedHostedScene) {
        self.ownedHostedSceneServerFrameCanonicalized = NO;
    } else if (scene == self.systemHostedSnapshotScene) {
        self.systemHostedServerFrameCanonicalized = NO;
    }
}

- (void)setForeground:(BOOL)foreground forScene:(FBScene *)scene{
    [self mutateSettingsForScene:scene withBlock:^(id settings){
        if (foreground && self.isForegroundLeaseActive && scene == self.hostedScene) {
            UIInterfaceOrientation sourceOrientation = [self hostedPresentationSourceOrientation];
            UIInterfaceOrientation targetOrientation = self.hostedInterfaceOrientation;
            BOOL restoringRuntimeCrossOrientation =
                self.runtimeHostedOrientationAuthorityActive &&
                POIsConcreteInterfaceOrientation(sourceOrientation) &&
                POIsConcreteInterfaceOrientation(targetOrientation) &&
                !POOrientationCategoriesMatch(sourceOrientation, targetOrientation);

            if (restoringRuntimeCrossOrientation) {
                POSetInterfaceOrientationOnSettings(settings, targetOrientation);
                POApplyCrossOrientationMapToSettings(settings, targetOrientation);
            } else if (!self.runtimeHostedOrientationAuthorityActive) {
                POSetInterfaceOrientationOnSettings(settings, sourceOrientation);
            }
            if (!restoringRuntimeCrossOrientation && POSystemMajorVersion() == 15) {
                POApplyCrossOrientationMapToSettings(settings, sourceOrientation);
            }
            [self enforceHostedServerFrameOnSettings:settings scene:scene];
        }
        POSetForegroundFlags(settings, foreground);
    }];
}

- (void)restoreSystemInterfaceOrientationForScene:(FBScene *)scene bundleId:(NSString *)bundleId {
    UIInterfaceOrientation targetOrientation = POCurrentSystemInterfaceOrientation();
    UIInterfaceOrientationMask supportedMask = [POApplicationHelper supportedInterfaceOrientationsForBundleId:bundleId];
    if (!POOrientationMaskContainsOrientation(supportedMask, targetOrientation)) {
        targetOrientation = POHostedOrientation(supportedMask, UIInterfaceOrientationUnknown);
    }

    [self mutateSettingsForScene:scene withBlock:^(id settings){
        POSetForegroundFlags(settings, NO);
        SEL setOrientationSelector = NSSelectorFromString(@"setInterfaceOrientation:");
        if (POIsConcreteInterfaceOrientation(targetOrientation) &&
            [settings respondsToSelector:setOrientationSelector]) {
            ((void (*)(id, SEL, NSInteger))objc_msgSend)(settings, setOrientationSelector,
                                                         (NSInteger)targetOrientation);
        }
    }];
}

- (void)clearSystemHostedSettingsSnapshot {
    self.systemHostedSnapshotScene = nil;
    self.systemHostedOriginalSettings = nil;
    self.systemHostedOriginalFrame = CGRectZero;
    self.systemHostedInitialFrameApplied = NO;
    self.systemHostedServerFrameCanonicalized = NO;
}

- (void)captureSystemHostedSettingsIfNeededForScene:(FBScene *)scene {
    if (!scene || scene == self.ownedHostedScene) {
        return;
    }
    if (self.systemHostedSnapshotScene == scene && self.systemHostedOriginalSettings) {
        return;
    }

    [self clearSystemHostedSettingsSnapshot];
    @try {
        id settings = [scene respondsToSelector:@selector(settings)] ? [scene settings] : nil;
        id snapshot = [settings mutableCopy];
        if (!snapshot) {
            return;
        }
        CGRect originalFrame = PONativeSceneFrame(settings);
        [snapshot setFrame:originalFrame];
        self.systemHostedSnapshotScene = scene;
        self.systemHostedOriginalSettings = snapshot;
        self.systemHostedOriginalFrame = originalFrame;
    } @catch (NSException *exception) {
        [self clearSystemHostedSettingsSnapshot];
    }
}

- (void)prepareSystemHostedInitialGeometryIfNeededForScene:(FBScene *)scene
                                                  bundleId:(NSString *)bundleId {
    if (PODeviceIdiom() == UIUserInterfaceIdiomPhone ||
        !scene || bundleId.length == 0 || scene != self.systemHostedSnapshotScene ||
        [self.sceneDelegate windowGeometryForBundleId:bundleId].portraitViewport.width > 0 ||
        !self.systemHostedOriginalSettings || self.systemHostedInitialFrameApplied ||
        scene == self.ownedHostedScene ||
        (POSystemMajorVersion() != 15 &&
         ![self requiresCrossOrientationHostingForBundleId:bundleId])) {
        return;
    }

    UIInterfaceOrientation hostedOrientation =
        [self preferredHostedInterfaceOrientationForBundleId:bundleId];
    if (!POIsConcreteInterfaceOrientation(hostedOrientation)) {
        return;
    }
    if (POSystemMajorVersion() == 15) {
        self.systemHostedInitialFrameApplied = NO;
        self.systemHostedServerFrameCanonicalized = YES;
        return;
    }

    CGSize hostedCanvas = POHostedCanvasSizeForOrientation(hostedOrientation);
    if (POSceneSizesMatch(hostedCanvas, self.systemHostedOriginalFrame.size)) {
        return;
    }

    CGRect initialFrame = (CGRect){ CGPointZero, hostedCanvas };
    self.systemHostedInitialFrameApplied = YES;
    self.systemHostedServerFrameCanonicalized = NO;
    [self mutateSettingsForScene:scene withBlock:^(id settings){
        SEL frameSelector = NSSelectorFromString(@"setFrame:");
        if ([settings respondsToSelector:frameSelector]) {
            ((void (*)(id, SEL, CGRect))objc_msgSend)(settings, frameSelector, initialFrame);
        }
    }];
}

-(void)prepareSystemDefaultSceneForHosting:(FBScene *)scene bundleId:(NSString *)bundleId{
    if (!scene || bundleId.length == 0 || scene == self.ownedHostedScene) {
        return;
    }
    [self captureSystemHostedSettingsIfNeededForScene:scene];
    [self prepareSystemHostedInitialGeometryIfNeededForScene:scene bundleId:bundleId];
}

- (void)canonicalizeSystemHostedSceneServerFrameIfNeededForScene:(FBScene *)scene {
    if (PODeviceIdiom() == UIUserInterfaceIdiomPhone || self.windowGeometry.portraitViewport.width > 0 ||
        !scene || scene != self.systemHostedSnapshotScene || !self.systemHostedOriginalSettings ||
        !self.systemHostedInitialFrameApplied || self.systemHostedServerFrameCanonicalized ||
        !self.isForegroundLeaseActive || scene != self.hostedScene ||
        CGRectGetWidth(self.systemHostedOriginalFrame) <= 0 ||
        CGRectGetHeight(self.systemHostedOriginalFrame) <= 0) {
        return;
    }

    if (POSystemMajorVersion() == 15 &&
        [self shouldRetainHostedServerFrameForScene:scene]) {
        return;
    }

    CGRect canonicalFrame = self.systemHostedOriginalFrame;
    self.systemHostedServerFrameCanonicalized = YES;
    [self mutateSettingsForScene:scene withBlock:^(id settings){
        SEL frameSelector = NSSelectorFromString(@"setFrame:");
        if ([settings respondsToSelector:frameSelector]) {
            ((void (*)(id, SEL, CGRect))objc_msgSend)(settings, frameSelector, canonicalFrame);
        }
    }];
}

- (BOOL)restoreSystemHostedSettingsSnapshotIfPossibleForScene:(FBScene *)scene {
    if (!scene || scene != self.systemHostedSnapshotScene || !self.systemHostedOriginalSettings) {
        return NO;
    }
    @try {
        id mutableSettings = [self.systemHostedOriginalSettings mutableCopy];
        if (!mutableSettings || ![mutableSettings respondsToSelector:@selector(setForeground:)]) return NO;
        POSetForegroundFlags(mutableSettings, NO);
        if ([scene respondsToSelector:@selector(updateSettings:withTransitionContext:completion:)]) {
            [scene updateSettings:mutableSettings withTransitionContext:nil completion:nil];
        } else if ([scene respondsToSelector:@selector(updateSettings:withTransitionContext:)]) {
            [scene updateSettings:mutableSettings withTransitionContext:nil];
        } else {
            return NO;
        }
        return YES;
    } @catch (NSException *exception) {
        return NO;
    }
}

- (void)scheduleHostedOrientationPublicationForScene:(FBScene *)scene {
    if (!scene || !self.isForegroundLeaseActive || self.hostedScene != scene) {
        return;
    }
    [self publishUpdatedSceneStacks];
}

- (void)startObservingHostedSceneEvents:(FBScene *)scene {
    if (!scene || self.observedContentStateScene == scene) return;
    [self stopObservingHostedSceneEvents];

    SEL contentStateSelector = NSSelectorFromString(@"contentState");
    if ([scene respondsToSelector:contentStateSelector]) {
        @try {
            [scene addObserver:self
                    forKeyPath:@"contentState"
                       options:NSKeyValueObservingOptionPrior
                       context:NULL];
            self.observedContentStateScene = scene;
        } @catch (__unused NSException *exception) {
            self.observedContentStateScene = nil;
        }
    }
}

- (void)stopObservingHostedSceneEvents {
    FBScene *clientScene = self.observedClientSettingsScene;
    if (clientScene) {
        SEL removeObserverSelector = NSSelectorFromString(@"removeObserver:");
        if ([clientScene respondsToSelector:removeObserverSelector]) {
            ((void (*)(id, SEL, id))objc_msgSend)(clientScene, removeObserverSelector, self);
        }
    }
    self.observedClientSettingsScene = nil;

    FBScene *contentScene = self.observedContentStateScene;
    if (contentScene) {
        @try {
            [contentScene removeObserver:self forKeyPath:@"contentState"];
        } @catch (__unused NSException *exception) {
        }
    }
    self.observedContentStateScene = nil;
}

- (void)scene:(FBScene *)scene
    didUpdateClientSettingsWithDiff:(id)__unused diff
    oldClientSettings:(id)__unused oldClientSettings
    transitionContext:(id)__unused transitionContext {
    [self handleHostedClientSettingsUpdateForScene:scene];
}

- (void)scene:(FBScene *)scene didUpdateSettings:(id)__unused settings {
    if (scene != self.hostedScene || !self.isForegroundLeaseActive || [scene.settings isForeground]) return;
    NSUInteger generation = self.activeLeaseGeneration;
    dispatch_async(dispatch_get_main_queue(), ^{
        if (scene == self.hostedScene && self.isForegroundLeaseActive &&
            generation == self.activeLeaseGeneration && ![scene.settings isForeground]) {
            [self setForeground:YES forScene:scene];
        }
    });
}

- (void)sceneContentStateDidChange:(FBScene *)scene {
    if (scene == self.hostedScene && self.isForegroundLeaseActive) {
        [self publishUpdatedSceneStacks];
    }
}

- (void)handleHostedClientSettingsUpdateForScene:(FBScene *)scene {
    if (!scene || !self.isForegroundLeaseActive || self.hostedScene != scene ||
        self.activeLeaseGeneration == 0) {
        return;
    }
    id clientSettings = POClientSettingsForScene(scene);
    UIInterfaceOrientation observedOrientation = PORuntimeInterfaceOrientationFromClientSettings(clientSettings);
    if (POSystemMajorVersion() >= 16) {
        if (!self.runtimeHostedOrientationAuthorityActive) {
            UIInterfaceOrientationMask supported = POSupportedInterfaceOrientationsFromClientSettings(clientSettings);
            if (!supported || POOrientationMaskContainsOrientation(supported, self.hostedInterfaceOrientation) ||
                !POIsConcreteInterfaceOrientation(observedOrientation)) {
                [self publishUpdatedSceneStacks];
                return;
            }
            self.activeSurfaceSourceOrientation = observedOrientation;
        }
        if (!POIsConcreteInterfaceOrientation(observedOrientation)) {
            return;
        }
        UIInterfaceOrientation previousOrientation = self.hostedInterfaceOrientation;
        self.hostedInterfaceOrientation = observedOrientation;
        if (POInterfaceOrientationFromSettings(scene.settings) != observedOrientation) {
            NSUInteger generation = self.activeLeaseGeneration;
            [self mutateSettingsForScene:scene withBlock:^(id settings) {
                POSetInterfaceOrientationOnSettings(settings, observedOrientation);
            } completion:^{
                if (self.hostedScene == scene && self.activeLeaseGeneration == generation) {
                    [self publishUpdatedSceneStacks];
                }
            }];
            return;
        }
        if (observedOrientation == previousOrientation &&
            !self.forceNextPublishedSceneStackRebuild) {
            return;
        }
        [self publishUpdatedSceneStacks];
        return;
    }
    if (!self.runtimeHostedOrientationAuthorityActive) {
        [self publishUpdatedSceneStacks];
        return;
    }
    if (POIsConcreteInterfaceOrientation(observedOrientation)) {
        self.runtimeClientOrientationBaselineEstablished = YES;
    } else if (self.runtimeClientOrientationBaselineEstablished) {
        observedOrientation = POLiveLeadingInterfaceOrientationFromClientSettings(
            clientSettings, self.hostedInterfaceOrientation);
    }

    if (!POIsConcreteInterfaceOrientation(observedOrientation)) {
        [self publishUpdatedSceneStacks];
        return;
    }

    BOOL sourceCategoryDiffers =
        POIsConcreteInterfaceOrientation(self.activeSurfaceSourceOrientation) &&
        !POOrientationCategoriesMatch(self.activeSurfaceSourceOrientation, observedOrientation);
    BOOL sameCategory = POIsConcreteInterfaceOrientation(self.hostedInterfaceOrientation) &&
        POOrientationCategoriesMatch(observedOrientation, self.hostedInterfaceOrientation);
    self.hostedInterfaceOrientation = observedOrientation;
    UIInterfaceOrientation effectiveOrientation =
        POEffectiveInterfaceOrientationFromClientSettings(clientSettings);
    if (effectiveOrientation == observedOrientation &&
        [self rebaseHostedSurfaceForCurrentOrientation]) {
        return;
    }

    if (sameCategory) {
        UIInterfaceOrientation interfaceOrientation = POInterfaceOrientationFromSettings(clientSettings);
        BOOL clientConfirmedRetainedSource =
            self.retainedRuntimeSourceRebasePending &&
            POIsConcreteInterfaceOrientation(interfaceOrientation) &&
            POIsConcreteInterfaceOrientation(effectiveOrientation) &&
            POOrientationCategoriesMatch(interfaceOrientation, effectiveOrientation) &&
            POOrientationCategoriesMatch(effectiveOrientation, observedOrientation) &&
            sourceCategoryDiffers;

        if (clientConfirmedRetainedSource) {
            self.activeSurfaceSourceOrientation = effectiveOrientation;
            self.retainedRuntimeSourceRebasePending = NO;
        } else if (self.retainedRuntimeSourceRebasePending && !sourceCategoryDiffers) {
            self.retainedRuntimeSourceRebasePending = NO;
        }
        [self publishUpdatedSceneStacks];
        return;
    }

    UIInterfaceOrientation initialOrientation =
        [self preferredHostedInterfaceOrientationForBundleId:self.hostedBundleId];
    if (POOrientationCategoriesMatch(observedOrientation, initialOrientation) &&
        [self rebaseHostedSurfaceForCurrentOrientation]) {
        return;
    }
    [self publishUpdatedSceneStacks];
}

- (id)keyboardFocusRuleForScene:(FBScene *)scene {
    UIApplication *app = UIApplication.sharedApplication;
    UIWindowScene *main = POMainDisplayScene();
    Class targetClass = NSClassFromString(@"SBKeyboardFocusTarget");
    if (![main isKindOfClass:NSClassFromString(@"SBWindowScene")] ||
        ![app respondsToSelector:@selector(keyboardFocusController)] ||
        ![targetClass respondsToSelector:@selector(targetForFBScene:)]) return nil;

    SBKeyboardFocusCoordinator *coordinator = app.keyboardFocusController;
    if (![coordinator respondsToSelector:@selector(deferFromSBWindowScene:toTarget:lockReason:)]) return nil;
    SBKeyboardFocusTarget *target = [targetClass targetForFBScene:scene];
    if (![target isKindOfClass:targetClass]) return nil;
    return [coordinator deferFromSBWindowScene:main toTarget:target lockReason:nil];
}

- (void)ensureLeaseResourcesForScene:(FBScene *)scene
                            bundleId:(NSString *)bundleId
                          generation:(NSUInteger)generation{
    if (!scene || bundleId.length == 0 || generation == 0 ||
        !self.isForegroundLeaseActive || self.activeLeaseGeneration != generation ||
        self.hostedScene != scene || ![self.hostedBundleId isEqualToString:bundleId]) {
        return;
    }
    if (!self.processAssertion) {
        [self acquireProcessAssertionForBundleId:bundleId];
    }
    if (@available(iOS 27.0, *)) {
        if (!self.keyboardFocusRule) {
            self.keyboardFocusRule = [self keyboardFocusRuleForScene:scene];
        }
    }
}

- (void)canonicalizeOwnedHostedSceneServerFrameIfNeededForScene:(FBScene *)scene {
    if (PODeviceIdiom() == UIUserInterfaceIdiomPhone || self.windowGeometry.portraitViewport.width > 0 ||
        !scene || scene != self.ownedHostedScene ||
        self.ownedHostedSceneServerFrameCanonicalized ||
        !self.isForegroundLeaseActive || scene != self.hostedScene) {
        return;
    }
    CGRect canonicalFrame = CGRectZero;
    @try {
        id sceneSettings = [scene respondsToSelector:@selector(settings)] ? [scene settings] : nil;
        SEL displaySelector = NSSelectorFromString(@"displayConfiguration");
        id displayConfiguration = sceneSettings && [sceneSettings respondsToSelector:displaySelector]
            ? ((id (*)(id, SEL))objc_msgSend)(sceneSettings, displaySelector)
            : nil;
        SEL boundsSelector = NSSelectorFromString(@"bounds");
        if (displayConfiguration && [displayConfiguration respondsToSelector:boundsSelector]) {
            canonicalFrame = ((CGRect (*)(id, SEL))objc_msgSend)(displayConfiguration, boundsSelector);
        }
    } @catch (NSException *exception) {
    }

    if (CGRectGetWidth(canonicalFrame) <= 0 || CGRectGetHeight(canonicalFrame) <= 0) {
        CGSize screenSize = UIScreen.mainScreen.bounds.size;
        canonicalFrame = CGRectMake(0, 0,
                                    MIN(screenSize.width, screenSize.height),
                                    MAX(screenSize.width, screenSize.height));
    }

    self.ownedHostedSceneServerFrameCanonicalized = YES;
    [self mutateSettingsForScene:scene withBlock:^(id settings){
        SEL frameSelector = NSSelectorFromString(@"setFrame:");
        if ([settings respondsToSelector:frameSelector]) {
            ((void (*)(id, SEL, CGRect))objc_msgSend)(settings, frameSelector, canonicalFrame);
        }
    }];
}

- (void)mutateSettingsForScene:(FBScene *)scene withBlock:(void (^)(id settings))block{
    [self mutateSettingsForScene:scene withBlock:block completion:nil];
}

- (void)mutateSettingsForScene:(FBScene *)scene
                     withBlock:(void (^)(id settings))block
                    completion:(dispatch_block_t)completion {
    [self mutateSettingsForScene:scene
                       withBlock:block
               transitionContext:nil
                      completion:completion];
}

- (void)mutateSettingsForScene:(FBScene *)scene
                     withBlock:(void (^)(id settings))block
             transitionContext:(id)transitionContext
                    completion:(dispatch_block_t)completion {
    if (!scene || !block) return;
    @try {
        id settings = nil;
        if ([scene respondsToSelector:@selector(mutableSettings)]) {
            settings = [[scene mutableSettings] mutableCopy];
        }
        if (!settings && [scene respondsToSelector:@selector(settings)]) {
            settings = [[scene settings] mutableCopy];
        }
        if (!settings) {
            settings = [[scene valueForKey:@"_mutableSettings"] mutableCopy];
        }
        if (!settings) {
            settings = [[scene valueForKey:@"_settings"] mutableCopy];
        }
        if (!settings) {
            return;
        }
        block(settings);
        if ([scene respondsToSelector:@selector(updateSettings:withTransitionContext:completion:)]) {
            [scene updateSettings:settings withTransitionContext:transitionContext completion:completion];
        } else {
            [scene updateSettings:settings withTransitionContext:transitionContext];
            if (completion) {
                completion();
            }
        }
    } @catch (__unused NSException *exception) {
    }
}

- (void)observeLayerManager:(FBSceneLayerManager *)layerManager{
    if (self.observingLayers && self.hostedLayerManager == layerManager) {
        return;
    }
    [self stopObservingLayerManager];
    self.hostedLayerManager = layerManager;
    @try {
        [layerManager addObserver:self
                       forKeyPath:@"layers"
                          options:NSKeyValueObservingOptionPrior
                           context:NULL];
        self.observingLayers = YES;
    } @catch (NSException *exception) {
    }
}

- (void)stopObservingLayerManager{
    if (!self.observingLayers || !self.hostedLayerManager) {
        self.observingLayers = NO;
        return;
    }
    @try {
        [self.hostedLayerManager removeObserver:self forKeyPath:@"layers"];
    } @catch (NSException *exception) {
    }
    self.observingLayers = NO;
}

- (UIView *)hostForMainLayer:(FBSceneLayer *)layer frame:(CGRect)frame orientation:(UIInterfaceOrientation)orientation {
    @try {
        UIView *host = [[NSClassFromString(@"_UIContextLayerHostView") alloc] initWithSceneLayer:layer];
        if (!host) return nil;
        POConfigureIOS26ScenePresentationContext(host);
        POApplyIOS26HostTransformer(host, orientation, self.presentationInterfaceOrientation);
        host.frame = frame;
        host.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        return host;
    } @catch (__unused NSException *exception) {
        return nil;
    }
}

// 主画面未换时，只更新有变化的上层内容。
- (BOOL)updateOverlayLayers:(NSArray<FBSceneLayer *> *)layers inStack:(UIView *)stack {
    NSArray<FBSceneLayer *> *previous = self.publishedMainLayers;
    if (!previous.count || previous.firstObject != layers.firstObject ||
        !self.publishedGeneration || self.publishedGeneration != self.activeLeaseGeneration ||
        !self.runtimeHostedOrientationAuthorityActive || self.ios26HostedContentAwaitingInvalidation ||
        self.ios26HostedContentRecoveryPending || !stack.window) return NO;
    UIView *container = self.ios26PresentationContainer;
    if (container) {
        SEL selector = NSSelectorFromString(@"hasContent");
        @try {
            return container.superview == stack && [container respondsToSelector:selector] &&
                ((BOOL (*)(id, SEL))objc_msgSend)(container, selector);
        } @catch (__unused NSException *exception) {
            return NO;
        }
    }

    NSArray<UIView *> *hosts = stack.subviews;
    if (hosts.count != previous.count) return NO;
    NSUInteger prefix = 1;
    while (prefix < previous.count && prefix < layers.count && previous[prefix] == layers[prefix]) prefix++;
    NSMutableArray<UIView *> *additions = [NSMutableArray array];
    CGRect frame = (CGRect){CGPointZero, self.publishedSceneStackSize};
    for (NSUInteger index = prefix; index < layers.count; index++) {
        UIView *host = [self hostForMainLayer:layers[index] frame:frame orientation:self.publishedSceneStackOrientation];
        if (!host) return NO;
        [additions addObject:host];
    }
    if (stack != self.publishedSceneStack || previous != self.publishedMainLayers ||
        self.publishedGeneration != self.activeLeaseGeneration) return NO;
    for (UIView *host in additions) [stack addSubview:host];
    for (NSUInteger index = prefix; index < hosts.count; index++) [hosts[index] removeFromSuperview];
    return YES;
}

- (UIView *)sceneStackForScene:(FBScene *)scene
                     mainLayers:(NSArray<FBSceneLayer *> *)mainLayers
                    otherLayers:(NSArray<FBSceneLayer *> *)otherLayers
                keyboardIndexes:(NSIndexSet *)keyboardIndexes
             keyboardSceneStack:(UIView **)keyboardStackOut
            hasKeyboardLayerOut:(BOOL *)hasKeyboardLayerOut{
    BOOL hasKeyboardLayer = keyboardIndexes.count > 0;
    FBSceneLayer *keyboardLayer = hasKeyboardLayer ? otherLayers[keyboardIndexes.lastIndex] : nil;
    UIInterfaceOrientation sourceOrientation = [self hostedPresentationSourceOrientation];
    CGSize targetStackSize = POVisibleCanvas(self.windowGeometry, sourceOrientation);
    id<ContextHostManagerExternalSceneDelegate> delegate = self.sceneDelegate;
    CGSize systemStackSize = CGSizeZero;
    if (otherLayers.count && [delegate respondsToSelector:@selector(contextManagerPreferredSystemSceneStackSize:)]) {
        systemStackSize = [delegate contextManagerPreferredSystemSceneStackSize:self];
    }
    if (systemStackSize.width <= 0 || systemStackSize.height <= 0) {
        systemStackSize = targetStackSize;
    }

    BOOL systemCanvasValid = systemStackSize.width > 0 && systemStackSize.height > 0;
    CGSize keyboardPresentationCanvasSize = hasKeyboardLayer ? POHostedCanvasSizeForOrientation(UIInterfaceOrientationPortrait) : CGSizeZero;
    CGSize canonicalLandscapeCanvasSize = CGSizeMake(keyboardPresentationCanvasSize.height,
                                                     keyboardPresentationCanvasSize.width);
    BOOL hostedCanvasIsCanonicalLandscape =
        POSceneSizesMatch(targetStackSize, canonicalLandscapeCanvasSize) &&
        targetStackSize.width > targetStackSize.height;
    BOOL shellUsesSupportedFullscreenCanvas = systemCanvasValid &&
        (POSceneSizesMatch(systemStackSize, keyboardPresentationCanvasSize) ||
         POSceneSizesMatch(systemStackSize, canonicalLandscapeCanvasSize));
    BOOL customViewport = self.windowGeometry.portraitViewport.width > 0 && UIInterfaceOrientationIsPortrait(sourceOrientation);
    BOOL needsKeyboardCanvas = customViewport || (
        UIInterfaceOrientationIsLandscape(sourceOrientation) &&
        hostedCanvasIsCanonicalLandscape && shellUsesSupportedFullscreenCanvas);

    CGSize mainStackSize = [self hostedCanvasSizeForOrientation:sourceOrientation];
    if (mainStackSize.width <= 0 || mainStackSize.height <= 0) {
        mainStackSize = targetStackSize;
    }
    CGRect mainStackFrame = (CGRect){ CGPointZero, mainStackSize };
    CGRect targetStackFrame = (CGRect){ CGPointZero, targetStackSize };
    CGRect systemStackFrame = (CGRect){ CGPointZero, systemStackSize };

    NSUInteger generation = self.activeLeaseGeneration;
    BOOL forceSceneStackRebuild = self.forceNextPublishedSceneStackRebuild;
    self.forceNextPublishedSceneStackRebuild = NO;
    BOOL samePublishedContract = CGSizeEqualToSize(self.publishedSceneStackSize, mainStackSize) &&
        self.publishedSceneStackOrientation == sourceOrientation;
    BOOL sameScene = self.publishedScene == scene && self.publishedSceneStack.subviews.count > 0;
    BOOL usesLiveContainer = sameScene && POSystemMajorVersion() >= 27 &&
        self.ios26PresentationContainer.superview == self.publishedSceneStack;
    BOOL samePublishedLayers = sameScene && POMainLayerIdentitiesEqual(self.publishedMainLayers, mainLayers);
    if (!forceSceneStackRebuild && sameScene && samePublishedContract && !samePublishedLayers) {
        samePublishedLayers = usesLiveContainer || [self updateOverlayLayers:mainLayers inStack:self.publishedSceneStack];
        if (scene != self.hostedScene || generation != self.activeLeaseGeneration) return nil;
        if (samePublishedLayers) {
            self.publishedMainLayers = mainLayers;
        }
    }
    BOOL ios15LiveContractRebase =
        POSystemMajorVersion() == 15 &&
        samePublishedLayers && !samePublishedContract;
    BOOL ios26LiveContractRebase =
        POSystemMajorVersion() >= 26 &&
        samePublishedLayers && !samePublishedContract && self.ios26PresentationContainer;
    BOOL resizeLiveStack = samePublishedLayers && !samePublishedContract &&
        self.publishedSceneStackOrientation == sourceOrientation;
    BOOL reuseMainStack = !forceSceneStackRebuild && samePublishedLayers &&
        (samePublishedContract || resizeLiveStack || ios15LiveContractRebase || ios26LiveContractRebase);

    Class ios26ContainerClass = !reuseMainStack && POSystemMajorVersion() >= 26
        ? NSClassFromString(@"_UISceneLayerHostContainerView") : Nil;
    SEL ios26ContainerInitSelector = NSSelectorFromString(@"initWithScene:debugDescription:");
    BOOL canCreateIOS26Container = POSystemMajorVersion() >= 26 &&
        ios26ContainerClass && [ios26ContainerClass instancesRespondToSelector:ios26ContainerInitSelector];
    if (!reuseMainStack && self.publishedSceneStack &&
        !self.publishedSceneStack.superview) {
        [self invalidateIOS26PresentationContainersInSceneStack:self.publishedSceneStack];
    }
    UIView *sceneStack = reuseMainStack
        ? self.publishedSceneStack
        : [[UIView alloc] initWithFrame:mainStackFrame];

    if (reuseMainStack && !samePublishedContract) {
        [UIView performWithoutAnimation:^{
            sceneStack.bounds = (CGRect){ CGPointZero, mainStackSize };
            for (UIView *hostView in sceneStack.subviews) {
                hostView.frame = sceneStack.bounds;
                hostView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
            }
            if (ios26LiveContractRebase) {
                UIView *container = self.ios26PresentationContainer;
                id context = POCreateIOS26ScenePresentationContext(sourceOrientation,
                                                                   self.presentationInterfaceOrientation);
                SEL setContextSelector = NSSelectorFromString(@"_setPresentationContext:");
                if (context && [container respondsToSelector:setContextSelector]) {
                    self.ios26PresentationContext = context;
                    ((void (*)(id, SEL, id))objc_msgSend)(container,
                                                          setContextSelector,
                                                          context);
                }
                container.frame = sceneStack.bounds;
                PONormalizeIOS26PresentationContainerGeometry(container);
            }
        }];
    }

    BOOL singleKeyboard = hasKeyboardLayer && !needsKeyboardCanvas && otherLayers.count == 1 &&
        POSystemMajorVersion() >= 27;
    UIView *previousKeyboardStack = self.publishedKeyboardStack;
    if (usesLiveContainer && reuseMainStack && samePublishedContract && singleKeyboard &&
        self.publishedKeyboardLayer == keyboardLayer && previousKeyboardStack.subviews.count &&
        CGSizeEqualToSize(previousKeyboardStack.bounds.size, targetStackSize)) {
        if (keyboardStackOut) *keyboardStackOut = previousKeyboardStack;
        if (hasKeyboardLayerOut) *hasKeyboardLayerOut = YES;
        return sceneStack;
    }
    UIView *keyboardSceneStack = otherLayers.count ? [[UIView alloc]
        initWithFrame:(hasKeyboardLayer ? targetStackFrame : systemStackFrame)] : nil;
    UIView *keyboardPresentationCanvas = nil;
    UIView *ios26PresentationContainer = nil;

    if (!reuseMainStack) {
        self.ios26PresentationContainer = nil;
        self.ios26PresentationContext = nil;
    }
    if (canCreateIOS26Container) {
        SEL setDataSourceSelector = NSSelectorFromString(@"_setDataSource:");
        SEL setContextSelector = NSSelectorFromString(@"_setPresentationContext:");
        id context = POCreateIOS26ScenePresentationContext(sourceOrientation,
                                                           self.presentationInterfaceOrientation);
        if (context) {
            ios26PresentationContainer = ((id (*)(id, SEL, id, id))objc_msgSend)(
                [ios26ContainerClass alloc],
                ios26ContainerInitSelector,
                scene,
                [NSString stringWithFormat:@"PullOverX %@", self.hostedBundleId ?: kPORequester]);
            if (ios26PresentationContainer) {
                self.ios26PresentationContext = context;
                if ([ios26PresentationContainer respondsToSelector:setContextSelector]) {
                    ((void (*)(id, SEL, id))objc_msgSend)(ios26PresentationContainer,
                                                           setContextSelector,
                                                           context);
                }
                if ([ios26PresentationContainer respondsToSelector:setDataSourceSelector]) {
                    ((void (*)(id, SEL, id))objc_msgSend)(ios26PresentationContainer,
                                                           setDataSourceSelector,
                                                           self);
                }
                ios26PresentationContainer.frame = sceneStack.bounds;
                ios26PresentationContainer.autoresizingMask =
                    UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
                [sceneStack addSubview:ios26PresentationContainer];
                [sceneStack layoutIfNeeded];
                PONormalizeIOS26PresentationContainerGeometry(ios26PresentationContainer);
                self.ios26PresentationContainer = ios26PresentationContainer;
            }
        }
    }

    for (NSUInteger index = 0; index < otherLayers.count; index++) {
        FBSceneLayer *layer = otherLayers[index];
        @try {
            if ([keyboardIndexes containsIndex:index]) {
                UIView *keyboardHostContainer = keyboardSceneStack;
                if (needsKeyboardCanvas) {
                    if (!keyboardPresentationCanvas) {
                        keyboardPresentationCanvas = [[UIView alloc]
                            initWithFrame:(CGRect){ CGPointZero, keyboardPresentationCanvasSize }];
                        keyboardPresentationCanvas.bounds = (CGRect){ CGPointZero, keyboardPresentationCanvasSize };
                        CGAffineTransform rotation =
                            CGAffineTransformMakeRotation(POOrientationAngle(sourceOrientation));
                        CGSize oriented = CGRectApplyAffineTransform(keyboardPresentationCanvas.bounds, rotation).size;
                        CGFloat scale = CGRectGetWidth(keyboardSceneStack.bounds) / oriented.width;
                        keyboardPresentationCanvas.transform = CGAffineTransformScale(rotation, scale, scale);
                        keyboardPresentationCanvas.center = CGPointMake(CGRectGetMidX(keyboardSceneStack.bounds),
                            CGRectGetMaxY(keyboardSceneStack.bounds) - oriented.height * scale / 2);
                        [keyboardSceneStack addSubview:keyboardPresentationCanvas];
                    }
                    keyboardHostContainer = keyboardPresentationCanvas;
                }
                Class keyboardHostClass = objc_getClass("_UIKeyboardLayerHostView");
                _UIKeyboardLayerHostView *hostView = [[keyboardHostClass alloc] initWithKeyboardLayer:layer owningScene:scene];
                hostView.frame = keyboardHostContainer.bounds;
                hostView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
                [keyboardHostContainer addSubview:hostView];
            } else {
                Class externalHostClass = objc_getClass("_UIExternalSceneLayerHostView");
                _UIExternalSceneLayerHostView *hostView = [[externalHostClass alloc] initWithSceneLayer:layer parentScene:scene];
                hostView.frame = keyboardSceneStack.bounds;
                [keyboardSceneStack addSubview:hostView];
            }
        } @catch (__unused NSException *exception) {
        }
    }

    if (!reuseMainStack && !ios26PresentationContainer) {
        for (FBSceneLayer *layer in mainLayers) {
            UIView *host = [self hostForMainLayer:layer frame:mainStackFrame orientation:sourceOrientation];
            if (host) [sceneStack addSubview:host];
        }
    }

    if (scene != self.hostedScene || generation != self.activeLeaseGeneration) return nil;
    if (!reuseMainStack || !samePublishedContract) {
        self.ios26HostedContentStableSince = 0;
        self.publishedScene = scene;
        self.publishedSceneStack = sceneStack;
        self.publishedMainLayers = [mainLayers copy];
        self.publishedSceneStackSize = mainStackSize;
        self.publishedSceneStackOrientation = sourceOrientation;
    }

    self.publishedKeyboardLayer = singleKeyboard ? keyboardLayer : nil;
    self.publishedKeyboardStack = singleKeyboard ? keyboardSceneStack : nil;
    if (keyboardStackOut) {
        *keyboardStackOut = keyboardSceneStack;
    }
    if (hasKeyboardLayerOut) {
        *hasKeyboardLayerOut = hasKeyboardLayer;
    }
    return sceneStack;
}

- (void)notifyHostedContentUnavailable {
    if (self.ios26HostedContentUnavailableNotified) {
        return;
    }
    id<ContextHostManagerExternalSceneDelegate> delegate = self.sceneDelegate;
    if ([delegate respondsToSelector:@selector(contextManager:scene:hostedPresentationContentDidBecomeUnavailableForBundleId:hostGeneration:)]) {
        self.ios26HostedContentUnavailableNotified = YES;
        [delegate contextManager:self
                           scene:self.hostedScene
hostedPresentationContentDidBecomeUnavailableForBundleId:self.hostedBundleId
                      hostGeneration:self.activeLeaseGeneration];
    }
}

- (void)publishUpdatedSceneStacks {
    [self publishUpdatedSceneStacksFromObservation:NO];
}

- (void)publishUpdatedSceneStacksFromObservation:(BOOL)observed {
    if (!self.isForegroundLeaseActive) {
        return;
    }
    FBScene *scene = self.hostedScene;
    NSUInteger generation = self.activeLeaseGeneration;
    if (!scene || generation == 0) {
        return;
    }
    BOOL sceneValid = ![scene respondsToSelector:@selector(isValid)] || [(id)scene isValid];
    if (!sceneValid) {
        id<ContextHostManagerExternalSceneDelegate> delegate = self.sceneDelegate;
        if ([delegate respondsToSelector:@selector(contextManager:sceneDidBecomeInvalid:hostGeneration:)]) {
            dispatch_async(dispatch_get_main_queue(), ^{
                if (!self.isForegroundLeaseActive || self.hostedScene != scene ||
                    self.activeLeaseGeneration != generation) {
                    return;
                }
                [delegate contextManager:self sceneDidBecomeInvalid:scene hostGeneration:generation];
            });
        }
        return;
    }
    NSMutableArray<FBSceneLayer *> *mainLayers = [NSMutableArray array];
    NSMutableArray<FBSceneLayer *> *otherLayers = [NSMutableArray array];
    NSMutableIndexSet *keyboardIndexes = [NSMutableIndexSet indexSet];
    for (FBSceneLayer *layer in [self layersForScene:scene]) {
        POLayerKind kind = POClassifyLayer(layer);
        if (kind == POLayerMain) {
            [mainLayers addObject:layer];
        } else if (kind == POLayerKeyboard || kind == POLayerExternal) {
            if (kind == POLayerKeyboard) [keyboardIndexes addIndex:otherLayers.count];
            [otherLayers addObject:layer];
        }
    }
    BOOL hasRenderableMainLayer = mainLayers.count > 0;
    BOOL ready = hasRenderableMainLayer && [self isHostedSceneContentReadyForPublication:scene];
    if (generation != self.activeLeaseGeneration || scene != self.hostedScene) return;
    if (observed && POSystemMajorVersion() >= 26 && !self.ios26HostedContentRecoveryPending) {
        if (!ready) {
            self.ios26HostedContentAwaitingInvalidation = NO;
            self.ios26HostedContentStableSince = 0;
            [self notifyHostedContentUnavailable];
            if (generation != self.activeLeaseGeneration || scene != self.hostedScene) return;
            [self recoverIOS26HostedContentAfterOrientationChange];
            if (!self.ios26HostedContentRecoveryPending && generation == self.activeLeaseGeneration &&
                scene == self.hostedScene) [self publishUpdatedSceneStacks];
            return;
        }
        if (self.ios26HostedContentAwaitingInvalidation) {
            self.ios26HostedContentAwaitingInvalidation = NO;
            self.ios26HostedContentUnavailableNotified = NO;
        }
    }
    if (!hasRenderableMainLayer) return;
    BOOL geometryReady = [self isHostedGeometryReadyForScene:scene bundleId:self.hostedBundleId];
    if (generation != self.activeLeaseGeneration || scene != self.hostedScene) return;
    if (!geometryReady) return;
    if (scene == self.ownedHostedScene) {
        self.ownedHostedSceneCapabilityProven = YES;
    }
    if (!ready) return;
    if (POSystemMajorVersion() >= 26 &&
        self.ios26HostedContentRecoveryPending) {
        self.forceNextPublishedSceneStackRebuild = YES;
        self.ios26HostedContentRecoveryPending = NO;
        self.ios26HostedContentAwaitingInvalidation = NO;
        self.ios26HostedContentUnavailableNotified = NO;
    }
    UIView *keyboardSceneStack = nil;
    BOOL hasKeyboardLayer = NO;
    UIView *sceneStack = [self sceneStackForScene:scene
                                       mainLayers:mainLayers
                                      otherLayers:otherLayers
                                  keyboardIndexes:keyboardIndexes
                               keyboardSceneStack:&keyboardSceneStack
                              hasKeyboardLayerOut:&hasKeyboardLayer];

    if (self.hostedScene != scene || generation != self.activeLeaseGeneration) return;
    id<ContextHostManagerExternalSceneDelegate> delegate = self.sceneDelegate;
    if (sceneStack.subviews.count == 0) {
        if ([delegate respondsToSelector:@selector(contextManager:scene:externalSceneStackDidChange:containsKeyboardLayer:hostGeneration:)]) {
            [delegate contextManager:self
                               scene:scene
         externalSceneStackDidChange:keyboardSceneStack
                 containsKeyboardLayer:hasKeyboardLayer
                     hostGeneration:generation];
        }
        return;
    }

    self.publishedGeneration = generation;
    BOOL runtimeAuthorityBecameActive = !self.runtimeHostedOrientationAuthorityActive;
    self.runtimeHostedOrientationAuthorityActive = YES;
    if (scene == self.ownedHostedScene &&
        [self.pendingRemnantReconnectBundleId isEqualToString:self.hostedBundleId]) {
        self.pendingRemnantReconnectBundleId = nil;
        self.remnantReconnectClaimBundleId = nil;
    }
    if ([delegate respondsToSelector:@selector(contextManager:scene:sceneStackDidChange:hostGeneration:)]) {
        [delegate contextManager:self scene:scene sceneStackDidChange:sceneStack hostGeneration:generation];
    }
    if (runtimeAuthorityBecameActive) {
        [self handleHostedClientSettingsUpdateForScene:scene];
    }
    if (self.hostedScene != scene || generation != self.activeLeaseGeneration ||
        sceneStack != self.publishedSceneStack) return;
    if ([delegate respondsToSelector:@selector(contextManager:scene:externalSceneStackDidChange:containsKeyboardLayer:hostGeneration:)]) {
        [delegate contextManager:self
                           scene:scene
     externalSceneStackDidChange:keyboardSceneStack
             containsKeyboardLayer:hasKeyboardLayer
                 hostGeneration:generation];
    }
    [self canonicalizeOwnedHostedSceneServerFrameIfNeededForScene:scene];
    [self canonicalizeSystemHostedSceneServerFrameIfNeededForScene:scene];
    [self ensureLeaseResourcesForScene:scene bundleId:self.hostedBundleId generation:generation];
}

- (void)publishObservedChangeForGeneration:(NSUInteger)generation layerEvent:(BOOL)layerEvent {
    if (self.publishedGeneration != generation) {
        [self publishUpdatedSceneStacksFromObservation:YES];
        return;
    }
    if (_observingPublication) {
        if (!layerEvent || self.ios26HostedContentAwaitingInvalidation || self.ios26HostedContentRecoveryPending) {
            [self publishUpdatedSceneStacksFromObservation:YES];
        } else if (!_layerRefreshPending) {
            _layerRefreshPending = YES;
            dispatch_async(dispatch_get_main_queue(), ^{
                if (self->_layerRefreshPending && generation == self.activeLeaseGeneration) {
                    self->_layerRefreshPending = NO;
                    [self publishObservedChangeForGeneration:generation layerEvent:YES];
                }
            });
        }
        return;
    }
    _layerRefreshPending = NO;
    _observingPublication = YES;
    @try {
        [self publishUpdatedSceneStacksFromObservation:YES];
    } @finally {
        if (generation == self.activeLeaseGeneration) {
            _observingPublication = NO;
        }
    }
}

- (void)observeValueForKeyPath:(NSString *)keyPath ofObject:(id)object change:(NSDictionary *)change context:(void *)__unused context{
    BOOL layerEvent = [keyPath isEqualToString:@"layers"] && object == self.hostedLayerManager;
    BOOL contentStateEvent = [keyPath isEqualToString:@"contentState"] && object == self.observedContentStateScene;
    if (!layerEvent && !contentStateEvent) {
        return;
    }
    BOOL isPrior = [change[NSKeyValueChangeNotificationIsPriorKey] boolValue];
    NSUInteger generation = self.activeLeaseGeneration;
    void (^publish)(void) = ^{
        if (!generation || generation != self.activeLeaseGeneration || !self.isForegroundLeaseActive ||
            (layerEvent && object != self.hostedLayerManager) ||
            (contentStateEvent && object != self.observedContentStateScene)) return;
        if (isPrior) {
            if (POSystemMajorVersion() >= 26 &&
                self.isForegroundLeaseActive && self.hostedScene &&
                !self.ios26HostedContentRecoveryPending &&
                self.ios26HostedContentAwaitingInvalidation) {
                [self notifyHostedContentUnavailable];
            }
            return;
        }
        [self publishObservedChangeForGeneration:generation layerEvent:layerEvent];
    };
    if (rl_on_tweak_thread()) {
        publish();
    } else {
        dispatch_async(dispatch_get_main_queue(), publish);
    }
}

- (int)pidForBundleId:(NSString *)bundleId{
    id app = applicationForID(bundleId);
    if (!app) {
        return 0;
    }
    int pid = 0;
    SEL pidSelector = NSSelectorFromString(@"pid");
    SEL processStateSelector = NSSelectorFromString(@"processState");
    @try {
        if ([app respondsToSelector:pidSelector]) {
            pid = ((int (*)(id, SEL))objc_msgSend)(app, pidSelector);
        }
        if (pid <= 0 && [app respondsToSelector:processStateSelector]) {
            id processState = ((id (*)(id, SEL))objc_msgSend)(app, processStateSelector);
            if ([processState respondsToSelector:pidSelector]) {
                pid = ((int (*)(id, SEL))objc_msgSend)(processState, pidSelector);
            }
        }
    } @catch (__unused NSException *exception) {
        pid = 0;
    }
    return pid;
}

- (void)acquireProcessAssertionForBundleId:(NSString *)bundleId{
    if (bundleId.length == 0) {
        return;
    }
    int pid = [self pidForBundleId:bundleId];
    if (pid <= 0) {
        return;
    }

    Class targetClass = NSClassFromString(@"RBSTarget");
    Class attrClass = NSClassFromString(@"RBSLegacyAttribute");
    Class assertionClass = NSClassFromString(@"RBSAssertion");
    if (!targetClass || !attrClass || !assertionClass) {
        return;
    }

    @try {
        id target = [targetClass targetWithPid:pid];
        NSUInteger flags = kPOBKSProcessAssertionPreventTaskSuspend |
            kPOBKSProcessAssertionPreventTaskThrottleDown |
            kPOBKSProcessAssertionWantsForegroundResourcePriority |
            kPOBKSProcessAssertionPreventThrottleDownUI;
        id attr = [attrClass attributeWithReason:kPOBKSProcessAssertionReasonBackgroundUI flags:flags];
        NSString *explanation = @"PullOverX live hosted app";
        id assertion = [[assertionClass alloc] initWithExplanation:explanation
                                                            target:target
                                                        attributes:attr ? @[attr] : @[]];
        NSError *error = nil;
        BOOL acquired = [assertion acquireWithError:&error];
        if (acquired) {
            [self releaseProcessAssertion];
            self.processAssertion = assertion;
        }
    } @catch (__unused NSException *exception) {
    }
}

- (void)releaseProcessAssertion{
    id assertion = self.processAssertion;
    self.processAssertion = nil;
    if (assertion && [assertion respondsToSelector:@selector(invalidate)]) {
        @try {
            [assertion invalidate];
        } @catch (__unused NSException *exception) {
        }
    }
}

static SBApplication *applicationForID(NSString *applicationID){
    id controller = [objc_getClass("SBApplicationController") sharedInstance];
    if ([controller respondsToSelector:@selector(applicationWithBundleIdentifier:)]) {
        return [controller applicationWithBundleIdentifier:applicationID];
    }
    if ([controller respondsToSelector:@selector(applicationWithDisplayIdentifier:)]) {
        return [controller applicationWithDisplayIdentifier:applicationID];
    }
    return nil;
}

@end
