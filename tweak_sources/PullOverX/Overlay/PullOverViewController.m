//
//  PullOverViewController.m
//  PullOverX
//
//  Created by Will Smillie on 4/8/19.
//

#import "PullOverViewController.h"
#import "Prefs.h"
#import "SceneHosting/POHostSessionController.h"
#import "QuickSwitch/POQuickSwitchDragCoordinator.h"
#import "Shared/POWindowGeometry.h"
#import "SceneHosting/POSplitSessionController.h"
#import "QuickSwitch/QuickSwitchHorizontalBarView.h"
#import "Shared/POLocalization.h"
#import <objc/message.h>
#include <stdlib.h>
#define HANDLE_EDGE_GAP 5
#define CONTENT_EDGE_GAP 5
#define PO_PORTRAIT_CORNER_RADIUS_SCALE 0.95
#define PO_NARROW_VIEWPORT_CORNER_RADIUS 39.0
#define PO_WIDE_VIEWPORT_MAX_CORNER_RADIUS 24.0
#define CONTENT_SHADOW_OPACITY 0.28
#define CONTENT_SHADOW_FADE_DISTANCE 12.0
#define CLOSED_CONTENT_OFFSET_EPSILON 0.5
#define PO_KEYBOARD_ZOOM_REQUESTED_SCALE 1.60
#define PO_KEYBOARD_ZOOM_MINIMUM_USEFUL_SCALE 1.12
#define PO_CARD_SCALE_EPSILON 0.001
#define PO_HANDLE_CARD_SCALE_ANIMATION_DURATION 0.25
#define PO_SCALED_PROGRAMMATIC_CLOSE_DURATION 0.28
#define PO_CLOSE_POST_COMMIT_CLEANUP_DELAY 0.035
#define PO_HANDLE_GUARD_MINIMUM_REVEAL_DURATION 2.0

static CGFloat POCardScaleToFit(CGSize canvas, CGFloat width, CGFloat height) {
    CGFloat widthScale = width / MAX(1, canvas.width);
    CGFloat heightScale = height / MAX(1, canvas.height);
    return MIN(1.0, MIN(widthScale, heightScale));
}

static CGFloat PODisplayCornerRadiusFallback(void){
    static CGFloat radius;
    if (radius > 0) {
        return radius;
    }
    UIScreen *screen = UIScreen.mainScreen;
    for (NSString *name in @[@"_displayCornerRadius", @"displayCornerRadius"]) {
        SEL selector = NSSelectorFromString(name);
        if (![screen respondsToSelector:selector]) {
            continue;
        }
        @try {
            CGFloat value = ((CGFloat (*)(id, SEL))objc_msgSend)(screen, selector);
            if (isfinite(value) && value > 0) {
                radius = value;
                return radius;
            }
        } @catch (__unused NSException *exception) {
        }
    }
    radius = 20.0;
    return radius;
}

typedef NS_OPTIONS(NSUInteger, POKeyboardZoomSuspensionReason) {
    POKeyboardZoomSuspensionNone     = 0,
    POKeyboardZoomSuspensionDragging = 1 << 0,
    POKeyboardZoomSuspensionRotation = 1 << 1,
    POKeyboardZoomSuspensionClosing  = 1 << 2,
};

typedef NS_ENUM(NSInteger, POKeyboardNotificationState) {
    POKeyboardNotificationStateUnknown = 0,
    POKeyboardNotificationStateHidden,
    POKeyboardNotificationStateVisible,
};

typedef NS_ENUM(NSUInteger, POCardScaleContext) {
    POCardScaleContextNone,
    POCardScaleContextLandscapeShellPortraitHosted,
};

typedef NS_ENUM(NSUInteger, POCardScaleTransitionSource) {
    POCardScaleTransitionSourceKeyboard,
    POCardScaleTransitionSourceHandle,
    POCardScaleTransitionSourceReconcile,
};

typedef NS_ENUM(NSUInteger, POPanelState) {
    POPanelStateClosed,
    POPanelStateOpening,
    POPanelStateInteractive,
    POPanelStateOpen,
    POPanelStateClosing,
};

typedef NS_ENUM(NSUInteger, POQuickSwitchLayoutMode) {
    POQuickSwitchLayoutModeVerticalSide,
    POQuickSwitchLayoutModeHorizontalBottom,
};

typedef NS_ENUM(NSUInteger, POInteractionMode) {
    POInteractionModeSplitPassthrough,
    POInteractionModeDrawerModal,
    POInteractionModeQuickSwitchModal,
};

typedef NS_ENUM(NSUInteger, POHandlePanIntent) {
    POHandlePanIntentNone,
    POHandlePanIntentRevealHandle,
    POHandlePanIntentNubHandle,
    POHandlePanIntentOpenPanel,
    POHandlePanIntentClosePanel,
    POHandlePanIntentVerticalCardMove,
};

@interface CALayer (POHitTesting)
@property (nonatomic) BOOL hitTestsAsOpaque;
@end

@interface SBSystemApertureController : NSObject
- (CGRect)defaultIslandFrameInCoordinateSpace:(id<UICoordinateSpace>)space;
@end

@interface UIWindowScene (POHandleGeometry)
@property (nonatomic, readonly) SBSystemApertureController *systemApertureController;
@end

@interface PullOverViewController ()<POHostSessionControllerDelegate, UIGestureRecognizerDelegate>{
    NSString *pinnedBundleId;
    UIView *contextView;
    UIView *externalSceneStack;
    
    UIView *panelBackdropView;
    UIView *quickSwitchBackdropView;
    UITapGestureRecognizer *panelBackdropTapGestureRecognizer;
    UIPanGestureRecognizer *panelBackdropPanGestureRecognizer;
    UIView *shadowView;
    UIView *keyboardZoomContainer;
    UIView *cantHostCanvas;
    UIImageView *cantHostIconView;
    UILabel *cantHostLabel;
    
    POHostSessionController *hostSession;
    POPanelState panelState;
    BOOL interactiveHostIntentIssued;
    BOOL interactiveHostResumeRequired;
    NSString *presentationBundleId;
    FBScene *presentationSceneIdentity;
    CGSize presentationCanvasSize;
    UIInterfaceOrientation presentationOrientation;
    CGSize presentationSourceCanvasSize;
    UIInterfaceOrientation presentationSourceOrientation;
    UIView *presentationSnapshotView;
    NSString *presentationSnapshotBundleId;
    FBScene *presentationSnapshotSceneIdentity;
    BOOL presentationSnapshotIsTargetPlaceholder;
    BOOL presentationSnapshotIncludesKeyboard;
    BOOL presentationSnapshotCapturedLeftHanded;
    BOOL rotationSnapshotActive;
    BOOL rotationSnapshotFallbackArmed;
    CGSize presentationSnapshotSize;
    UIInterfaceOrientation presentationSnapshotOrientation;
    UIInterfaceOrientation presentationSnapshotRenderSourceOrientation;
    NSMutableDictionary<NSString *, NSDictionary *> *presentationSnapshotCache;
    NSMutableArray<NSString *> *presentationSnapshotCacheOrder;
    CADisplayLink *presentationHandoffDisplayLink;
    NSUInteger presentationHandoffGeneration;
    NSUInteger presentationHandoffStableFrames;
    NSUInteger presentationHandoffToken;
    NSString *presentationHandoffBundleId;
    CGFloat handleIslandAdjustment;
    CGFloat chromeScale;
    CGFloat scale;
    CGFloat contentLayoutWidth;
    POWindowGeometry windowGeometry;
    BOOL pendingOpenState;
    CGFloat panelPanStartOffsetX;
    POHandlePanIntent handlePanIntent;
    BOOL handlePanStartedNubbed;
    CGFloat panelVerticalMoveStartAnchorY;
    BOOL scrollSnapAnimationInProgress;
    BOOL quickSwitchOpeningApp;
    QuickSwitchHorizontalBarView *quickSwitchHorizontalBarView;
    UIView *quickSwitchInteractionOverlayView;
    UIView<POQuickSwitchMenuPresenting> *presentedQuickSwitchMenu;
    POQuickSwitchDragCoordinator *quickSwitchDragCoordinator;
    NSUInteger quickSwitchPrewarmGeneration;
    NSString *quickSwitchPrewarmBundleId;
    NSUInteger deferredOpenGeneration;
    NSUInteger handleIconRefreshGeneration;
    BOOL showingCantHost;
    BOOL quickSwitchYieldActive;
    CGRect quickSwitchSavedContainerFrame;
    CGRect keyboardZoomBaseFrame;
    UIView *handleVisualHandoffSnapshotView;
    NSUInteger handleVisualHandoffGeneration;
    CGFloat portraitHostedLandscapeHandleAnchorY;
    POKeyboardNotificationState keyboardNotificationState;
    BOOL hostedKeyboardLayerPresent;
    BOOL keyboardHideAnimationInFlight;
    NSUInteger keyboardStateHostGeneration;
    BOOL keyboardZoomSupported;
    BOOL keyboardZoomApplied;
    POKeyboardZoomSuspensionReason keyboardZoomSuspensionReasons;
    NSUInteger keyboardZoomGeneration;
    BOOL keyboardZoomSuppressedForCurrentSession;
    CGFloat appliedCardScale;
    CGFloat closingFrozenCardScale;
    BOOL scaledProgrammaticCloseAnimating;
    BOOL scaledProgrammaticCloseNeedsLayout;
    NSTimeInterval lastKeyboardAnimationDuration;
    UIViewAnimationOptions lastKeyboardAnimationOptions;
    NSNumber *origOffset;
    CGSize lastLaidOutSize;
    CGFloat contentCornerRadius;
    CGFloat keyboardZoomCornerRadius;
    CGFloat panelTravel;
    CGFloat layoutScreenScale;
    UIEdgeInsets layoutInsets;
    CGRect bottomRailFrame;
    CGRect bottomHandleFrame;
    CGFloat bottomHandleClosedX;
    CGFloat bottomChromeHeight;
    CGFloat lastShadowProgress;
    BOOL layingOutPanel;
    NSUInteger scaledCloseGeneration;
    NSUInteger snapGeneration;
    NSUInteger autoNubGeneration;
    NSString *pendingHostActivationBundleId;
}

-(void)detachHostedPresentation;
-(void)closeAndReleaseForNativeTakeover:(BOOL)takeover;
-(UIInterfaceOrientation)cachedPresentationOrientationForBundleId:(NSString *)bundleId;
-(UIInterfaceOrientation)resolvedHostedOrientationForBundleId:(NSString *)bundleId
                                                     manager:(ContextHostManager *)manager;
-(void)prewarmRotationSnapshot;
-(void)retargetRotationSnapshotForOrientation:(UIInterfaceOrientation)orientation;
-(void)beginQuickSwitchSessionForMenu:(UIView<POQuickSwitchMenuPresenting> *)menu;
-(void)finishQuickSwitchSessionForMenu:(UIView<POQuickSwitchMenuPresenting> *)menu;
-(void)dismissPresentedQuickSwitchMenuImmediately;
-(void)hideQuickSwitchBackdropImmediately;
-(void)refreshHandleIconIfNeeded;
-(void)resetAutoNubTimerWithMinimumDelay:(NSTimeInterval)minimumDelay;
-(void)activatePendingHostActivationIfNeeded;

@end

@implementation PullOverViewController
@synthesize scrollView, handleScrollView;

- (void)viewDidLoad {
    [super viewDidLoad];
    if (hostSession) {
        [self forceCloseAndReleaseImmediately];
        for (NSString *name in @[UIKeyboardWillShowNotification, UIKeyboardWillHideNotification,
                                  UIKeyboardDidChangeFrameNotification, UIKeyboardWillChangeFrameNotification,
                                  UIKeyboardDidShowNotification, UIKeyboardDidHideNotification,
                                  UIApplicationDidReceiveMemoryWarningNotification]) {
            [NSNotificationCenter.defaultCenter removeObserver:self name:name object:nil];
        }
    }
    portraitHostedLandscapeHandleAnchorY = NAN;
    lastLaidOutSize = CGSizeZero;
    panelTravel = 0;
    lastShadowProgress = 0;
    keyboardZoomSupported = PODeviceIdiom() != UIUserInterfaceIdiomPad;

    panelBackdropView = [[UIView alloc] initWithFrame:self.view.bounds];
    panelBackdropView.backgroundColor = UIColor.blackColor;
    panelBackdropView.alpha = 0;
    panelBackdropView.userInteractionEnabled = YES;
    [self.view addSubview:panelBackdropView];

    panelBackdropTapGestureRecognizer = [[UITapGestureRecognizer alloc]
        initWithTarget:self action:@selector(panelBackdropDidTap:)];
    panelBackdropTapGestureRecognizer.delegate = self;
    [panelBackdropView addGestureRecognizer:panelBackdropTapGestureRecognizer];

    panelBackdropPanGestureRecognizer = [[UIPanGestureRecognizer alloc]
        initWithTarget:self action:@selector(panelBackdropDidPan:)];
    panelBackdropPanGestureRecognizer.delegate = self;
    [panelBackdropView addGestureRecognizer:panelBackdropPanGestureRecognizer];

    scrollView = [[UIScrollView alloc] initWithFrame:CGRectZero];
    [scrollView setDecelerationRate:UIScrollViewDecelerationRateFast];
    [scrollView setBackgroundColor:[UIColor clearColor]];
    [scrollView setShowsHorizontalScrollIndicator:NO];
    scrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    [scrollView setPagingEnabled:NO];
    scrollView.bounces = YES;
    scrollView.alwaysBounceHorizontal = YES;
    scrollView.scrollEnabled = NO;
    [scrollView setDelegate:self];
    [self.view addSubview:scrollView];
    
    handleScrollView = [[BaseScrollView alloc] initWithFrame:CGRectZero];
    [handleScrollView setShowsVerticalScrollIndicator:NO];
    [handleScrollView setBackgroundColor:[UIColor clearColor]];
    [handleScrollView setDecelerationRate:UIScrollViewDecelerationRateFast];
    [handleScrollView setClipsToBounds:NO];
    handleScrollView.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    [handleScrollView setDelegate:self];
    [scrollView addSubview:handleScrollView];

    
    self.handle = [[POHandle alloc] initWithController:self];
    [self.handle setDelegate:self];
    [handleScrollView addSubview:self.handle];
    
    self.quickSwitchTableView = [[QuickSwitchTableView alloc] init];
    self.quickSwitchTableView.selectionDelegate = self;
    [handleScrollView addSubview:self.quickSwitchTableView];

    quickSwitchInteractionOverlayView = [[UIView alloc] initWithFrame:self.view.bounds];
    quickSwitchInteractionOverlayView.backgroundColor = [UIColor clearColor];
    quickSwitchInteractionOverlayView.clipsToBounds = NO;
    quickSwitchInteractionOverlayView.userInteractionEnabled = NO;
    quickSwitchInteractionOverlayView.hidden = YES;
    [self.view addSubview:quickSwitchInteractionOverlayView];

    quickSwitchDragCoordinator = [[POQuickSwitchDragCoordinator alloc]
        initWithOverlayView:quickSwitchInteractionOverlayView];

    quickSwitchHorizontalBarView = [[QuickSwitchHorizontalBarView alloc] init];
    quickSwitchHorizontalBarView.selectionDelegate = self;
    [quickSwitchInteractionOverlayView addSubview:quickSwitchHorizontalBarView];

    self.contentView = [[UIView alloc] initWithFrame:CGRectZero];
    self.contentView.backgroundColor = [UIColor secondarySystemBackgroundColor];
    contentCornerRadius = PODisplayCornerRadiusFallback();
    self.contentView.layer.cornerRadius = contentCornerRadius;
    self.contentView.layer.cornerCurve = kCACornerCurveContinuous;
    self.contentView.clipsToBounds = YES;

    keyboardZoomContainer = [[UIView alloc] initWithFrame:CGRectZero];
    keyboardZoomContainer.backgroundColor = [UIColor clearColor];
    keyboardZoomContainer.clipsToBounds = NO;
    keyboardZoomContainer.hidden = YES;
    [scrollView addSubview:keyboardZoomContainer];

    quickSwitchBackdropView = [[UIView alloc] initWithFrame:scrollView.bounds];
    quickSwitchBackdropView.backgroundColor = UIColor.blackColor;
    quickSwitchBackdropView.alpha = 0;
    quickSwitchBackdropView.userInteractionEnabled = YES;
    [scrollView addSubview:quickSwitchBackdropView];
    [scrollView bringSubviewToFront:handleScrollView];
    
    shadowView = [[UIView alloc] initWithFrame:keyboardZoomContainer.bounds];
    shadowView.backgroundColor = [UIColor clearColor];
    shadowView.layer.hitTestsAsOpaque = YES;
    shadowView.layer.shadowColor = [UIColor blackColor].CGColor;
    shadowView.layer.shadowOffset = CGSizeMake(0, 1);
    shadowView.layer.shadowRadius = 8;
    shadowView.layer.shadowOpacity = 0;
    [keyboardZoomContainer addSubview:shadowView];

    [keyboardZoomContainer addSubview:self.contentView];

    NSString *savedPinnedBundleId = rl_pref_string("PullOverX", "__lastPinnedBundleId");
    if ([POApplicationHelper isUserFacingApplicationBundleId:savedPinnedBundleId]) {
        pinnedBundleId = savedPinnedBundleId;
    } else {
        if (savedPinnedBundleId.length > 0) {
            prefs_store(@"PullOverX", @"__lastPinnedBundleId", nil);
        }
        pinnedBundleId = @"com.apple.MobileSMS";
    }
    panelState = POPanelStateClosed;
    interactiveHostIntentIssued = NO;
    interactiveHostResumeRequired = NO;
    hostSession = [[POHostSessionController alloc] initWithManager:[ContextHostManager sharedInstance]];
    hostSession.delegate = self;
    
    NSNotificationCenter *notificationCenter = NSNotificationCenter.defaultCenter;
    [notificationCenter addObserver:self selector:@selector(purgeCachedSnapshots:) name:UIApplicationDidReceiveMemoryWarningNotification object:nil];
    [notificationCenter addObserver:self selector:@selector(keyboardWillShow:) name:UIKeyboardWillShowNotification object:nil];
    [notificationCenter addObserver:self selector:@selector(keyboardWillHide:) name:UIKeyboardWillHideNotification object:nil];
    [notificationCenter addObserver:self selector:@selector(keyboardDidChangeFrame:) name:UIKeyboardDidChangeFrameNotification object:nil];
    if (keyboardZoomSupported) {
        [notificationCenter addObserver:self selector:@selector(keyboardWillChangeFrame:) name:UIKeyboardWillChangeFrameNotification object:nil];
        [notificationCenter addObserver:self selector:@selector(keyboardDidShow:) name:UIKeyboardDidShowNotification object:nil];
        [notificationCenter addObserver:self selector:@selector(keyboardDidHide:) name:UIKeyboardDidHideNotification object:nil];
        lastKeyboardAnimationDuration = 0.25;
        lastKeyboardAnimationOptions = UIViewAnimationOptionBeginFromCurrentState |
            UIViewAnimationOptionAllowUserInteraction |
            (UIViewAnimationOptionCurveEaseInOut << 16);
    }
    appliedCardScale = 1.0;
    closingFrozenCardScale = 1.0;
    scaledProgrammaticCloseAnimating = NO;
    scaledProgrammaticCloseNeedsLayout = NO;

    [self applyCurrentSettings];
}

-(void)applyCurrentSettings{
    if (!self.isViewLoaded) return;
    if (scaledProgrammaticCloseAnimating) {
        scaledProgrammaticCloseNeedsLayout = YES;
        return;
    }
    [self dismissPresentedQuickSwitchMenuImmediately];
    BOOL isLeftHanded = [[POApplicationHelper settings][@"leftHanded"] boolValue];
    CGAffineTransform contentTransform = isLeftHanded
        ? CGAffineTransformMakeScale(-1.0, 1.0)
        : CGAffineTransformIdentity;
    self.handle.imageView.transform = contentTransform;
    [self.quickSwitchTableView refreshLayoutDirection];
    [quickSwitchHorizontalBarView refreshLayoutDirection];

    if (![[POApplicationHelper settings][@"keyboardAvoiding"] boolValue] && origOffset) {
        [handleScrollView setContentOffset:CGPointMake(0, [self clampedHandleOffset:origOffset.floatValue]) animated:YES];
        origOffset = nil;
    }

    CGSize previousIconSize = self.handle.imageView.bounds.size;
    [self.handle refreshHandleSizeAnimated:NO];
    if (!CGSizeEqualToSize(previousIconSize, self.handle.imageView.bounds.size) || !self.handle.imageView.image) {
        [self refreshHandleIconIfNeeded];
    }
    [self applyLayoutPreservingHandlePosition:YES];

    [self resetAutoNubTimer];
}

-(void)purgeCachedSnapshots:(NSNotification *)notification{
    [presentationSnapshotCache removeAllObjects];
    [presentationSnapshotCacheOrder removeAllObjects];
    if (panelState == POPanelStateClosed || (presentationSnapshotView && presentationSnapshotView.hidden)) {
        [self clearPresentationSnapshot];
    }
    rl_purge_proxy_ring();
}

-(void)dealloc{
    [presentationHandoffDisplayLink invalidate];
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

-(void)refreshHandleIconIfNeeded{
    NSUInteger generation = ++handleIconRefreshGeneration;
    NSString *bundleId = [pinnedBundleId copy];
    if (bundleId.length == 0) {
        self.handle.imageView.image = nil;
        return;
    }

    CGFloat side = CGRectGetWidth(self.handle.imageView.bounds);
    UIImage *image = [POApplicationHelper imageForBundleId:bundleId pointSize:side];
    if (image) {
        self.handle.imageView.image = image;
        return;
    }

    for (NSNumber *delay in @[@0.15, @0.5, @1.5, @3.0]) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                      (int64_t)(delay.doubleValue * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (generation != self->handleIconRefreshGeneration ||
                ![self->pinnedBundleId isEqualToString:bundleId]) {
                return;
            }
            UIImage *retryImage = [POApplicationHelper imageForBundleId:bundleId pointSize:side];
            if (retryImage && generation == self->handleIconRefreshGeneration) {
                self->handleIconRefreshGeneration++;
                self.handle.imageView.image = retryImage;
            }
        });
    }
}

-(void)viewDidLayoutSubviews{
    [super viewDidLayoutSubviews];

    if (layingOutPanel) return;
    if (!CGSizeEqualToSize(lastLaidOutSize, self.view.bounds.size)) {
        [self applyLayoutPreservingHandlePosition:YES];
    }
    [self reconcilePresentedContainerGeometry];
}

-(void)viewSafeAreaInsetsDidChange{
    [super viewSafeAreaInsetsDidChange];
    if (layingOutPanel || !scrollView) return;
    CGSize size = self.view.bounds.size;
    if (CGSizeEqualToSize(size, lastLaidOutSize) &&
        UIEdgeInsetsEqualToEdgeInsets([self layoutSafeAreaInsetsForSize:size], layoutInsets)) return;
    [self applyLayoutPreservingHandlePosition:YES];
}

-(void)reconcilePresentedContainerGeometry{
    if (panelState != POPanelStateOpen || layingOutPanel || keyboardZoomContainer.hidden ||
        quickSwitchYieldActive || keyboardZoomApplied ||
        !CGAffineTransformEqualToTransform(keyboardZoomContainer.transform,
                                            CGAffineTransformIdentity) ||
        CGRectIsEmpty(keyboardZoomBaseFrame)) {
        return;
    }

    CGRect currentFrame = keyboardZoomContainer.frame;
    if (fabs(CGRectGetMinX(currentFrame) - CGRectGetMinX(keyboardZoomBaseFrame)) <= 0.25 &&
        fabs(CGRectGetMinY(currentFrame) - CGRectGetMinY(keyboardZoomBaseFrame)) <= 0.25 &&
        fabs(CGRectGetWidth(currentFrame) - CGRectGetWidth(keyboardZoomBaseFrame)) <= 0.25 &&
        fabs(CGRectGetHeight(currentFrame) - CGRectGetHeight(keyboardZoomBaseFrame)) <= 0.25) {
        return;
    }

    [keyboardZoomContainer.layer removeAllAnimations];
    keyboardZoomContainer.frame = keyboardZoomBaseFrame;
    self.contentView.frame = keyboardZoomContainer.bounds;
    [self layoutCardCornersAndShadowForScale:1.0 animated:NO];
    [self layoutContextView];
}

-(void)layoutCardCornersAndShadowForScale:(CGFloat)cardScale animated:(BOOL)animated{
    CGFloat radius = cardScale > 1.0 + PO_CARD_SCALE_EPSILON ? keyboardZoomCornerRadius : contentCornerRadius;
    CALayer *contentLayer = self.contentView.layer;
    if (!animated) [contentLayer removeAnimationForKey:@"cornerRadius"];
    contentLayer.cornerRadius = radius;
    CGFloat margin = CONTENT_EDGE_GAP / cardScale;
    shadowView.frame = CGRectInset(keyboardZoomContainer.bounds, -margin, -margin);
    CGRect card = CGRectInset(shadowView.bounds, margin, margin);
    shadowView.layer.shadowPath = [UIBezierPath bezierPathWithRoundedRect:card
                                                              cornerRadius:radius].CGPath;
}

#pragma mark - Geometry

-(UIEdgeInsets)layoutSafeAreaInsetsForSize:(CGSize)size{
    UIView *root = self.view;
    UIWindow *window = root.window;
    UIWindowScene *scene = window.windowScene;
    BOOL landscape = size.width > size.height;
    UIInterfaceOrientation orientation = ContextHostManager.sharedInstance.presentationInterfaceOrientation;
    if (!POIsConcreteInterfaceOrientation(orientation) || UIInterfaceOrientationIsLandscape(orientation) != landscape) {
        orientation = landscape ? UIInterfaceOrientationLandscapeLeft : UIInterfaceOrientationPortrait;
    }
    UIEdgeInsets insets = UIEdgeInsetsZero;
    SEL selector = NSSelectorFromString(@"_safeAreaInsetsForInterfaceOrientation:");
    if ([scene respondsToSelector:selector]) {
        @try {
            UIEdgeInsets value = ((UIEdgeInsets (*)(id, SEL, NSInteger))objc_msgSend)(scene, selector, orientation);
            if (isfinite(value.top) && isfinite(value.left) && isfinite(value.bottom) &&
                isfinite(value.right) && value.top >= 0 && value.left >= 0 &&
                value.bottom >= 0 && value.right >= 0) insets = value;
        } @catch (__unused NSException *exception) {
        }
    }
    UIEdgeInsets visible = root.safeAreaInsets;
    UIEdgeInsets physical = window ? window.safeAreaInsets : UIEdgeInsetsZero;
    if (landscape && PODeviceIdiom() == UIUserInterfaceIdiomPhone) {
        CGSize windowSize = window.bounds.size;
        return POLandscapeInsets(insets, visible, physical, windowSize, PODisplayCornerRadiusFallback());
    }
    if (!UIEdgeInsetsEqualToEdgeInsets(insets, UIEdgeInsetsZero)) return insets;
    return UIEdgeInsetsMake(MAX(visible.top, physical.top), MAX(visible.left, physical.left),
                            MAX(visible.bottom, physical.bottom), MAX(visible.right, physical.right));
}

-(NSDirectionalEdgeInsets)cardInsetsForBottomHandle:(BOOL)bottomHandle{
    CGFloat left = layoutInsets.left;
    CGFloat right = layoutInsets.right;
    BOOL mirrored = [[POApplicationHelper settings][@"leftHanded"] boolValue];
    CGFloat leading = mirrored ? right : left;
    CGFloat trailing = mirrored ? left : right;
    if (!bottomHandle) leading += CGRectGetWidth(self.handle.bounds) + HANDLE_EDGE_GAP;
    return NSDirectionalEdgeInsetsMake(0, leading + CONTENT_EDGE_GAP, 0, trailing + CONTENT_EDGE_GAP);
}

-(BOOL)isPanelActive{
    return panelState != POPanelStateClosed;
}

-(NSString *)hammerItTargetBundleId{
    UIView *view = self.viewIfLoaded;
    UIWindow *window = view.window;
    NSString *bundleId = hostSession.activeBundleId;
    if (!window || window.hidden || window.alpha <= 0.01 || view.hidden || view.alpha <= 0.01 ||
        ![self isPanelActive] || hostSession.state != POHostSessionStateLive ||
        !contextView || contextView.hidden || contextView.alpha <= 0.01 ||
        contextView.superview != self.contentView || self.contentView.hidden ||
        bundleId.length == 0 || ![presentationBundleId isEqualToString:bundleId]) {
        return nil;
    }
    CGFloat maximumOffset = [self maximumContentOffsetX];
    if (maximumOffset <= 0 || scrollView.contentOffset.x / maximumOffset < 0.02) {
        return nil;
    }
    return [bundleId copy];
}

-(POInteractionMode)baseInteractionModeForHostedOrientation:(UIInterfaceOrientation)hostedOrientation{
    if (!POIsConcreteInterfaceOrientation(hostedOrientation)) {
        return POInteractionModeSplitPassthrough;
    }
    BOOL shellIsLandscape = lastLaidOutSize.width > lastLaidOutSize.height;
    BOOL hostedIsLandscape = UIInterfaceOrientationIsLandscape(hostedOrientation);
    return shellIsLandscape == hostedIsLandscape
        ? POInteractionModeDrawerModal
        : POInteractionModeSplitPassthrough;
}

-(POInteractionMode)currentInteractionMode{
    if (presentedQuickSwitchMenu) {
        return POInteractionModeQuickSwitchModal;
    }
    if (panelState == POPanelStateClosed) {
        return POInteractionModeSplitPassthrough;
    }
    return [self baseInteractionModeForHostedOrientation:[self resolvedCardLayoutOrientation]];
}

-(UIInterfaceOrientation)preferredCardLayoutOrientation{
    return [[ContextHostManager sharedInstance] preferredHostedInterfaceOrientationForBundleId:pinnedBundleId];
}

-(UIInterfaceOrientation)resolvedCardLayoutOrientation{
    return POIsConcreteInterfaceOrientation(windowGeometry.cardOrientation)
        ? windowGeometry.cardOrientation
        : [self preferredCardLayoutOrientation];
}

-(void)updateInteractionBackdropsAnimated:(BOOL)animated{
    if (!panelBackdropView || !quickSwitchBackdropView || !scrollView) {
        return;
    }


    POInteractionMode mode = [self currentInteractionMode];
    CGFloat panelTargetAlpha = scaledProgrammaticCloseAnimating
        ? 0
        : (mode == POInteractionModeDrawerModal ? 0.5 * [self horizontalOpenProgress] : 0);
    CGFloat quickSwitchTargetAlpha = scaledProgrammaticCloseAnimating
        ? 0
        : (mode == POInteractionModeQuickSwitchModal ? 0.5 : 0);

    if (mode == POInteractionModeQuickSwitchModal) {
        quickSwitchBackdropView.frame = scrollView.bounds;
        [scrollView bringSubviewToFront:quickSwitchBackdropView];
        [scrollView bringSubviewToFront:handleScrollView];
    }

    void (^changes)(void) = ^{
        self->panelBackdropView.alpha = panelTargetAlpha;
        self->quickSwitchBackdropView.alpha = quickSwitchTargetAlpha;
    };
    if (animated) {
        [UIView animateWithDuration:0.20
                              delay:0
                            options:(UIViewAnimationOptionCurveEaseOut |
                                     UIViewAnimationOptionBeginFromCurrentState |
                                     UIViewAnimationOptionAllowUserInteraction)
                         animations:changes
                         completion:nil];
    } else {
        [panelBackdropView.layer removeAllAnimations];
        [quickSwitchBackdropView.layer removeAllAnimations];
        [UIView performWithoutAnimation:changes];
    }
}

-(void)panelBackdropDidTap:(UITapGestureRecognizer *)recognizer{
    if (recognizer.state != UIGestureRecognizerStateEnded ||
        [self currentInteractionMode] != POInteractionModeDrawerModal ||
        panelState != POPanelStateOpen || [self isPanelTransitioning]) {
        return;
    }
    [self close];
}

-(void)panelBackdropDidPan:(UIPanGestureRecognizer *)recognizer{
    if ([self currentInteractionMode] != POInteractionModeDrawerModal &&
        recognizer.state == UIGestureRecognizerStateBegan) {
        return;
    }
    [self handle:self.handle didPanPanel:recognizer];
}

-(BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer{
    if (gestureRecognizer == panelBackdropTapGestureRecognizer) {
        return [self currentInteractionMode] == POInteractionModeDrawerModal &&
            panelState == POPanelStateOpen && ![self isPanelTransitioning];
    }
    if (gestureRecognizer == panelBackdropPanGestureRecognizer) {
        if ([self currentInteractionMode] != POInteractionModeDrawerModal ||
            panelState != POPanelStateOpen || [self isPanelTransitioning]) {
            return NO;
        }
        CGPoint velocity = [(UIPanGestureRecognizer *)gestureRecognizer velocityInView:self.view];
        return fabs(velocity.x) > fabs(velocity.y) && fabs(velocity.x) > 20.0;
    }
    return YES;
}

-(BOOL)acceptsWindowPoint:(CGPoint)point{
    if (panelState != POPanelStateClosed || presentedQuickSwitchMenu) return YES;
    return [self.handle containsClosedWindowPoint:point inWindow:self.viewIfLoaded.window];
}

-(UIView *)interactiveViewForWindowPoint:(CGPoint)point event:(UIEvent *)event{
    UIView *root = self.viewIfLoaded;
    if (!root || root.hidden || root.alpha <= 0.01) return nil;

    UIWindow *window = root.window;
    if (!window) return nil;
    POHandle *handle = self.handle;
    if (panelState == POPanelStateClosed && !presentedQuickSwitchMenu) {
        return [handle containsClosedWindowPoint:point inWindow:window] ? handle : nil;
    }
    BOOL hitsHandle = NO;
    if (!handle.hidden && handle.alpha > 0.01) {
        CGPoint local = [handle convertPoint:point fromView:window];
        CGRect bounds = handle.bounds;
        if (CGRectContainsPoint(bounds, local)) return handle;
        hitsHandle = [handle containsTouchPoint:local bounds:bounds];
    }
    CGPoint pointInView = [root convertPoint:point fromView:window];
    if (panelState != POPanelStateClosed && !keyboardZoomContainer.hidden) {
        CGPoint cardPoint = [keyboardZoomContainer convertPoint:pointInView fromView:root];
        CGRect card = keyboardZoomContainer.bounds;
        if (CGRectContainsPoint(card, cardPoint)) {
            if (!hitsHandle && panelState == POPanelStateOpen && !presentedQuickSwitchMenu &&
                !quickSwitchYieldActive && !keyboardZoomApplied && !keyboardZoomSuspensionReasons &&
                !handleVisualHandoffSnapshotView && !scrollSnapAnimationInProgress &&
                CGRectContainsPoint((CGRect){CGPointZero, lastLaidOutSize}, pointInView)) {
                UIView *contentHit = [keyboardZoomContainer hitTest:cardPoint withEvent:event];
                if (contentHit) return contentHit;
            }
        } else if (POConsumesCardMargin(card, shadowView.frame, cardPoint)) {
            return root;
        }
    }
    if (hitsHandle) return handle;

    UIView *candidate = [root hitTest:pointInView withEvent:event];
    if (candidate && candidate != root && candidate != scrollView &&
        candidate != quickSwitchInteractionOverlayView && candidate != panelBackdropView &&
        candidate != quickSwitchBackdropView &&
        ([candidate isDescendantOfView:keyboardZoomContainer] ||
         [candidate isDescendantOfView:self.quickSwitchTableView] ||
         [candidate isDescendantOfView:quickSwitchHorizontalBarView])) {
        return candidate;
    }

    switch ([self currentInteractionMode]) {
        case POInteractionModeQuickSwitchModal:
            return quickSwitchBackdropView;
        case POInteractionModeDrawerModal:
            return panelBackdropView;
        case POInteractionModeSplitPassthrough:
        default:
            return nil;
    }
}

-(BOOL)shouldUsePortraitHostedLandscapeOptimizationForOrientation:(UIInterfaceOrientation)orientation{
    BOOL shellIsPortrait = lastLaidOutSize.height > lastLaidOutSize.width;
    return shellIsPortrait && UIInterfaceOrientationIsLandscape(orientation);
}

-(BOOL)isPortraitHostedLandscapeOptimizationActiveForOrientation:(UIInterfaceOrientation)orientation{
    return panelState != POPanelStateClosed &&
        [self shouldUsePortraitHostedLandscapeOptimizationForOrientation:orientation];
}

-(POQuickSwitchLayoutMode)currentQuickSwitchLayoutMode{
    UIInterfaceOrientation orientation = [self resolvedCardLayoutOrientation];
    return [self isPortraitHostedLandscapeOptimizationActiveForOrientation:orientation]
        ? POQuickSwitchLayoutModeHorizontalBottom
        : POQuickSwitchLayoutModeVerticalSide;
}

-(BOOL)isHorizontalQuickSwitchLayoutMode{
    return [self currentQuickSwitchLayoutMode] == POQuickSwitchLayoutModeHorizontalBottom;
}

-(UIView<POQuickSwitchMenuPresenting> *)quickSwitchMenuForLayoutMode:(POQuickSwitchLayoutMode)mode{
    return mode == POQuickSwitchLayoutModeHorizontalBottom
        ? (UIView<POQuickSwitchMenuPresenting> *)quickSwitchHorizontalBarView
        : (UIView<POQuickSwitchMenuPresenting> *)self.quickSwitchTableView;
}

-(BOOL)isHorizontalQuickSwitchMenu:(UIView<POQuickSwitchMenuPresenting> *)menu{
    return menu == (UIView<POQuickSwitchMenuPresenting> *)quickSwitchHorizontalBarView;
}

-(BOOL)isPanelFullyOpen{
    return panelState == POPanelStateOpen &&
        !scrollSnapAnimationInProgress && !scrollView.dragging && !scrollView.decelerating &&
        fabs(scrollView.contentOffset.x - [self maximumContentOffsetX]) <= CLOSED_CONTENT_OFFSET_EPSILON;
}

-(BOOL)isPanelTransitioning{
    return panelState == POPanelStateOpening || panelState == POPanelStateClosing ||
        panelState == POPanelStateInteractive || scrollSnapAnimationInProgress;
}

-(BOOL)isHandleVisiblyNubbed{
    return self.handle.layoutMode == POHandleLayoutModeVerticalRail && self.handle.isNubbed;
}

-(BOOL)isHandleActivationGuardActive{
    return panelState == POPanelStateClosed && [self isHandleVisiblyNubbed] &&
        [[POApplicationHelper settings][@"handleActivationGuard"] boolValue];
}

-(POHandlePanIntent)horizontalHandlePanIntentForVelocityX:(CGFloat)velocityX{
    if (panelState == POPanelStateClosed) {
        if (velocityX < 0) {
            return [self isHandleActivationGuardActive]
                ? POHandlePanIntentRevealHandle
                : POHandlePanIntentOpenPanel;
        }
        if (velocityX > 0 && self.handle.layoutMode == POHandleLayoutModeVerticalRail &&
            !self.handle.isNubbed) {
            return POHandlePanIntentNubHandle;
        }
        return POHandlePanIntentNone;
    }
    if (panelState == POPanelStateOpen && velocityX > 0) {
        return POHandlePanIntentClosePanel;
    }
    return POHandlePanIntentNone;
}

-(void)cancelPresentationHandoff{
    presentationHandoffToken++;
    [presentationHandoffDisplayLink invalidate];
    presentationHandoffDisplayLink = nil;
    presentationHandoffGeneration = 0;
    presentationHandoffStableFrames = 0;
    presentationHandoffBundleId = nil;
}

-(void)clearPresentationSnapshot{
    [self cancelPresentationHandoff];
    [presentationSnapshotView removeFromSuperview];
    presentationSnapshotView = nil;
    presentationSnapshotBundleId = nil;
    presentationSnapshotSceneIdentity = nil;
    presentationSnapshotIsTargetPlaceholder = NO;
    presentationSnapshotIncludesKeyboard = NO;
    presentationSnapshotCapturedLeftHanded = NO;
    rotationSnapshotActive = NO;
    rotationSnapshotFallbackArmed = NO;
    presentationSnapshotSize = CGSizeZero;
    presentationSnapshotOrientation = UIInterfaceOrientationUnknown;
    presentationSnapshotRenderSourceOrientation = UIInterfaceOrientationUnknown;
}

-(void)showRotationSnapshotFallback{
    if (!rotationSnapshotFallbackArmed ||
        !presentationSnapshotView || presentationSnapshotIsTargetPlaceholder) {
        return;
    }
    [presentationSnapshotView.layer removeAllAnimations];
    presentationSnapshotView.alpha = 1;
    presentationSnapshotView.hidden = NO;
    rotationSnapshotActive = YES;
    UIInterfaceOrientation targetOrientation =
        [self contextManagerPreferredHostedInterfaceOrientation:nil];
    [self retargetRotationSnapshotForOrientation:targetOrientation];
    [presentationSnapshotView layoutIfNeeded];
    [presentationSnapshotView.layer setNeedsDisplay];
    [presentationSnapshotView.layer displayIfNeeded];
    UIView *sourceView = presentationSnapshotView.subviews.firstObject;
    [sourceView layoutIfNeeded];
    [sourceView.layer setNeedsDisplay];
    [sourceView.layer displayIfNeeded];
    [self.contentView bringSubviewToFront:presentationSnapshotView];
}

-(void)prewarmRotationSnapshot{
    if (POSystemMajorVersion() < 26 ||
        !presentationSnapshotView || presentationSnapshotIsTargetPlaceholder ||
        rotationSnapshotActive) {
        return;
    }
    presentationSnapshotView.hidden = NO;
    presentationSnapshotView.alpha = 1.0;
    [self layoutPresentationSnapshotView];
    [presentationSnapshotView layoutIfNeeded];
    [presentationSnapshotView.layer setNeedsDisplay];
    [presentationSnapshotView.layer displayIfNeeded];
    UIView *sourceView = presentationSnapshotView.subviews.firstObject;
    [sourceView layoutIfNeeded];
    [sourceView.layer setNeedsDisplay];
    [sourceView.layer displayIfNeeded];
    [self.contentView bringSubviewToFront:presentationSnapshotView];
}

-(void)schedulePresentationSnapshotRetirementForBundleId:(NSString *)bundleId
                                               generation:(NSUInteger)generation{
    if (!bundleId.length || generation != hostSession.currentGeneration || !generation ||
        panelState != POPanelStateOpen || hostSession.state != POHostSessionStateLive ||
        (keyboardZoomSuspensionReasons & POKeyboardZoomSuspensionRotation) ||
        ![hostSession.requestedBundleId isEqualToString:bundleId] ||
        !presentationSnapshotView || presentationSnapshotView.hidden || !contextView || contextView.hidden) return;
    if (presentationHandoffGeneration == generation && [presentationHandoffBundleId isEqualToString:bundleId]) {
        if (presentationHandoffDisplayLink) return;
        if (![ContextHostManager.sharedInstance isHostedPresentationContentStableForBundleId:bundleId
                                                                           minimumDuration:0]) return;
    }
    [self cancelPresentationHandoff];
    presentationHandoffGeneration = generation;
    presentationHandoffBundleId = [bundleId copy];
    [self startHandoffDisplayLink];
    NSUInteger token = presentationHandoffToken;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 400 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        [self checkHandoffForToken:token attempt:0];
    });
}

-(void)startHandoffDisplayLink{
    presentationHandoffStableFrames = 0;
    presentationHandoffDisplayLink = [CADisplayLink displayLinkWithTarget:self
                                                               selector:@selector(handlePresentationHandoffDisplayLink:)];
    [presentationHandoffDisplayLink addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}

-(BOOL)handoffIsCurrent{
    return presentationHandoffGeneration && presentationHandoffGeneration == hostSession.currentGeneration &&
        [presentationHandoffBundleId isEqualToString:hostSession.requestedBundleId] &&
        panelState == POPanelStateOpen && !scrollSnapAnimationInProgress &&
        hostSession.state == POHostSessionStateLive && presentationSnapshotView && contextView &&
        !presentationSnapshotView.hidden && !contextView.hidden && contextView.superview == self.contentView;
}

-(BOOL)handoffContentIsStable{
    if (!rotationSnapshotActive && !rotationSnapshotFallbackArmed) return YES;
    return [ContextHostManager.sharedInstance isHostedPresentationContentStableForBundleId:presentationHandoffBundleId
                                                                           minimumDuration:0.15];
}

-(void)checkHandoffForToken:(NSUInteger)token attempt:(NSUInteger)attempt{
    if (token != presentationHandoffToken) return;
    if (![self handoffIsCurrent]) {
        [self cancelPresentationHandoff];
        return;
    }
    if (presentationHandoffDisplayLink && [self handoffContentIsStable]) {
        [self clearPresentationSnapshot];
        return;
    }
    if (!presentationHandoffDisplayLink &&
        [ContextHostManager.sharedInstance isHostedPresentationContentStableForBundleId:presentationHandoffBundleId
                                                                       minimumDuration:0]) {
        [self startHandoffDisplayLink];
    } else {
        [presentationHandoffDisplayLink invalidate];
        presentationHandoffDisplayLink = nil;
    }

    presentationHandoffStableFrames = 0;
    // 长时间未就绪时保留快照，交由场景通知重新启动交接。
    static const NSTimeInterval delays[] = {0.2, 0.2, 0.2, 0.2, 0.2, 0.2, 0.2, 0.2, 0.2, 0.2, 0.5, 1, 2, 4, 8, 8};
    if (!presentationHandoffDisplayLink && attempt >= sizeof(delays) / sizeof(delays[0])) {
        [self cancelPresentationHandoff];
        return;
    }
    NSTimeInterval delay = presentationHandoffDisplayLink ? 0.4 : delays[attempt];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self checkHandoffForToken:token attempt:attempt + 1];
    });
}

-(void)handlePresentationHandoffDisplayLink:(CADisplayLink *)displayLink{
    if (displayLink != presentationHandoffDisplayLink) return;
    if (![self handoffIsCurrent]) {
        [self cancelPresentationHandoff];
        return;
    }
    if (![self handoffContentIsStable]) {
        presentationHandoffStableFrames = 0;
        return;
    }
    if (++presentationHandoffStableFrames < 3) return;

    if (rotationSnapshotActive) {
        UIView *snapshot = presentationSnapshotView;
        NSUInteger generation = presentationHandoffGeneration;
        NSString *bundleId = [presentationHandoffBundleId copy];
        rotationSnapshotActive = NO;
        [self cancelPresentationHandoff];
        [UIView performWithoutAnimation:^{
            snapshot.alpha = 0;
            snapshot.hidden = YES;
        }];
        if (snapshot == self->presentationSnapshotView &&
            generation == self->hostSession.currentGeneration &&
            [bundleId isEqualToString:self->hostSession.requestedBundleId]) {
            [self clearPresentationSnapshot];
        }
        return;
    }

    [self clearPresentationSnapshot];
}

-(void)layoutPresentationSnapshotView{
    if (!presentationSnapshotView) {
        return;
    }

    BOOL currentLeftHanded = [[POApplicationHelper settings][@"leftHanded"] boolValue];
    BOOL shouldMirrorLocally = presentationSnapshotIsTargetPlaceholder
        ? currentLeftHanded
        : (presentationSnapshotCapturedLeftHanded != currentLeftHanded);
    [UIView performWithoutAnimation:^{
        presentationSnapshotView.transform = CGAffineTransformIdentity;
        presentationSnapshotView.bounds = (CGRect){CGPointZero, self.contentView.bounds.size};
        presentationSnapshotView.center = CGPointMake(CGRectGetMidX(self.contentView.bounds),
                                                       CGRectGetMidY(self.contentView.bounds));
        presentationSnapshotView.transform = shouldMirrorLocally
            ? CGAffineTransformMakeScale(-1.0, 1.0)
            : CGAffineTransformIdentity;

        if (POSystemMajorVersion() >= 26 &&
            !presentationSnapshotIsTargetPlaceholder) {
            UIView *sourceView = presentationSnapshotView.subviews.firstObject;
            if ([sourceView isKindOfClass:[UIImageView class]]) {
                UIInterfaceOrientation sourceOrientation = presentationSnapshotRenderSourceOrientation;
                UIInterfaceOrientation targetOrientation = [self presentationOrientationInCard:presentationSnapshotOrientation];
                if (!POIsConcreteInterfaceOrientation(sourceOrientation)) {
                    sourceOrientation = targetOrientation;
                }
                if (!POIsConcreteInterfaceOrientation(targetOrientation)) {
                    targetOrientation = windowGeometry.cardOrientation;
                }
                CGSize sourceCanvas = sourceView.bounds.size;
                POSurfacePlacement placement = POPlaceSurface(self.contentView.bounds, sourceCanvas, sourceOrientation,
                    targetOrientation, windowGeometry.portraitViewport, [ContextHostManager sharedInstance].portraitViewportInsets,
                    presentationSnapshotCapturedLeftHanded);
                sourceView.center = placement.center;
                sourceView.transform = placement.transform;
            }
        }
    }];
}

-(void)cachePresentationSnapshotView:(UIView *)snapshotView
                            bundleId:(NSString *)bundleId
                               scene:(FBScene *)scene
                                size:(CGSize)size
                         orientation:(UIInterfaceOrientation)orientation
                  capturedLeftHanded:(BOOL)capturedLeftHanded{
    if (presentationSnapshotIncludesKeyboard || !snapshotView || bundleId.length == 0) {
        return;
    }
    if (!presentationSnapshotCache) {
        presentationSnapshotCache = [NSMutableDictionary dictionary];
        presentationSnapshotCacheOrder = [NSMutableArray array];
    }
    int processPID = [[ContextHostManager sharedInstance] processIdentifierForBundleId:bundleId];
    presentationSnapshotCache[bundleId] = @{
        @"view": snapshotView,
        @"scene": scene ?: (id)NSNull.null,
        @"pid": @(processPID),
        @"size": [NSValue valueWithCGSize:size],
        @"orientation": @(orientation),
        @"sourceOrientation": @(presentationSnapshotRenderSourceOrientation),
        @"leftHanded": @(capturedLeftHanded)
    };
    [presentationSnapshotCacheOrder removeObject:bundleId];
    [presentationSnapshotCacheOrder addObject:bundleId];
    while (presentationSnapshotCacheOrder.count > 2) {
        NSString *oldestBundleId = presentationSnapshotCacheOrder.firstObject;
        [presentationSnapshotCacheOrder removeObjectAtIndex:0];
        [presentationSnapshotCache removeObjectForKey:oldestBundleId];
    }
}

-(UIInterfaceOrientation)cachedPresentationOrientationForBundleId:(NSString *)bundleId{
    if (bundleId.length == 0) {
        return UIInterfaceOrientationUnknown;
    }
    NSDictionary *entry = presentationSnapshotCache[bundleId];
    if (!entry) {
        return UIInterfaceOrientationUnknown;
    }

    ContextHostManager *manager = [ContextHostManager sharedInstance];
    int currentPID = [manager processIdentifierForBundleId:bundleId];
    int cachedPID = [entry[@"pid"] intValue];
    FBScene *cachedScene = entry[@"scene"] == NSNull.null ? nil : entry[@"scene"];
    FBScene *currentScene = currentPID > 0 ? [manager probeSceneForBundleId:bundleId] : nil;
    if (currentPID <= 0 || cachedPID <= 0 || currentPID != cachedPID ||
        !currentScene || (cachedScene && currentScene != cachedScene)) {
        [presentationSnapshotCache removeObjectForKey:bundleId];
        [presentationSnapshotCacheOrder removeObject:bundleId];
        return UIInterfaceOrientationUnknown;
    }

    UIInterfaceOrientation orientation = [entry[@"orientation"] integerValue];
    return POIsConcreteInterfaceOrientation(orientation)
        ? orientation
        : UIInterfaceOrientationUnknown;
}

-(UIInterfaceOrientation)resolvedHostedOrientationForBundleId:(NSString *)bundleId
                                                     manager:(ContextHostManager *)manager{
    ContextHostManager *hostManager = manager ?: [ContextHostManager sharedInstance];
    UIInterfaceOrientation liveOrientation = hostManager.hostedInterfaceOrientation;
    if (hostManager.isForegroundLeaseActive &&
        [hostManager.activeHostedBundleId isEqualToString:bundleId] &&
        POIsConcreteInterfaceOrientation(liveOrientation)) {
        return liveOrientation;
    }
    if (!hostManager.isForegroundLeaseActive && presentationSnapshotView &&
        !presentationSnapshotIsTargetPlaceholder && [presentationSnapshotBundleId isEqualToString:bundleId]) {
        NSDictionary *entry = presentationSnapshotCache[bundleId];
        int pid = [entry[@"pid"] intValue];
        if (pid > 0 && entry[@"view"] == presentationSnapshotView &&
            POIsConcreteInterfaceOrientation(presentationSnapshotOrientation) &&
            [hostManager processIdentifierForBundleId:bundleId] == pid) return presentationSnapshotOrientation;
    }
    return [hostManager preferredHostedInterfaceOrientationForBundleId:bundleId];
}

-(NSDictionary *)validCachedPresentationSnapshotForBundleId:(NSString *)bundleId{
    NSString *frontId = [POApplicationHelper frontMostBundleId];
    if (frontId.length > 0 && [frontId isEqualToString:bundleId]) {
        return nil;
    }
    UIInterfaceOrientation cachedOrientation = [self cachedPresentationOrientationForBundleId:bundleId];
    NSDictionary *entry = presentationSnapshotCache[bundleId];
    if (!entry || !POIsConcreteInterfaceOrientation(cachedOrientation)) {
        return nil;
    }
    CGSize cachedSize = [entry[@"size"] CGSizeValue];
    CGSize expectedSize = self.contentView.bounds.size;
    UIInterfaceOrientation expectedOrientation =
        [self resolvedHostedOrientationForBundleId:bundleId manager:nil];
    if (fabs(cachedSize.width - expectedSize.width) > CLOSED_CONTENT_OFFSET_EPSILON ||
        fabs(cachedSize.height - expectedSize.height) > CLOSED_CONTENT_OFFSET_EPSILON ||
        cachedOrientation != expectedOrientation) {
        return nil;
    }
    return entry;
}

-(BOOL)revealCachedPresentationSnapshotForBundleId:(NSString *)bundleId{
    NSDictionary *entry = [self validCachedPresentationSnapshotForBundleId:bundleId];
    UIView *snapshotView = entry[@"view"];
    if (!snapshotView) {
        return NO;
    }
    [self clearPresentationSnapshot];
    presentationSnapshotView = snapshotView;
    presentationSnapshotBundleId = [bundleId copy];
    presentationSnapshotSceneIdentity = entry[@"scene"] == NSNull.null ? nil : entry[@"scene"];
    presentationSnapshotIsTargetPlaceholder = NO;
    presentationSnapshotCapturedLeftHanded = [entry[@"leftHanded"] boolValue];
    presentationSnapshotSize = [entry[@"size"] CGSizeValue];
    presentationSnapshotOrientation = [entry[@"orientation"] integerValue];
    presentationSnapshotRenderSourceOrientation = [entry[@"sourceOrientation"] integerValue];
    [self layoutPresentationSnapshotView];
    presentationSnapshotView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    presentationSnapshotView.hidden = NO;
    presentationSnapshotView.userInteractionEnabled = NO;
    if (presentationSnapshotView.superview != self.contentView) {
        [self.contentView addSubview:presentationSnapshotView];
    }
    [self.contentView bringSubviewToFront:presentationSnapshotView];
    [presentationSnapshotCacheOrder removeObject:bundleId];
    [presentationSnapshotCacheOrder addObject:bundleId];
    return YES;
}

-(void)showTargetTransitionPresentationForBundleId:(NSString *)bundleId{
    if (bundleId.length == 0) {
        return;
    }
    [self clearPresentationSnapshot];

    CGRect contentBounds = self.contentView.bounds;
    UIView *placeholder = [[UIView alloc] initWithFrame:contentBounds];
    placeholder.backgroundColor = [UIColor systemGray6Color];
    placeholder.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    placeholder.userInteractionEnabled = NO;

    CGFloat iconSide = MIN(72.0, MIN(CGRectGetWidth(contentBounds), CGRectGetHeight(contentBounds)) * 0.24);
    UIImage *icon = [POApplicationHelper imageForBundleId:bundleId pointSize:iconSide];
    UIImageView *iconView = [[UIImageView alloc] initWithImage:icon];
    iconView.bounds = CGRectMake(0, 0, iconSide, iconSide);
    iconView.center = CGPointMake(CGRectGetMidX(contentBounds), CGRectGetMidY(contentBounds));
    iconView.contentMode = UIViewContentModeScaleAspectFit;
    iconView.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleRightMargin |
        UIViewAutoresizingFlexibleTopMargin | UIViewAutoresizingFlexibleBottomMargin;
    [placeholder addSubview:iconView];

    presentationSnapshotView = placeholder;
    presentationSnapshotBundleId = [bundleId copy];
    presentationSnapshotSceneIdentity = nil;
    presentationSnapshotIsTargetPlaceholder = YES;
    presentationSnapshotCapturedLeftHanded = [[POApplicationHelper settings][@"leftHanded"] boolValue];
    presentationSnapshotSize = contentBounds.size;
    presentationSnapshotOrientation =
        [self resolvedHostedOrientationForBundleId:bundleId manager:nil];
    presentationSnapshotRenderSourceOrientation = presentationSnapshotOrientation;
    [self.contentView addSubview:presentationSnapshotView];
    [self layoutPresentationSnapshotView];
    [self.contentView bringSubviewToFront:presentationSnapshotView];
}

// 收起后只保留静态快照，实时视图不跨会话复用。
-(void)detachHostedPresentation{
    if (contextView.superview) {
        [[ContextHostManager sharedInstance] invalidateIOS26PresentationContainersInSceneStack:contextView];
        [contextView removeFromSuperview];
    }
    contextView = nil;
    [externalSceneStack removeFromSuperview];
    externalSceneStack = nil;
    presentationBundleId = nil;
    presentationSceneIdentity = nil;
    presentationCanvasSize = CGSizeZero;
    presentationOrientation = UIInterfaceOrientationUnknown;
    presentationSourceCanvasSize = CGSizeZero;
    presentationSourceOrientation = UIInterfaceOrientationUnknown;
}

-(BOOL)hasCompatiblePresentationSnapshotForBundleId:(NSString *)bundleId{
    if (bundleId.length == 0 || !presentationSnapshotView || presentationSnapshotIsTargetPlaceholder ||
        ![presentationSnapshotBundleId isEqualToString:bundleId]) {
        return NO;
    }
    NSString *frontId = [POApplicationHelper frontMostBundleId];
    if (frontId.length > 0 && [frontId isEqualToString:bundleId]) {
        return NO;
    }
    ContextHostManager *manager = [ContextHostManager sharedInstance];
    if (![manager isProcessRunningForBundleId:bundleId]) {
        return NO;
    }
    FBScene *currentScene = [manager probeSceneForBundleId:bundleId];
    if (!currentScene || (presentationSnapshotSceneIdentity && currentScene != presentationSnapshotSceneIdentity)) {
        return NO;
    }
    CGSize expectedSize = self.contentView.bounds.size;
    UIInterfaceOrientation expectedOrientation = [self contextManagerPreferredHostedInterfaceOrientation:nil];
    return fabs(presentationSnapshotSize.width - expectedSize.width) <= CLOSED_CONTENT_OFFSET_EPSILON &&
        fabs(presentationSnapshotSize.height - expectedSize.height) <= CLOSED_CONTENT_OFFSET_EPSILON &&
        presentationSnapshotOrientation == expectedOrientation;
}

-(void)retargetRotationSnapshotForOrientation:(UIInterfaceOrientation)orientation{
    if (!presentationSnapshotView || presentationSnapshotIsTargetPlaceholder || presentationSnapshotIncludesKeyboard ||
        !POIsConcreteInterfaceOrientation(orientation) || !contextView) {
        return;
    }
    UIView *sourceView = presentationSnapshotView.subviews.firstObject;
    if (![sourceView isKindOfClass:[UIImageView class]]) {
        return;
    }

    if (!POIsConcreteInterfaceOrientation(presentationSnapshotRenderSourceOrientation)) {
        presentationSnapshotRenderSourceOrientation = presentationSnapshotOrientation;
    }
    presentationSnapshotOrientation = orientation;
    [self layoutPresentationSnapshotView];
    presentationSnapshotSize = self.contentView.bounds.size;
    [self cachePresentationSnapshotView:presentationSnapshotView
                               bundleId:presentationSnapshotBundleId
                                  scene:presentationSnapshotSceneIdentity
                                   size:presentationSnapshotSize
                            orientation:presentationSnapshotOrientation
                     capturedLeftHanded:presentationSnapshotCapturedLeftHanded];
    presentationSnapshotView.hidden = NO;
    [self.contentView bringSubviewToFront:presentationSnapshotView];
}

-(void)capturePresentationSnapshotForRotation:(BOOL)rotating{
    if (!contextView || contextView.hidden || showingCantHost || self.contentView.bounds.size.width <= 0 ||
        self.contentView.bounds.size.height <= 0 ||
        ![presentationBundleId isEqualToString:hostSession.activeBundleId]) {
        return;
    }

    UIInterfaceOrientation expectedOrientation = [self contextManagerPreferredHostedInterfaceOrientation:nil];
    CGSize expectedCanvasSize = [self canvasSizeForOrientation:expectedOrientation];
    BOOL presentationContractMatches = presentationOrientation == expectedOrientation &&
        fabs(presentationCanvasSize.width - expectedCanvasSize.width) <= CLOSED_CONTENT_OFFSET_EPSILON &&
        fabs(presentationCanvasSize.height - expectedCanvasSize.height) <= CLOSED_CONTENT_OFFSET_EPSILON;
    if (!presentationContractMatches) {
        return;
    }

    CGSize size = self.contentView.bounds.size;
    UIInterfaceOrientation sourceOrientation = UIInterfaceOrientationUnknown;
    BOOL includesKeyboard = rotating && hostedKeyboardLayerPresent &&
        externalSceneStack.superview == self.contentView &&
        POSystemMajorVersion() >= 27;
    UIView *snapshotView;
    if (includesKeyboard) {
        snapshotView = [self.contentView snapshotViewAfterScreenUpdates:NO];
        if (!snapshotView) return;
        snapshotView.userInteractionEnabled = NO;
    } else {
        UIImage *snapshotImage = [[ContextHostManager sharedInstance]
            captureSnapshotImageForActiveBundleId:presentationBundleId sourceOrientation:&sourceOrientation];
        if (!snapshotImage) {
            return;
        }
        snapshotView = [[UIView alloc] initWithFrame:self.contentView.bounds];
        snapshotView.backgroundColor = UIColor.clearColor;
        snapshotView.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        snapshotView.userInteractionEnabled = NO;
        UIImageView *sourceImageView = [[UIImageView alloc] initWithImage:snapshotImage];
        sourceImageView.contentMode = UIViewContentModeScaleToFill;
        sourceImageView.bounds = POSystemMajorVersion() >= 26
            ? (CGRect){CGPointZero, snapshotImage.size} : contextView.bounds;
        sourceImageView.center = contextView.center;
        sourceImageView.transform = contextView.transform;
        [snapshotView addSubview:sourceImageView];
    }

    [self clearPresentationSnapshot];
    presentationSnapshotView = snapshotView;
    presentationSnapshotView.hidden = YES;
    [self.contentView addSubview:presentationSnapshotView];
    presentationSnapshotBundleId = [presentationBundleId copy];
    presentationSnapshotSceneIdentity = presentationSceneIdentity;
    presentationSnapshotIsTargetPlaceholder = NO;
    presentationSnapshotCapturedLeftHanded = [[POApplicationHelper settings][@"leftHanded"] boolValue];
    presentationSnapshotSize = size;
    presentationSnapshotOrientation = presentationOrientation;
    presentationSnapshotRenderSourceOrientation = sourceOrientation;
    presentationSnapshotIncludesKeyboard = includesKeyboard;
    [self cachePresentationSnapshotView:snapshotView
                               bundleId:presentationSnapshotBundleId
                                  scene:presentationSnapshotSceneIdentity
                               size:presentationSnapshotSize
                            orientation:presentationSnapshotOrientation
                     capturedLeftHanded:presentationSnapshotCapturedLeftHanded];
}

-(BOOL)isPresentationCompatibleForBundleId:(NSString *)bundleId{
    if (bundleId.length == 0 || !contextView || ![presentationBundleId isEqualToString:bundleId]) {
        return NO;
    }
    if (![hostSession.activeBundleId isEqualToString:bundleId]) return NO;
    if (presentationSceneIdentity &&
        [presentationSceneIdentity respondsToSelector:@selector(isValid)] &&
        ![(id)presentationSceneIdentity isValid]) {
        return NO;
    }
    NSString *frontId = [POApplicationHelper frontMostBundleId];
    if (frontId.length > 0 && [frontId isEqualToString:bundleId]) {
        return NO;
    }
    UIInterfaceOrientation expectedOrientation = [self contextManagerPreferredHostedInterfaceOrientation:nil];
    CGSize expectedSize = [self canvasSizeForOrientation:expectedOrientation];
    return fabs(presentationCanvasSize.width - expectedSize.width) <= CLOSED_CONTENT_OFFSET_EPSILON &&
        fabs(presentationCanvasSize.height - expectedSize.height) <= CLOSED_CONTENT_OFFSET_EPSILON &&
        presentationOrientation == expectedOrientation;
}

-(BOOL)revealPresentationForBundleIdIfCompatible:(NSString *)bundleId{
    keyboardZoomContainer.hidden = NO;
    if (cantHostCanvas) {
        cantHostCanvas.hidden = YES;
    }
    BOOL compatible = [self isPresentationCompatibleForBundleId:bundleId];
    BOOL snapshotCompatible = [self hasCompatiblePresentationSnapshotForBundleId:bundleId];
    if (contextView) {
        contextView.hidden = !compatible;
        if (compatible) {
            [self.contentView bringSubviewToFront:contextView];
        }
    }
    if (presentationSnapshotView) {
        presentationSnapshotView.hidden = !snapshotCompatible;
        if (snapshotCompatible) {
            presentationSnapshotView.userInteractionEnabled = NO;
            [self layoutPresentationSnapshotView];
            [self.contentView bringSubviewToFront:presentationSnapshotView];
        }
    }
    return compatible || snapshotCompatible;
}

-(void)hidePresentationContainer{
    keyboardZoomContainer.hidden = YES;
    if (contextView) {
        contextView.hidden = NO;
    }
}

-(void)issueInteractiveHostIntentIfNeeded{
    if (interactiveHostIntentIssued || pinnedBundleId.length == 0) {
        return;
    }
    interactiveHostIntentIssued = YES;
    BOOL revealed = [self revealPresentationForBundleIdIfCompatible:pinnedBundleId];
    if (!revealed) {
        [self showTargetTransitionPresentationForBundleId:pinnedBundleId];
    }
    if (panelState == POPanelStateOpening || panelState == POPanelStateInteractive) {
        pendingHostActivationBundleId = [pinnedBundleId copy];
        return;
    }
    [hostSession activateBundleId:pinnedBundleId];
}

-(void)activatePendingHostActivationIfNeeded{
    NSString *bundleId = [pendingHostActivationBundleId copy];
    pendingHostActivationBundleId = nil;
    if (bundleId.length == 0 || panelState != POPanelStateOpen) {
        return;
    }
    [hostSession activateBundleId:bundleId];
}

-(void)beginSplitSessionIfNeeded{
    POSplitSessionController *splitSession = [POSplitSessionController sharedInstance];
    if (splitSession.isActive) {
        return;
    }
    id baseScene = nil;
    NSString *baseBundleId = [ContextHostManager foregroundBundleWithScene:&baseScene];
    if ([baseBundleId isEqualToString:pinnedBundleId]) return;
    if (!baseBundleId.length) baseBundleId = NSBundle.mainBundle.bundleIdentifier;
    [splitSession beginWithBaseBundleIdentifier:baseBundleId scene:baseScene];
}

-(POCardScaleContext)currentCardScaleContext{
    if (!keyboardZoomSupported) {
        return POCardScaleContextNone;
    }

    UIInterfaceOrientation hostedOrientation = [self contextManagerPreferredHostedInterfaceOrientation:nil];
    if (!POIsConcreteInterfaceOrientation(hostedOrientation)) {
        return POCardScaleContextNone;
    }
    BOOL shellIsLandscape = lastLaidOutSize.width > lastLaidOutSize.height;
    BOOL hostedIsLandscape = UIInterfaceOrientationIsLandscape(hostedOrientation);
    if (shellIsLandscape && !hostedIsLandscape) {
        return POCardScaleContextLandscapeShellPortraitHosted;
    }
    return POCardScaleContextNone;
}

-(CGFloat)effectiveLandscapePortraitKeyboardZoomScale{
    if (CGRectGetWidth(keyboardZoomBaseFrame) <= 0 || CGRectGetHeight(keyboardZoomBaseFrame) <= 0) {
        return 1.0;
    }
    CGRect baseFrameInView = [scrollView convertRect:keyboardZoomBaseFrame toView:self.view];
    CGFloat leadingLimit = [self cardInsetsForBottomHandle:NO].leading;
    CGFloat availableWidth = CGRectGetMaxX(baseFrameInView) - leadingLimit;
    CGFloat maxZoomByWidth = availableWidth / CGRectGetWidth(keyboardZoomBaseFrame);
    if (!isfinite(maxZoomByWidth)) {
        return 1.0;
    }
    CGFloat zoom = MIN((CGFloat)PO_KEYBOARD_ZOOM_REQUESTED_SCALE, maxZoomByWidth);
    return MAX(1.0, MIN(PO_KEYBOARD_ZOOM_REQUESTED_SCALE, zoom));
}

-(BOOL)canApplyCardScale{
    if (![self isPanelFullyOpen] || contextView == nil || contextView.hidden ||
        keyboardZoomContainer.hidden ||
        keyboardZoomSuspensionReasons != POKeyboardZoomSuspensionNone ||
        CGRectGetWidth(keyboardZoomBaseFrame) <= 0 || CGRectGetHeight(keyboardZoomBaseFrame) <= 0) {
        return NO;
    }
    return [self currentCardScaleContext] == POCardScaleContextLandscapeShellPortraitHosted;
}

-(BOOL)keyboardAutomaticScaleRequested{
    if (windowGeometry.portraitViewport.width > 0 || keyboardZoomSuppressedForCurrentSession ||
        [self currentCardScaleContext] != POCardScaleContextLandscapeShellPortraitHosted ||
        ![[POApplicationHelper settings][@"landscapeKeyboardZoom"] boolValue]) {
        return NO;
    }
    if (keyboardNotificationState != POKeyboardNotificationStateVisible || keyboardHideAnimationInFlight) return NO;
    if (@available(iOS 27.0, *)) {
        return !CGRectIsEmpty(ContextHostManager.sharedInstance.hostedKeyboardFrame);
    }
    return hostedKeyboardLayerPresent;
}

-(CGFloat)keyboardZoomScaleForCardScaleContext:(POCardScaleContext)context{
    if (context != POCardScaleContextLandscapeShellPortraitHosted) {
        return 1.0;
    }
    CGFloat scaleValue = [self effectiveLandscapePortraitKeyboardZoomScale];
    return scaleValue >= PO_KEYBOARD_ZOOM_MINIMUM_USEFUL_SCALE ? scaleValue : 1.0;
}

-(CGFloat)resolvedCardScale{
    BOOL closingScaleFrozen = panelState == POPanelStateClosing ||
        (keyboardZoomSuspensionReasons & POKeyboardZoomSuspensionClosing) != 0;
    if (closingScaleFrozen && !keyboardZoomContainer.hidden) {
        CGFloat frozenScale = isfinite(closingFrozenCardScale) && closingFrozenCardScale > 0
            ? closingFrozenCardScale
            : appliedCardScale;
        return isfinite(frozenScale) && frozenScale > 0 ? frozenScale : 1.0;
    }
    if (![self canApplyCardScale]) {
        return 1.0;
    }
    if ([self keyboardAutomaticScaleRequested]) {
        return [self keyboardZoomScaleForCardScaleContext:POCardScaleContextLandscapeShellPortraitHosted];
    }
    return 1.0;
}

-(CGFloat)handleCompanionTranslationXForScale:(CGFloat)scaleValue{
    if (fabs(scaleValue - 1.0) <= PO_CARD_SCALE_EPSILON || CGRectIsEmpty(keyboardZoomBaseFrame)) {
        return 0;
    }
    return CGRectGetWidth(keyboardZoomBaseFrame) * (1.0 - scaleValue);
}

-(CGPoint)keyboardZoomTargetCenterForBaseFrame:(CGRect)baseFrame scale:(CGFloat)zoom{
    CGPoint anchor = CGPointMake(CGRectGetMaxX(baseFrame), CGRectGetMaxY(baseFrame));
    CGPoint targetCenter = CGPointMake(anchor.x - CGRectGetWidth(baseFrame) * zoom / 2.0,
                                        anchor.y - CGRectGetHeight(baseFrame) * zoom / 2.0);
    CGFloat screenScale = UIScreen.mainScreen.scale;
    targetCenter.x = round(targetCenter.x * screenScale) / screenScale;
    targetCenter.y = round(targetCenter.y * screenScale) / screenScale;
    return targetCenter;
}

-(void)updateKeyboardAnimationFromNotification:(NSNotification *)notification{
    NSDictionary *userInfo = notification.userInfo;
    NSTimeInterval duration = [userInfo[UIKeyboardAnimationDurationUserInfoKey] doubleValue];
    NSInteger curve = [userInfo[UIKeyboardAnimationCurveUserInfoKey] integerValue];
    lastKeyboardAnimationDuration = duration > 0 ? duration : 0.25;
    if (curve < 0 || curve > 7) {
        curve = UIViewAnimationCurveEaseInOut;
    }
    lastKeyboardAnimationOptions = UIViewAnimationOptionBeginFromCurrentState |
        UIViewAnimationOptionAllowUserInteraction |
        ((UIViewAnimationOptions)curve << 16);
}

-(BOOL)keyboardFrameHasNonzeroSizeInNotification:(NSNotification *)notification{
    NSValue *frameValue = notification.userInfo[UIKeyboardFrameEndUserInfoKey];
    if (![frameValue isKindOfClass:[NSValue class]]) {
        return YES;
    }
    CGRect keyboardFrame = frameValue.CGRectValue;
    return !CGRectIsEmpty(keyboardFrame) &&
        CGRectGetWidth(keyboardFrame) > 0 &&
        CGRectGetHeight(keyboardFrame) > 0;
}

-(NSTimeInterval)cardScaleAnimationDurationForSource:(POCardScaleTransitionSource)source{
    return source == POCardScaleTransitionSourceKeyboard
        ? lastKeyboardAnimationDuration
        : PO_HANDLE_CARD_SCALE_ANIMATION_DURATION;
}

-(UIViewAnimationOptions)cardScaleAnimationOptionsForSource:(POCardScaleTransitionSource)source{
    if (source == POCardScaleTransitionSourceKeyboard) {
        return lastKeyboardAnimationOptions;
    }
    return UIViewAnimationOptionBeginFromCurrentState |
        UIViewAnimationOptionAllowUserInteraction |
        UIViewAnimationOptionCurveEaseInOut;
}

-(void)reconcileCardChromeZOrder{
    [scrollView bringSubviewToFront:handleScrollView];
}

-(void)applyCardScaleTarget:(CGFloat)targetScale
                   animated:(BOOL)animated
                     source:(POCardScaleTransitionSource)source{
    if (!isfinite(targetScale) || targetScale <= 0) {
        targetScale = 1.0;
    }
    BOOL targetIsBase = fabs(targetScale - 1.0) <= PO_CARD_SCALE_EPSILON;
    if (targetIsBase) {
        targetScale = 1.0;
    }

    CGRect baseFrame = quickSwitchYieldActive && !CGRectIsEmpty(quickSwitchSavedContainerFrame)
        ? quickSwitchSavedContainerFrame
        : keyboardZoomBaseFrame;
    CGPoint targetCenter = targetIsBase
        ? CGPointMake(CGRectGetMidX(baseFrame), CGRectGetMidY(baseFrame))
        : [self keyboardZoomTargetCenterForBaseFrame:keyboardZoomBaseFrame scale:targetScale];
    CGFloat handleTranslationX = targetIsBase ? 0 : [self handleCompanionTranslationXForScale:targetScale];
    POInteractionMode interactionMode = [self currentInteractionMode];
    CGFloat panelBackdropTargetAlpha = interactionMode == POInteractionModeDrawerModal
        ? 0.5 * [self horizontalOpenProgress]
        : 0;

    CGAffineTransform modelTransform = keyboardZoomContainer.transform;
    BOOL cardTransformMatches = targetIsBase
        ? CGAffineTransformEqualToTransform(modelTransform, CGAffineTransformIdentity)
        : fabs(modelTransform.a - targetScale) <= PO_CARD_SCALE_EPSILON &&
          fabs(modelTransform.d - targetScale) <= PO_CARD_SCALE_EPSILON &&
          fabs(modelTransform.b) <= PO_CARD_SCALE_EPSILON && fabs(modelTransform.c) <= PO_CARD_SCALE_EPSILON;
    CGAffineTransform handleTransform = handleScrollView.transform;
    BOOL handleTransformMatches = fabs(handleTransform.tx - handleTranslationX) <= 0.25 &&
        fabs(handleTransform.ty) <= 0.25;
    BOOL backdropMatches = fabs(panelBackdropView.alpha - panelBackdropTargetAlpha) <= 0.001;
    if (keyboardZoomApplied == !targetIsBase && fabs(appliedCardScale - targetScale) <= PO_CARD_SCALE_EPSILON &&
        cardTransformMatches && handleTransformMatches && backdropMatches) {
        return;
    }

    NSUInteger generation = ++keyboardZoomGeneration;
    keyboardZoomApplied = !targetIsBase;
    appliedCardScale = targetScale;
    [self reconcileCardChromeZOrder];

    void (^changes)(void) = ^{
        self->keyboardZoomContainer.transform = targetIsBase
            ? CGAffineTransformIdentity
            : CGAffineTransformMakeScale(targetScale, targetScale);
        [self layoutCardCornersAndShadowForScale:targetScale animated:animated];
        if (!CGRectIsEmpty(baseFrame)) {
            self->keyboardZoomContainer.center = targetCenter;
        }
        self->handleScrollView.transform = CGAffineTransformMakeTranslation(handleTranslationX, 0);
        self->panelBackdropView.alpha = panelBackdropTargetAlpha;
    };

    void (^completion)(__unused BOOL finished) = ^(__unused BOOL finished) {
        if (generation != self->keyboardZoomGeneration) {
            return;
        }
        if (targetIsBase && !CGRectIsEmpty(baseFrame)) {
            [UIView performWithoutAnimation:^{
                self->keyboardZoomContainer.transform = CGAffineTransformIdentity;
                self->keyboardZoomContainer.frame = baseFrame;
                self->handleScrollView.transform = CGAffineTransformIdentity;
            }];
        }
        [self reconcileCardChromeZOrder];
    };

    if (animated) {
        [UIView animateWithDuration:[self cardScaleAnimationDurationForSource:source]
                              delay:0
                            options:[self cardScaleAnimationOptionsForSource:source]
                         animations:changes
                         completion:completion];
    } else {
        [UIView performWithoutAnimation:changes];
        completion(YES);
    }
}

-(void)applyResolvedCardScaleAnimated:(BOOL)animated source:(POCardScaleTransitionSource)source{
    [self applyCardScaleTarget:[self resolvedCardScale] animated:animated source:source];
}

-(void)restoreKeyboardZoomImmediately{
    if (scaledProgrammaticCloseAnimating) {
        return;
    }
    [self applyCardScaleTarget:1.0 animated:NO source:POCardScaleTransitionSourceReconcile];
}

-(void)reevaluateCardScaleAnimated:(BOOL)animated source:(POCardScaleTransitionSource)source{
    if (scaledProgrammaticCloseAnimating) return;
    if ((keyboardZoomSuspensionReasons & POKeyboardZoomSuspensionDragging) &&
        !scrollSnapAnimationInProgress && handlePanIntent == POHandlePanIntentNone &&
        !scrollView.dragging && !scrollView.decelerating) {
        UIGestureRecognizerState state = scrollView.panGestureRecognizer.state;
        if (state != UIGestureRecognizerStateBegan && state != UIGestureRecognizerStateChanged) {
            keyboardZoomSuspensionReasons &= ~POKeyboardZoomSuspensionDragging;
        }
    }
    [self applyResolvedCardScaleAnimated:animated source:source];
}

-(void)reevaluateKeyboardZoomAnimated:(BOOL)animated{
    [self reevaluateCardScaleAnimated:animated source:POCardScaleTransitionSourceReconcile];
}

-(BOOL)shouldHandleTapRestoreKeyboardZoom{
    if (panelState != POPanelStateOpen || [self isPanelTransitioning] ||
        scrollView.dragging || scrollView.decelerating || presentedQuickSwitchMenu ||
        self.handle.layoutMode != POHandleLayoutModeVerticalRail) {
        return NO;
    }
    return [self keyboardAutomaticScaleRequested] &&
        appliedCardScale > 1.0 + PO_CARD_SCALE_EPSILON;
}

-(void)restoreKeyboardZoomFromHandleTap{
    if (![self shouldHandleTapRestoreKeyboardZoom]) {
        return;
    }
    keyboardZoomSuppressedForCurrentSession = YES;
    [self applyResolvedCardScaleAnimated:YES source:POCardScaleTransitionSourceHandle];
}

-(void)addKeyboardZoomSuspension:(POKeyboardZoomSuspensionReason)reason{
    if (reason == POKeyboardZoomSuspensionClosing) {
        closingFrozenCardScale = isfinite(appliedCardScale) && appliedCardScale > 0
            ? appliedCardScale
            : 1.0;
        keyboardZoomSuspensionReasons |= reason;
        return;
    }
    keyboardZoomSuspensionReasons |= reason;
    [self applyResolvedCardScaleAnimated:NO source:POCardScaleTransitionSourceReconcile];
}

-(void)removeKeyboardZoomSuspension:(POKeyboardZoomSuspensionReason)reason{
    keyboardZoomSuspensionReasons &= ~reason;
    if (reason == POKeyboardZoomSuspensionClosing) {
        closingFrozenCardScale = 1.0;
    }
}

-(void)finishPanelDragZoomIfIdle{
    if (!(keyboardZoomSuspensionReasons & POKeyboardZoomSuspensionDragging) ||
        scrollSnapAnimationInProgress || handlePanIntent != POHandlePanIntentNone ||
        scrollView.dragging || scrollView.decelerating) {
        return;
    }
    [self removeKeyboardZoomSuspension:POKeyboardZoomSuspensionDragging];
    if (pendingOpenState && [self isPanelFullyOpen]) {
        [self reevaluateKeyboardZoomAnimated:YES];
    }
}

-(void)scheduleFinishPanelDragZoomIfIdle{
    dispatch_async(dispatch_get_main_queue(), ^{
        [self finishPanelDragZoomIfIdle];
    });
}

-(CGFloat)maximumContentOffsetX{
    return panelTravel;
}

-(CGFloat)handleRailWidth{
    return CGRectGetWidth(self.handle.bounds) + HANDLE_EDGE_GAP * 2.0 + CONTENT_EDGE_GAP;
}

-(CGFloat)maximumHandleOffset{
    return MAX(0, handleScrollView.contentSize.height - handleScrollView.bounds.size.height);
}

-(CGFloat)clampedHandleOffset:(CGFloat)offset{
    return MIN(MAX(0, offset), [self maximumHandleOffset]);
}

-(CGFloat)handleOffsetAvoidingIsland:(CGFloat)offset{
    CGRect bounds = self.view.bounds;
    UIWindowScene *scene = self.view.window.windowScene;
    if (CGRectGetWidth(bounds) <= CGRectGetHeight(bounds) ||
        ![scene respondsToSelector:@selector(systemApertureController)]) return offset;
    SBSystemApertureController *aperture = scene.systemApertureController;
    if (![aperture respondsToSelector:@selector(defaultIslandFrameInCoordinateSpace:)]) return offset;
    CGRect island = [aperture defaultIslandFrameInCoordinateSpace:self.view];
    if (CGRectIsEmpty(island)) return offset;

    CGRect handle = self.handle.bounds;
    handle.origin.x = CGRectGetMaxX(bounds) - HANDLE_EDGE_GAP - CGRectGetWidth(handle);
    handle.origin.y = CGRectGetMaxY(handleScrollView.frame) - CGRectGetHeight(handle) - offset;
    island = CGRectInset(island, 0, -HANDLE_EDGE_GAP);
    if (!CGRectIntersectsRect(handle, island)) return offset;
    CGFloat shift = CGRectGetMidY(handle) <= CGRectGetMidY(island)
        ? CGRectGetMaxY(handle) - CGRectGetMinY(island)
        : CGRectGetMinY(handle) - CGRectGetMaxY(island);
    return [self clampedHandleOffset:offset + shift];
}

-(void)setRestingHandleOffset:(CGFloat)offset{
    CGFloat preferred = [self clampedHandleOffset:offset];
    CGFloat visible = [self handleOffsetAvoidingIsland:preferred];
    [handleScrollView setContentOffset:CGPointMake(0, visible) animated:NO];
    handleIslandAdjustment = handleScrollView.contentOffset.y - preferred;
}

-(void)storeHandlePosition{
    if ([self isHorizontalQuickSwitchLayoutMode]) {
        return;
    }
    CGPoint handlePoint = handleScrollView.contentOffset;
    handlePoint.y -= handleIslandAdjustment;
    prefs_store(@"PullOverX", @"__handlePoint", NSStringFromCGPoint(handlePoint));
    CGFloat maximumOffset = [self maximumHandleOffset];
    if (maximumOffset > 0) {
        prefs_store(@"PullOverX", @"__handlePointRatio", @(handlePoint.y / maximumOffset));
    }
}

-(void)inheritVerticalHandleScreenY:(CGFloat)screenY{
    if (self.handle.layoutMode != POHandleLayoutModeVerticalRail || !isfinite(screenY)) {
        return;
    }

    CGFloat targetOffset = CGRectGetMinY(handleScrollView.frame) +
        CGRectGetMinY(self.handle.frame) - screenY;
    [self setRestingHandleOffset:targetOffset];
}

-(CGFloat)horizontalOpenProgress{
    return POOpenProgress(scrollView.contentOffset.x, panelTravel);
}

-(UIView *)beginHandleVisualHandoffSnapshot{
    [self clearHandleVisualHandoff];

    CGRect handleInView = [handleScrollView convertRect:self.handle.frame toView:self.view];
    if (CGRectIsEmpty(handleInView) || !isfinite(CGRectGetMinX(handleInView)) ||
        !isfinite(CGRectGetMinY(handleInView))) {
        return nil;
    }

    UIView *snapshot = [self.handle snapshotViewAfterScreenUpdates:NO];
    if (!snapshot) {
        return nil;
    }
    snapshot.frame = handleInView;
    snapshot.userInteractionEnabled = NO;
    snapshot.alpha = MAX(self.handle.alpha, 0.02);
    [self.view addSubview:snapshot];
    [self.view bringSubviewToFront:snapshot];
    handleVisualHandoffSnapshotView = snapshot;

    self.handle.alpha = 0.02;
    return snapshot;
}

-(void)clearHandleVisualHandoff{
    handleVisualHandoffGeneration += 1;
    [handleVisualHandoffSnapshotView.layer removeAllAnimations];
    [handleVisualHandoffSnapshotView removeFromSuperview];
    handleVisualHandoffSnapshotView = nil;
    self.handle.alpha = 1;
}

-(void)completeHandleVisualHandoffFromSnapshot:(UIView *)snapshot{
    if (!snapshot || snapshot != handleVisualHandoffSnapshotView) {
        self.handle.alpha = 1;
        return;
    }

    NSUInteger generation = handleVisualHandoffGeneration;
    [UIView animateWithDuration:0.12
                          delay:0
                        options:(UIViewAnimationOptionCurveEaseOut |
                                 UIViewAnimationOptionBeginFromCurrentState |
                                 UIViewAnimationOptionAllowUserInteraction)
                     animations:^{
        snapshot.alpha = 0;
        self.handle.alpha = 1;
    } completion:^(BOOL finished) {
        if (generation == self->handleVisualHandoffGeneration &&
            snapshot == self->handleVisualHandoffSnapshotView) {
            [snapshot removeFromSuperview];
            self->handleVisualHandoffSnapshotView = nil;
        }
    }];
}

-(void)updateBottomHandleForOffset:(CGFloat)offset progress:(CGFloat)progress{
    CGFloat openX = CGRectGetMinX(keyboardZoomBaseFrame) - panelTravel;
    CGFloat railX = bottomHandleClosedX + (openX - bottomHandleClosedX) * progress + offset;
    if (bottomRailFrame.origin.x == railX) return;
    bottomRailFrame.origin.x = railX;
    handleScrollView.frame = bottomRailFrame;
}

-(void)updateCardShadowForOffset:(CGFloat)offset{
    CGFloat progress = POOpenProgress(offset, CONTENT_SHADOW_FADE_DISTANCE);
    if (progress == lastShadowProgress) return;
    lastShadowProgress = progress;
    shadowView.layer.shadowOpacity = CONTENT_SHADOW_OPACITY * progress;
}

-(CGFloat)currentHandleScreenY{
    CGRect handleInView = [handleScrollView convertRect:self.handle.frame toView:self.view];
    return !CGRectIsEmpty(handleInView) && isfinite(CGRectGetMinY(handleInView))
        ? CGRectGetMinY(handleInView)
        : NAN;
}

-(BOOL)isPanelFullyClosedAndIdle{
    return panelState == POPanelStateClosed &&
        !scrollSnapAnimationInProgress && !scrollView.dragging && !scrollView.decelerating &&
        fabs(scrollView.contentOffset.x) <= CLOSED_CONTENT_OFFSET_EPSILON;
}

-(BOOL)canBeginQuickSwitchSession{
    if (presentedQuickSwitchMenu || scrollSnapAnimationInProgress ||
        scrollView.dragging || scrollView.decelerating ||
        handlePanIntent != POHandlePanIntentNone || handleVisualHandoffSnapshotView) {
        return NO;
    }
    return [self isPanelFullyClosedAndIdle] || [self isPanelFullyOpen];
}

-(void)finishPanelSnapToOpenState:(BOOL)shouldOpen{
    scrollSnapAnimationInProgress = NO;
    interactiveHostIntentIssued = NO;
    interactiveHostResumeRequired = NO;

    if (shouldOpen) {
        panelState = POPanelStateOpen;
        keyboardZoomContainer.hidden = NO;
        [self activatePendingHostActivationIfNeeded];
        if (presentationSnapshotView && !presentationSnapshotView.hidden && !presentationSnapshotIsTargetPlaceholder &&
            [presentationSnapshotBundleId isEqualToString:hostSession.requestedBundleId] &&
            hostSession.state == POHostSessionStateLive) {
            [self schedulePresentationSnapshotRetirementForBundleId:hostSession.requestedBundleId
                                                          generation:hostSession.currentGeneration];
        }
        if ([self isPanelFullyOpen]) {
            [self removeKeyboardZoomSuspension:POKeyboardZoomSuspensionDragging];
            [self reevaluateCardScaleAnimated:YES source:POCardScaleTransitionSourceReconcile];
        }
    } else {
        pendingHostActivationBundleId = nil;
        [scrollView setContentOffset:CGPointZero animated:NO];
        [self hidePresentationContainer];
        [self updateCardShadowForOffset:0];
        POQuickSwitchLayoutMode previousLayoutMode = [self currentQuickSwitchLayoutMode];
        CGFloat inheritedHandleScreenY = NAN;
        if (previousLayoutMode == POQuickSwitchLayoutModeHorizontalBottom) {
            CGRect handleInView = [handleScrollView convertRect:self.handle.frame toView:self.view];
            if (!CGRectIsEmpty(handleInView) && isfinite(CGRectGetMinY(handleInView))) {
                inheritedHandleScreenY = CGRectGetMinY(handleInView);
            }
        }
        UIView *handleHandoffSnapshot = nil;
        if (previousLayoutMode == POQuickSwitchLayoutModeHorizontalBottom) {
            handleHandoffSnapshot = [self beginHandleVisualHandoffSnapshot];
        }
        panelState = POPanelStateClosed;
        if (previousLayoutMode != [self currentQuickSwitchLayoutMode]) {
            [self applyLayoutPreservingHandlePosition:YES];
            [self inheritVerticalHandleScreenY:inheritedHandleScreenY];
        }
        [self completeHandleVisualHandoffFromSnapshot:handleHandoffSnapshot];
        keyboardNotificationState = POKeyboardNotificationStateUnknown;
        hostedKeyboardLayerPresent = NO;
        keyboardHideAnimationInFlight = NO;
        keyboardStateHostGeneration = 0;
        keyboardZoomSuppressedForCurrentSession = NO;
        [self restoreKeyboardZoomImmediately];
        [self removeKeyboardZoomSuspension:POKeyboardZoomSuspensionDragging];
        showingCantHost = NO;
        if (externalSceneStack) {
            [externalSceneStack removeFromSuperview];
            externalSceneStack = nil;
        }
        NSUInteger cleanupGeneration = deferredOpenGeneration;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                     (int64_t)(PO_CLOSE_POST_COMMIT_CLEANUP_DELAY * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            if (cleanupGeneration != self->deferredOpenGeneration ||
                self->panelState != POPanelStateClosed) {
                return;
            }
            @try {
                [self capturePresentationSnapshotForRotation:NO];
            } @catch (__unused NSException *exception) {
                if (cleanupGeneration == self->deferredOpenGeneration && self->panelState == POPanelStateClosed) {
                    [self clearPresentationSnapshot];
                }
            }
            if (cleanupGeneration != self->deferredOpenGeneration || self->panelState != POPanelStateClosed) return;
            [self->hostSession releaseActiveSessionPreservingPresentation];
            if (cleanupGeneration != self->deferredOpenGeneration || self->panelState != POPanelStateClosed) return;
            [self detachHostedPresentation];
            [[POSplitSessionController sharedInstance] end];
        });
        [self storeHandlePosition];
        [self resetAutoNubTimer];
    }
    [self scheduleFinishPanelDragZoomIfIdle];
}

-(void)preparePanelForOpenPresentationIfNeeded{
    if (panelState != POPanelStateClosed) {
        return;
    }

    if ([self isHandleVisiblyNubbed]) {
        self.handle.isNubbed = NO;
    }

    POQuickSwitchLayoutMode previousLayoutMode = [self currentQuickSwitchLayoutMode];
    UIView *handleHandoffSnapshot = nil;
    if ([self shouldUsePortraitHostedLandscapeOptimizationForOrientation:
            [self resolvedCardLayoutOrientation]]) {
        handleHandoffSnapshot = [self beginHandleVisualHandoffSnapshot];
    }

    panelState = POPanelStateOpening;
    if (previousLayoutMode != [self currentQuickSwitchLayoutMode]) {
        [self applyLayoutPreservingHandlePosition:YES];
    }
    if (handleHandoffSnapshot) {
        [self completeHandleVisualHandoffFromSnapshot:handleHandoffSnapshot];
    }
}

-(void)snapPanelToOpenState:(BOOL)shouldOpen{
    snapGeneration++;
    POPanelState previousState = panelState;
    pendingOpenState = shouldOpen;

    if (shouldOpen && previousState == POPanelStateClosed) {
        [self preparePanelForOpenPresentationIfNeeded];
    }
    if (!shouldOpen && previousState != POPanelStateClosed && previousState != POPanelStateClosing) {
        [self clearPresentationSnapshot];
        [hostSession beginClosingPreservingActiveLease];
    }
    POQuickSwitchLayoutMode previousLayoutMode = [self currentQuickSwitchLayoutMode];
    panelState = shouldOpen ? POPanelStateOpening : POPanelStateClosing;
    if (previousLayoutMode != [self currentQuickSwitchLayoutMode]) {
        [self applyLayoutPreservingHandlePosition:YES];
    }
    CGFloat maximumOffset = [self maximumContentOffsetX];
    CGFloat targetOffset = shouldOpen ? maximumOffset : 0;
    CGPoint offset = scrollView.contentOffset;
    CGFloat rawOffsetX = offset.x;
    CGFloat rawOffsetY = offset.y;

    BOOL xAlreadyOnTarget = fabs(rawOffsetX - targetOffset) <= CLOSED_CONTENT_OFFSET_EPSILON;
    BOOL yAlreadyClean = fabs(rawOffsetY) <= CLOSED_CONTENT_OFFSET_EPSILON;
    if (xAlreadyOnTarget && yAlreadyClean) {
        [self finishPanelSnapToOpenState:shouldOpen];
        return;
    }

    if (xAlreadyOnTarget && !yAlreadyClean) {
        [scrollView setContentOffset:CGPointMake(targetOffset, 0) animated:NO];
        [self finishPanelSnapToOpenState:shouldOpen];
        return;
    }

    scrollSnapAnimationInProgress = YES;
    if (scrollView.decelerating) {
        [scrollView setContentOffset:scrollView.contentOffset animated:NO];
    }
    [scrollView setContentOffset:CGPointMake(targetOffset, 0) animated:YES];
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)gestureRecognizer
    shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)otherGestureRecognizer {
    return NO;
}

-(BOOL)canUseDirectScaledProgrammaticCloseAnimation{
    return panelState == POPanelStateOpen &&
        !scrollSnapAnimationInProgress && !scrollView.dragging && !scrollView.decelerating &&
        self.handle.layoutMode == POHandleLayoutModeVerticalRail &&
        !keyboardZoomContainer.hidden &&
        fabs(appliedCardScale - 1.0) > PO_CARD_SCALE_EPSILON &&
        fabs(scrollView.contentOffset.x - [self maximumContentOffsetX]) <= CLOSED_CONTENT_OFFSET_EPSILON &&
        !CGRectIsEmpty(keyboardZoomBaseFrame);
}

-(void)performDirectScaledProgrammaticCloseAnimation{
    if (![self canUseDirectScaledProgrammaticCloseAnimation]) {
        [self snapPanelToOpenState:NO];
        return;
    }

    pendingOpenState = NO;
    [self cancelPresentationHandoff];
    [hostSession beginClosingPreservingActiveLease];
    panelState = POPanelStateClosing;
    scrollSnapAnimationInProgress = YES;
    NSUInteger closeGeneration = ++scaledCloseGeneration;
    scaledProgrammaticCloseAnimating = YES;
    scaledProgrammaticCloseNeedsLayout = NO;
    CALayer *cardPresentationLayer = keyboardZoomContainer.layer.presentationLayer;
    CALayer *handlePresentationLayer = handleScrollView.layer.presentationLayer;
    CGPoint cardStartCenter = cardPresentationLayer ? cardPresentationLayer.position : keyboardZoomContainer.center;
    CGPoint handleStartCenter = handlePresentationLayer ? handlePresentationLayer.position : handleScrollView.center;
    CGAffineTransform cardVisualTransform = cardPresentationLayer
        ? cardPresentationLayer.affineTransform
        : keyboardZoomContainer.transform;
    CGAffineTransform handleVisualTransform = handlePresentationLayer
        ? handlePresentationLayer.affineTransform
        : handleScrollView.transform;

    keyboardZoomGeneration += 1;
    [keyboardZoomContainer.layer removeAllAnimations];
    [handleScrollView.layer removeAllAnimations];
    [panelBackdropView.layer removeAllAnimations];
    [quickSwitchBackdropView.layer removeAllAnimations];
    [shadowView.layer removeAllAnimations];
    [UIView performWithoutAnimation:^{
        self->keyboardZoomContainer.center = cardStartCenter;
        self->keyboardZoomContainer.transform = cardVisualTransform;
        self->handleScrollView.center = handleStartCenter;
        self->handleScrollView.transform = handleVisualTransform;
    }];

    CGFloat visualScale = fabs(cardVisualTransform.a);
    if (!isfinite(visualScale) || visualScale <= 0) {
        visualScale = isfinite(appliedCardScale) && appliedCardScale > 0 ? appliedCardScale : 1.0;
    }
    appliedCardScale = visualScale;
    closingFrozenCardScale = visualScale;

    CGFloat maximumOffset = [self maximumContentOffsetX];
    CGFloat handleCompanionX = handleVisualTransform.tx;
    CGFloat enlargementOverflow = MAX(0.0, CGRectGetWidth(keyboardZoomBaseFrame) * (visualScale - 1.0));
    CGFloat cardTravelX = maximumOffset + enlargementOverflow + CONTENT_SHADOW_FADE_DISTANCE;
    CGFloat handleTravelX = maximumOffset - handleCompanionX;

    CGPoint cardEndCenter = CGPointMake(cardStartCenter.x + cardTravelX, cardStartCenter.y);
    CGPoint handleEndCenter = CGPointMake(handleStartCenter.x + handleTravelX, handleStartCenter.y);

    [UIView animateWithDuration:PO_SCALED_PROGRAMMATIC_CLOSE_DURATION
                          delay:0
                        options:(UIViewAnimationOptionCurveEaseInOut |
                                 UIViewAnimationOptionBeginFromCurrentState |
                                 UIViewAnimationOptionAllowUserInteraction)
                     animations:^{
        self->keyboardZoomContainer.center = cardEndCenter;
        self->handleScrollView.center = handleEndCenter;
        self->panelBackdropView.alpha = 0;
        self->quickSwitchBackdropView.alpha = 0;
        self->lastShadowProgress = 0;
        self->shadowView.layer.shadowOpacity = 0;
    } completion:^(__unused BOOL finished) {
        if (!self->scaledProgrammaticCloseAnimating || closeGeneration != self->scaledCloseGeneration) {
            return;
        }

        BOOL replayDeferredLayout = self->scaledProgrammaticCloseNeedsLayout;
        [UIView performWithoutAnimation:^{
            [self hidePresentationContainer];
            [self->scrollView setContentOffset:CGPointZero animated:NO];
            self->keyboardZoomContainer.center = cardStartCenter;
            self->handleScrollView.center = handleStartCenter;
            self->handleScrollView.transform = CGAffineTransformIdentity;
        }];
        self->scaledProgrammaticCloseAnimating = NO;
        self->scaledProgrammaticCloseNeedsLayout = NO;
        [self finishPanelSnapToOpenState:NO];
        if (replayDeferredLayout) {
            [self applyCurrentSettings];
        }
    }];
}

-(CGFloat)clampedPortraitHostedLandscapeCardBottomYForHandleAnchorY:(CGFloat)handleAnchorY
                                                          cardHeight:(CGFloat)cardHeight{
    UIEdgeInsets insets = layoutInsets;
    CGFloat topInset = insets.top + CONTENT_EDGE_GAP;
    CGFloat bottomInset = insets.bottom + CONTENT_EDGE_GAP;
    CGFloat minimumCardBottomY = topInset + cardHeight;
    CGFloat maximumCardBottomY = lastLaidOutSize.height - bottomInset -
        bottomChromeHeight - HANDLE_EDGE_GAP;
    if (maximumCardBottomY < minimumCardBottomY) {
        return minimumCardBottomY;
    }
    CGFloat desiredCardBottomY = handleAnchorY - HANDLE_EDGE_GAP;
    return MIN(MAX(desiredCardBottomY, minimumCardBottomY), maximumCardBottomY);
}

-(void)syncHorizontalQuickSwitchPresentationAnchor{
    if (!quickSwitchHorizontalBarView ||
        [self currentQuickSwitchLayoutMode] != POQuickSwitchLayoutModeHorizontalBottom ||
        CGRectIsEmpty(keyboardZoomBaseFrame)) {
        return;
    }
    quickSwitchHorizontalBarView.presentationAnchorFrame =
        CGRectOffset(keyboardZoomBaseFrame, -[self maximumContentOffsetX], 0);
}

-(BOOL)canMovePortraitHostedLandscapeCardVertically{
    return panelState == POPanelStateOpen &&
        [self currentQuickSwitchLayoutMode] == POQuickSwitchLayoutModeHorizontalBottom &&
        !presentedQuickSwitchMenu &&
        (quickSwitchInteractionOverlayView == nil || quickSwitchInteractionOverlayView.hidden) &&
        !scrollSnapAnimationInProgress && !scrollView.dragging && !scrollView.decelerating &&
        !CGRectIsEmpty(keyboardZoomBaseFrame);
}

-(void)applyPortraitHostedLandscapeVerticalHandleAnchorY:(CGFloat)handleAnchorY{
    if (handlePanIntent != POHandlePanIntentVerticalCardMove &&
        ![self canMovePortraitHostedLandscapeCardVertically]) {
        return;
    }
    CGFloat cardHeight = CGRectGetHeight(keyboardZoomBaseFrame);
    if (cardHeight <= 0) {
        return;
    }
    CGFloat cardBottomY = [self clampedPortraitHostedLandscapeCardBottomYForHandleAnchorY:handleAnchorY
                                                                                     cardHeight:cardHeight];
    CGFloat y = round((cardBottomY - cardHeight) * layoutScreenScale) / layoutScreenScale;
    portraitHostedLandscapeHandleAnchorY = cardBottomY + HANDLE_EDGE_GAP;
    if (keyboardZoomBaseFrame.origin.y == y) return;
    keyboardZoomBaseFrame.origin.y = y;
    keyboardZoomContainer.frame = keyboardZoomBaseFrame;
    bottomHandleFrame.origin.y = y + cardHeight + HANDLE_EDGE_GAP;
    self.handle.frame = bottomHandleFrame;
    [self syncHorizontalQuickSwitchPresentationAnchor];
}

-(void)applyLayoutPreservingHandlePosition:(BOOL)preserveHandlePosition{
    CGRect bounds = self.view.bounds;
    if (CGRectGetWidth(bounds) <= 0 || CGRectGetHeight(bounds) <= 0 || !self.handle) {
        return;
    }
    if (scaledProgrammaticCloseAnimating) {
        scaledProgrammaticCloseNeedsLayout = YES;
        return;
    }

    if (layingOutPanel) return;
    layingOutPanel = YES;
    BOOL geometryChanged = NO;
    @try {
        geometryChanged = [self layoutPanelInBounds:bounds preservingHandlePosition:preserveHandlePosition];
    } @finally {
        layingOutPanel = NO;
    }
    if (geometryChanged && scrollSnapAnimationInProgress && !scrollView.dragging && !scrollView.decelerating) {
        [self snapPanelToOpenState:pendingOpenState];
    }
}

-(BOOL)layoutPanelInBounds:(CGRect)bounds preservingHandlePosition:(BOOL)preserveHandlePosition{
    CGSize previousSize = lastLaidOutSize;
    lastLaidOutSize = bounds.size;
    CGFloat previousMaximumOffset = [self maximumHandleOffset];
    CGFloat handleRatio = previousMaximumOffset > 0
        ? POOpenProgress(handleScrollView.contentOffset.y - handleIslandAdjustment, previousMaximumOffset) : 0;
    CGFloat previousTravel = panelTravel;
    CGPoint oldOffset = scrollView.contentOffset;
    CGFloat previousProgress = POOpenProgress(oldOffset.x, previousTravel);
    BOOL preserveInteractiveOffset =
        scrollView.dragging || scrollView.decelerating || scrollSnapAnimationInProgress ||
        handlePanIntent != POHandlePanIntentNone;

    keyboardZoomGeneration += 1;
    [keyboardZoomContainer.layer removeAllAnimations];
    [handleScrollView.layer removeAllAnimations];
    [UIView performWithoutAnimation:^{
        self->keyboardZoomContainer.transform = CGAffineTransformIdentity;
        self->handleScrollView.transform = CGAffineTransformIdentity;
    }];
    keyboardZoomApplied = NO;
    appliedCardScale = 1.0;

    CGFloat portraitCanvasWidth = MIN(CGRectGetWidth(bounds), CGRectGetHeight(bounds));
    CGFloat handleRailWidth = [self handleRailWidth];
    bottomRailFrame = CGRectMake(CGRectGetWidth(bounds) - handleRailWidth, 0, handleRailWidth, CGRectGetHeight(bounds));
    layoutInsets = [self layoutSafeAreaInsetsForSize:bounds.size];
    chromeScale = (portraitCanvasWidth - handleRailWidth) / portraitCanvasWidth;
    CGSize previousViewport = windowGeometry.portraitViewport;
    windowGeometry = [self windowGeometryForBundleId:pinnedBundleId];
    BOOL portraitHostedLandscapeOptimization =
        [self isPortraitHostedLandscapeOptimizationActiveForOrientation:windowGeometry.cardOrientation];
    if (portraitHostedLandscapeOptimization && !isfinite(portraitHostedLandscapeHandleAnchorY) &&
        self.handle.layoutMode == POHandleLayoutModeVerticalRail && CGSizeEqualToSize(previousSize, bounds.size)) {
        portraitHostedLandscapeHandleAnchorY = [self currentHandleScreenY];
    }
    if (portraitHostedLandscapeOptimization) {
        bottomChromeHeight = MAX(CGRectGetHeight(self.handle.bounds), [QuickSwitchHorizontalBarView preferredBarHeight]);
    }
    CGFloat drawerWidth = CGRectGetWidth(bounds);
    NSDirectionalEdgeInsets cardInsets = [self cardInsetsForBottomHandle:portraitHostedLandscapeOptimization];
    CGFloat verticalTopInset = layoutInsets.top + CONTENT_EDGE_GAP;
    CGFloat verticalBottomInset = layoutInsets.bottom + CONTENT_EDGE_GAP;
    CGFloat availableCardWidth = drawerWidth - cardInsets.leading - cardInsets.trailing;
    CGFloat availableCardHeight = CGRectGetHeight(bounds) - verticalTopInset - verticalBottomInset;
    availableCardWidth = MAX(1, availableCardWidth);
    availableCardHeight = MAX(1, availableCardHeight);

    if (previousViewport.width > 0 && windowGeometry.portraitViewport.width == 0 && hostedKeyboardLayerPresent) {
        keyboardZoomSuppressedForCurrentSession = YES;
    }
    CGSize cardCanvas = POVisibleCanvas(windowGeometry, windowGeometry.cardOrientation);
    scale = POCardScaleToFit(cardCanvas, availableCardWidth, availableCardHeight);

    CGFloat screenScale = UIScreen.mainScreen.scale;
    layoutScreenScale = screenScale;
    contentLayoutWidth = round(cardCanvas.width * scale * screenScale) / screenScale;
    CGFloat contentLayoutHeight = round(cardCanvas.height * scale * screenScale) / screenScale;
    CGFloat radius = PODisplayCornerRadiusFallback() * scale;
    CGFloat keyboardRadius = 0;
    if (bounds.size.width > bounds.size.height && UIInterfaceOrientationIsPortrait(windowGeometry.cardOrientation)) {
        BOOL nativeRatio = windowGeometry.portraitViewport.width == 0;
        if (nativeRatio) keyboardRadius = radius;
        CGSize reference = POWindowGeometryMake(bounds.size, windowGeometry.nativePortraitSize,
                                                windowGeometry.cardOrientation, @"9:16").portraitViewport;
        if (nativeRatio || CGSizeEqualToSize(windowGeometry.portraitViewport, reference)) {
            radius = PO_NARROW_VIEWPORT_CORNER_RADIUS * POCardScaleToFit(reference, availableCardWidth, availableCardHeight);
        } else {
            radius = MIN(radius, PO_WIDE_VIEWPORT_MAX_CORNER_RADIUS * scale);
        }
    } else if (bounds.size.width < bounds.size.height && UIInterfaceOrientationIsPortrait(windowGeometry.cardOrientation)) {
        radius *= PO_PORTRAIT_CORNER_RADIUS_SCALE;
    }
    CGFloat radiusLimit = MIN(contentLayoutWidth, contentLayoutHeight) * 0.5;
    contentCornerRadius = MAX(0.0, MIN(radius, radiusLimit));
    keyboardZoomCornerRadius = MIN(radiusLimit, MAX(contentCornerRadius, keyboardRadius));
    CGFloat anchoredCardBottomY = CGRectGetMidY(bounds);
    if (portraitHostedLandscapeOptimization) {
        CGFloat handleAnchorY = isfinite(portraitHostedLandscapeHandleAnchorY)
            ? portraitHostedLandscapeHandleAnchorY
            : CGRectGetMidY(bounds);
        anchoredCardBottomY = [self clampedPortraitHostedLandscapeCardBottomYForHandleAnchorY:handleAnchorY
                                                                                          cardHeight:contentLayoutHeight];
        if (!isfinite(portraitHostedLandscapeHandleAnchorY)) portraitHostedLandscapeHandleAnchorY = handleAnchorY;
    }

    panelBackdropView.frame = bounds;
    quickSwitchInteractionOverlayView.frame = bounds;
    panelTravel = contentLayoutWidth + cardInsets.trailing;
    BOOL scrollGeometryChanged = !CGSizeEqualToSize(previousSize, bounds.size) || panelTravel != previousTravel;
    if (scrollGeometryChanged) {
        scrollView.frame = bounds;
        scrollView.contentSize = CGSizeMake(drawerWidth + panelTravel, CGRectGetHeight(bounds));
    }
    CGFloat restoredOffset = preserveInteractiveOffset
        ? previousProgress * panelTravel : (previousProgress >= 0.5 ? panelTravel : 0);
    CGPoint currentOffset = scrollGeometryChanged ? scrollView.contentOffset : oldOffset;
    if (fabs(currentOffset.x - restoredOffset) > CLOSED_CONTENT_OFFSET_EPSILON ||
        fabs(currentOffset.y) > CLOSED_CONTENT_OFFSET_EPSILON) {
        [scrollView setContentOffset:CGPointMake(restoredOffset, 0) animated:NO];
    }

    CGRect normalCardFrame = CGRectMake(drawerWidth, 0, contentLayoutWidth, contentLayoutHeight);
    normalCardFrame.origin.y = portraitHostedLandscapeOptimization
        ? anchoredCardBottomY - CGRectGetHeight(normalCardFrame)
        : verticalTopInset + (availableCardHeight - CGRectGetHeight(normalCardFrame)) / 2.0;
    normalCardFrame.origin.y = round(normalCardFrame.origin.y * screenScale) / screenScale;

    BOOL horizontalMode = portraitHostedLandscapeOptimization;
    self.handle.layoutMode = horizontalMode
        ? POHandleLayoutModeLandscapeFixedBottomLeft
        : POHandleLayoutModeVerticalRail;
    handleScrollView.scrollEnabled = !horizontalMode;
    handleScrollView.bounces = !horizontalMode;
    handleScrollView.alwaysBounceVertical = !horizontalMode;

    CGFloat handleViewportHeight = horizontalMode
        ? CGRectGetHeight(bounds)
        : CGRectGetHeight(bounds) * chromeScale;
    CGFloat handleViewportY = horizontalMode
        ? 0
        : verticalTopInset + (availableCardHeight - handleViewportHeight) / 2.0;
    handleScrollView.frame = CGRectMake(drawerWidth - handleRailWidth, handleViewportY,
                                        handleRailWidth, handleViewportHeight);
    if (!horizontalMode) {
        handleScrollView.contentSize = CGSizeMake(handleRailWidth, (handleViewportHeight * 2) - self.handle.frame.size.height);

        CGFloat targetHandleOffset = 0;
        if (preserveHandlePosition) {
            if (previousMaximumOffset <= 0) {
                NSNumber *storedRatio = rl_pref("PullOverX", "__handlePointRatio");
                CGFloat ratio = [storedRatio isKindOfClass:NSNumber.class] ? storedRatio.doubleValue : 0.5;
                targetHandleOffset = ratio * [self maximumHandleOffset];
            } else {
                targetHandleOffset = handleRatio * [self maximumHandleOffset];
            }
        } else {
            NSNumber *storedRatio = rl_pref("PullOverX", "__handlePointRatio");
            NSString *storedPoint = rl_pref_string("PullOverX", "__handlePoint");
            if ([storedRatio isKindOfClass:NSNumber.class]) {
                targetHandleOffset = storedRatio.doubleValue * [self maximumHandleOffset];
            } else if (storedPoint) {
                targetHandleOffset = CGPointFromString(storedPoint).y;
            } else {
                targetHandleOffset = [self maximumHandleOffset] / 2.0;
            }
        }
        [self setRestingHandleOffset:targetHandleOffset];

        self.handle.restingOriginX = handleRailWidth - HANDLE_EDGE_GAP - self.handle.frame.size.width;
        CGRect handleLayoutFrame = self.handle.frame;
        handleLayoutFrame.origin.y = handleViewportHeight - CGRectGetHeight(self.handle.bounds);
        if (!self.handle.isNubbed) {
            handleLayoutFrame.origin.x = self.handle.restingOriginX;
        }
        self.handle.frame = handleLayoutFrame;
        quickSwitchHorizontalBarView.presentationAnchorFrame = CGRectZero;
    } else {
        handleIslandAdjustment = 0;
        handleScrollView.contentSize = handleScrollView.bounds.size;
        [handleScrollView setContentOffset:CGPointZero animated:NO];

        keyboardZoomBaseFrame = normalCardFrame;
        CGRect handleFrame = self.handle.frame;
        bottomHandleClosedX = drawerWidth - HANDLE_EDGE_GAP - CGRectGetWidth(handleFrame);
        self.handle.restingOriginX = 0;
        handleFrame.origin = CGPointMake(0, CGRectGetMaxY(normalCardFrame) + HANDLE_EDGE_GAP);
        bottomHandleFrame = handleFrame;
        self.handle.frame = handleFrame;
        CGFloat offset = scrollView.contentOffset.x;
        [self updateBottomHandleForOffset:offset progress:POOpenProgress(offset, panelTravel)];
        [scrollView bringSubviewToFront:handleScrollView];

        [self syncHorizontalQuickSwitchPresentationAnchor];
    }

    [self.handle refreshNubbedPositionAnimated:NO];
    [self storeHandlePosition];

    [UIView performWithoutAnimation:^{
        keyboardZoomContainer.transform = CGAffineTransformIdentity;
        handleScrollView.transform = CGAffineTransformIdentity;
        keyboardZoomContainer.frame = normalCardFrame;
        self->keyboardZoomBaseFrame = normalCardFrame;
        self.contentView.frame = keyboardZoomContainer.bounds;
        [self layoutCardCornersAndShadowForScale:1.0 animated:NO];
    }];
    [self updateCardShadowForOffset:scrollView.contentOffset.x];
    if (presentationSnapshotView && (!contextView || presentationSnapshotIsTargetPlaceholder ||
        POSystemMajorVersion() < 26)) {
        [self layoutPresentationSnapshotView];
    }
    if (contextView) {
        [self layoutContextView];
    }
    if (showingCantHost) {
        [self layoutCantHostView];
    }
    [[ContextHostManager sharedInstance] setWindowGeometry:windowGeometry forBundleId:pinnedBundleId];
    [self updateInteractionBackdropsAnimated:NO];
    [self reevaluateKeyboardZoomAnimated:NO];
    if (panelState == POPanelStateOpen &&
        self.quickSwitchTableView &&
        presentedQuickSwitchMenu == (UIView<POQuickSwitchMenuPresenting> *)self.quickSwitchTableView &&
        !self.quickSwitchTableView.hidden) {
        quickSwitchYieldActive = NO;
        [self applyQuickSwitchContentYieldIfNeededAnimated:NO];
    }

    return scrollGeometryChanged;
}

-(void)dismissTransientInteractionUI{
    if (handleVisualHandoffSnapshotView) {
        [self clearHandleVisualHandoff];
    }
    if (handlePanIntent == POHandlePanIntentVerticalCardMove) {
        handlePanIntent = POHandlePanIntentNone;
        panelVerticalMoveStartAnchorY = 0;
    }
    if (presentedQuickSwitchMenu) {
        [self dismissPresentedQuickSwitchMenuImmediately];
        return;
    }
    [self restoreQuickSwitchContentYieldIfNeededAnimated:NO];
    quickSwitchInteractionOverlayView.hidden = YES;
    [quickSwitchDragCoordinator cancelAnimated:NO];
    [self updateInteractionBackdropsAnimated:NO];
    [scrollView bringSubviewToFront:keyboardZoomContainer];
}

-(void)prepareForOrientationChange{
    if (!self.isViewLoaded) {
        return;
    }

    [self cancelPresentationHandoff];
    BOOL shouldBridgeIOS26Rotation = POCanBridgeRotation(
        POSystemMajorVersion(),
        panelState != POPanelStateClosed && panelState != POPanelStateClosing,
        contextView && !contextView.hidden && contextView.superview == self.contentView,
        presentationBundleId, hostSession.activeBundleId);
    if (shouldBridgeIOS26Rotation && rotationSnapshotFallbackArmed &&
        presentationSnapshotView.hidden && !rotationSnapshotActive) {
        [self clearPresentationSnapshot];
    }
    if (shouldBridgeIOS26Rotation && !presentationSnapshotView) {
        [self capturePresentationSnapshotForRotation:YES];
    }
    if (shouldBridgeIOS26Rotation && presentationSnapshotView &&
        !presentationSnapshotIsTargetPlaceholder) {
        [self prewarmRotationSnapshot];
    }
    if (shouldBridgeIOS26Rotation && presentationSnapshotView &&
        !presentationSnapshotIsTargetPlaceholder &&
        [presentationSnapshotBundleId isEqualToString:presentationBundleId]) {
        rotationSnapshotFallbackArmed = YES;
        if (rotationSnapshotActive) {
            presentationSnapshotView.userInteractionEnabled = NO;
            presentationSnapshotView.hidden = NO;
            [self layoutPresentationSnapshotView];
            [self.contentView bringSubviewToFront:presentationSnapshotView];
        }
    }

    keyboardZoomSuppressedForCurrentSession = NO;
    [self addKeyboardZoomSuspension:POKeyboardZoomSuspensionRotation];

    origOffset = nil;
    [self dismissTransientInteractionUI];
}

-(void)handleOrientationChange{
    if (!self.isViewLoaded) return;
    [self applyLayoutPreservingHandlePosition:YES];
    [self removeKeyboardZoomSuspension:POKeyboardZoomSuspensionRotation];
    [self reevaluateKeyboardZoomAnimated:NO];
    if (rotationSnapshotFallbackArmed && [presentationSnapshotBundleId isEqualToString:hostSession.activeBundleId] &&
        hostSession.state == POHostSessionStateLive && panelState == POPanelStateOpen) {
        [ContextHostManager.sharedInstance recoverIOS26HostedContentAfterOrientationChange];
    }
    if (presentationSnapshotView && !presentationSnapshotIsTargetPlaceholder &&
        [presentationSnapshotBundleId isEqualToString:hostSession.requestedBundleId]) {
        [self schedulePresentationSnapshotRetirementForBundleId:hostSession.requestedBundleId
                                                      generation:hostSession.currentGeneration];
    }
}

-(CGSize)canvasSizeForOrientation:(UIInterfaceOrientation)orientation{
    return POVisibleCanvas(windowGeometry, orientation);
}

-(CGSize)currentPresentationCanvasSize{
    return [self canvasSizeForOrientation:[self contextManagerPreferredHostedInterfaceOrientation:nil]];
}

-(CGSize)hostSessionPreferredSystemSceneStackSize:(POHostSessionController *)__unused controller{
    UIWindowScene *scene = self.view.window.windowScene;
    CGRect bounds = scene ? scene.coordinateSpace.bounds : UIScreen.mainScreen.bounds;
    if (CGRectIsEmpty(bounds)) {
        bounds = UIScreen.mainScreen.bounds;
    }

    UIInterfaceOrientation orientation = [[ContextHostManager sharedInstance] currentSystemInterfaceOrientation];
    if (!POIsConcreteInterfaceOrientation(orientation) && scene) {
        orientation = scene.interfaceOrientation;
    }
    CGFloat shortSide = MIN(CGRectGetWidth(bounds), CGRectGetHeight(bounds));
    CGFloat longSide = MAX(CGRectGetWidth(bounds), CGRectGetHeight(bounds));
    return UIInterfaceOrientationIsLandscape(orientation)
        ? CGSizeMake(longSide, shortSide)
        : CGSizeMake(shortSide, longSide);
}

-(UIInterfaceOrientation)contextManagerPreferredHostedInterfaceOrientation:(id)manager{
    ContextHostManager *hostManager = [manager isKindOfClass:[ContextHostManager class]]
        ? (ContextHostManager *)manager
        : [ContextHostManager sharedInstance];

    NSString *requestedBundleId = hostSession.requestedBundleId;
    NSString *activeBundleId = hostSession.activeBundleId;
    BOOL committedQuickSwitchTargetPending = pinnedBundleId.length > 0 &&
        activeBundleId.length > 0 &&
        [requestedBundleId isEqualToString:activeBundleId] &&
        ![pinnedBundleId isEqualToString:activeBundleId];
    NSString *hostingBundleId = committedQuickSwitchTargetPending
        ? pinnedBundleId
        : (requestedBundleId.length > 0 ? requestedBundleId : pinnedBundleId);

    return [self resolvedHostedOrientationForBundleId:hostingBundleId manager:hostManager];
}

-(BOOL)shouldAutorotate
{
    return YES;
}

-(UIInterfaceOrientationMask)supportedInterfaceOrientations{
    return UIInterfaceOrientationMaskAll;
}

-(void)viewWillTransitionToSize:(CGSize)size withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator{
    [super viewWillTransitionToSize:size withTransitionCoordinator:coordinator];
    [coordinator animateAlongsideTransition:nil completion:^(__unused id<UIViewControllerTransitionCoordinatorContext> context) {
        [self applyLayoutPreservingHandlePosition:YES];
    }];
}

-(void)keyboardWillShow:(NSNotification *)notification{
    if (![POApplicationHelper isEnabled]) return;
    [self avoidClosedHandleForKeyboardWillShow:notification];
    if (!keyboardZoomSupported || panelState == POPanelStateClosed) {
        return;
    }

    [self updateKeyboardAnimationFromNotification:notification];
    if (keyboardNotificationState != POKeyboardNotificationStateVisible) {
        keyboardZoomSuppressedForCurrentSession = NO;
    }
    keyboardNotificationState = POKeyboardNotificationStateVisible;
    keyboardHideAnimationInFlight = NO;
    [self reevaluateCardScaleAnimated:YES source:POCardScaleTransitionSourceKeyboard];
}

-(void)keyboardWillChangeFrame:(NSNotification *)notification{
    if (panelState == POPanelStateClosed) return;
    [self updateKeyboardAnimationFromNotification:notification];
    if (keyboardHideAnimationInFlight) {
        return;
    }
    BOOL frameVisible = [self keyboardFrameHasNonzeroSizeInNotification:notification];
    keyboardNotificationState = frameVisible
        ? POKeyboardNotificationStateVisible
        : POKeyboardNotificationStateHidden;
    keyboardHideAnimationInFlight = keyboardNotificationState != POKeyboardNotificationStateVisible;
    [self reevaluateCardScaleAnimated:YES source:POCardScaleTransitionSourceKeyboard];
}

-(void)keyboardWillHide:(NSNotification *)notification{
    if (keyboardZoomSupported && panelState != POPanelStateClosed) {
        [self updateKeyboardAnimationFromNotification:notification];
        keyboardNotificationState = POKeyboardNotificationStateHidden;
        keyboardHideAnimationInFlight = YES;
        [self reevaluateCardScaleAnimated:YES source:POCardScaleTransitionSourceKeyboard];
    }
    if ([[POApplicationHelper settings][@"keyboardAvoiding"] boolValue] && origOffset) {
        [handleScrollView setContentOffset:CGPointMake(0, [self clampedHandleOffset:origOffset.floatValue]) animated:YES];
        origOffset = nil;
    }
}

-(void)keyboardDidShow:(NSNotification *)notification{
    if (panelState == POPanelStateClosed) return;
    [self updateKeyboardAnimationFromNotification:notification];
    keyboardNotificationState = POKeyboardNotificationStateVisible;
    keyboardHideAnimationInFlight = NO;
    [self reevaluateCardScaleAnimated:NO source:POCardScaleTransitionSourceKeyboard];
}

-(void)keyboardDidChangeFrame:(NSNotification *)notification{
    if (hostedKeyboardLayerPresent) {
        [[ContextHostManager sharedInstance] updateViewportForKeyboardLayer:YES];
    }
    if (!keyboardZoomSupported || panelState == POPanelStateClosed) return;
    [self updateKeyboardAnimationFromNotification:notification];
    if (keyboardHideAnimationInFlight) {
        return;
    }
    BOOL frameVisible = [self keyboardFrameHasNonzeroSizeInNotification:notification];
    keyboardNotificationState = frameVisible
        ? POKeyboardNotificationStateVisible
        : POKeyboardNotificationStateHidden;
    [self reevaluateCardScaleAnimated:NO source:POCardScaleTransitionSourceKeyboard];
}

-(void)keyboardDidHide:(NSNotification *)notification{
    if (panelState == POPanelStateClosed) return;
    [self updateKeyboardAnimationFromNotification:notification];
    keyboardNotificationState = POKeyboardNotificationStateHidden;
    keyboardHideAnimationInFlight = NO;
    keyboardZoomSuppressedForCurrentSession = NO;
    [self reevaluateCardScaleAnimated:NO source:POCardScaleTransitionSourceKeyboard];
}

-(void)avoidClosedHandleForKeyboardWillShow:(NSNotification *)notification{
    if ([self isPanelActive] || ![[POApplicationHelper settings][@"keyboardAvoiding"] boolValue]) {
        return;
    }
    CGRect keyboardFrame = [[notification userInfo][UIKeyboardFrameEndUserInfoKey] CGRectValue];
    CGRect keyboardFrameInView = [self.view convertRect:keyboardFrame fromView:nil];
    CGRect handleInView = [handleScrollView convertRect:self.handle.frame toView:self.view];
    if (!CGRectIntersectsRect(handleInView, keyboardFrameInView)) {
        return;
    }
    CGFloat overlap = CGRectGetMaxY(handleInView) + HANDLE_EDGE_GAP - CGRectGetMinY(keyboardFrameInView);
    if (overlap > 0) {
        if (!origOffset) origOffset = @(handleScrollView.contentOffset.y);
        CGFloat adjustedOffset = [self clampedHandleOffset:handleScrollView.contentOffset.y + overlap];
        [handleScrollView setContentOffset:CGPointMake(0, adjustedOffset) animated:YES];
    }
}


-(void)commitPinnedBundleId:(NSString *)bundleId{
    if (bundleId.length == 0 ||
        ![POApplicationHelper isUserFacingApplicationBundleId:bundleId]) {
        return;
    }
    pinnedBundleId = bundleId;
    prefs_store(@"PullOverX", @"__lastPinnedBundleId", bundleId);
    [self refreshHandleIconIfNeeded];
}

-(BOOL)canOpenForExternalURL{
    return panelState == POPanelStateClosed && ![self isPanelTransitioning] &&
        !presentedQuickSwitchMenu && !scaledProgrammaticCloseAnimating;
}

-(void)pinAppWithBundleId:(NSString *)bundleId deferOpen:(BOOL)deferOpen{
    if (bundleId.length == 0 ||
        ![POApplicationHelper isUserFacingApplicationBundleId:bundleId]) {
        return;
    }

    BOOL hasVisibleLivePresentation = contextView && !contextView.hidden &&
        contextView.superview == self.contentView && presentationBundleId.length > 0;
    BOOL switchingVisibleTarget = panelState == POPanelStateOpen && hasVisibleLivePresentation &&
        ![hostSession.activeBundleId isEqualToString:bundleId];
    BOOL targetChanged = ![bundleId isEqualToString:pinnedBundleId];
    if (switchingVisibleTarget) {
        [self capturePresentationSnapshotForRotation:NO];
    }

    [self commitPinnedBundleId:bundleId];

    if (targetChanged) {
        [self applyLayoutPreservingHandlePosition:YES];
    }
    if (switchingVisibleTarget) {
        if (![self revealCachedPresentationSnapshotForBundleId:bundleId]) {
            [self showTargetTransitionPresentationForBundleId:bundleId];
        }
    }

    if (panelState == POPanelStateOpen) {
        [hostSession activateBundleId:bundleId];
        return;
    }

    if (!deferOpen) {
        [self open];
        return;
    }
    [hostSession prepareBundleId:bundleId];
    NSUInteger openGeneration = ++deferredOpenGeneration;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (openGeneration == self->deferredOpenGeneration &&
            self->panelState == POPanelStateClosed &&
            [self->pinnedBundleId isEqualToString:bundleId]) {
            [self open];
        }
    });
}

-(BOOL)beginExternalHostedApplication:(NSString *)bundleId deferOpen:(BOOL)deferOpen{
    if (!rl_on_tweak_thread() || bundleId.length == 0 ||
        ![POApplicationHelper isUserFacingApplicationBundleId:bundleId] ||
        [self isPanelTransitioning] || presentedQuickSwitchMenu ||
        scaledProgrammaticCloseAnimating ||
        [[POApplicationHelper frontMostBundleId] isEqualToString:bundleId]) {
        return NO;
    }
    [self pinAppWithBundleId:bundleId deferOpen:deferOpen];
    return [pinnedBundleId isEqualToString:bundleId];
}

-(BOOL)isExternallyHostedApplicationVisible:(NSString *)bundleId{
    return bundleId.length > 0 && [self isPanelFullyOpen] &&
        hostSession.state == POHostSessionStateLive &&
        [hostSession.activeBundleId isEqualToString:bundleId] &&
        [presentationBundleId isEqualToString:bundleId] &&
        contextView && !contextView.hidden &&
        contextView.superview == self.contentView;
}

-(void)open{
    if (pinnedBundleId.length == 0 || scaledProgrammaticCloseAnimating ||
        panelState == POPanelStateOpening || panelState == POPanelStateOpen) {
        return;
    }
    BOOL startedClosed = panelState == POPanelStateClosed;
    deferredOpenGeneration += 1;
    [self cancelAutoNubTimer];
    [self removeKeyboardZoomSuspension:POKeyboardZoomSuspensionClosing];
    [self beginSplitSessionIfNeeded];

    [self preparePanelForOpenPresentationIfNeeded];

    BOOL revealed = [self revealPresentationForBundleIdIfCompatible:pinnedBundleId];
    if (!revealed) {
        [self showTargetTransitionPresentationForBundleId:pinnedBundleId];
    }
    if (startedClosed) {
        pendingHostActivationBundleId = [pinnedBundleId copy];
    } else {
        pendingHostActivationBundleId = nil;
        [hostSession activateBundleId:pinnedBundleId];
    }
    [self snapPanelToOpenState:YES];
}

-(void)close{
    if (panelState == POPanelStateClosed || panelState == POPanelStateClosing) {
        return;
    }
    pendingHostActivationBundleId = nil;
    deferredOpenGeneration += 1;
    [self addKeyboardZoomSuspension:POKeyboardZoomSuspensionClosing];
    [self dismissPresentedQuickSwitchMenuImmediately];
    if ([self canUseDirectScaledProgrammaticCloseAnimation]) {
        [self performDirectScaledProgrammaticCloseAnimation];
    } else {
        [self snapPanelToOpenState:NO];
    }
}
     

#pragma mark - MHHandleDelegate

-(void)handle:(POHandle *)handle didReceiveTap:(UIGestureRecognizer *)recognizer{
    [self cancelAutoNubTimer];
    if ([self isPanelTransitioning] || scrollView.dragging || scrollView.decelerating) {
        return;
    }
    if (panelState == POPanelStateClosed) {
        if ([self isHandleActivationGuardActive]) {
            self.handle.isNubbed = NO;
            [self resetAutoNubTimerWithMinimumDelay:PO_HANDLE_GUARD_MINIMUM_REVEAL_DURATION];
            return;
        }
        [self open];
        return;
    }
    if (panelState == POPanelStateOpen && [self shouldHandleTapRestoreKeyboardZoom]) {
        [self restoreKeyboardZoomFromHandleTap];
        [self resetAutoNubTimer];
        return;
    }
    if (panelState == POPanelStateOpen) {
        [self close];
    }
}

-(void)handle:(POHandle *)handle didPanPanel:(UIPanGestureRecognizer *)recognizer{
    UIGestureRecognizerState state = recognizer.state;
    if (state == UIGestureRecognizerStateBegan) {
        handlePanIntent = POHandlePanIntentNone;
        handlePanStartedNubbed = self.handle.isNubbed;
        if ([self isPanelTransitioning]) {
            return;
        }

        CGPoint velocity = [recognizer velocityInView:self.view];
        BOOL verticalIntent = fabs(velocity.y) > fabs(velocity.x);
        if (verticalIntent) {
            if (![self canMovePortraitHostedLandscapeCardVertically]) {
                return;
            }
            CGFloat currentHandleY = [self currentHandleScreenY];
            if (!isfinite(currentHandleY)) {
                return;
            }
            handlePanIntent = POHandlePanIntentVerticalCardMove;
            portraitHostedLandscapeHandleAnchorY = currentHandleY;
            panelVerticalMoveStartAnchorY = currentHandleY;
            [self cancelAutoNubTimer];
            [self restoreKeyboardZoomImmediately];
            return;
        }

        handlePanIntent = [self horizontalHandlePanIntentForVelocityX:velocity.x];
        switch (handlePanIntent) {
            case POHandlePanIntentRevealHandle:
                [self cancelAutoNubTimer];
                self.handle.isNubbed = NO;
                return;

            case POHandlePanIntentNubHandle:
                [self cancelAutoNubTimer];
                self.handle.isNubbed = YES;
                return;

            case POHandlePanIntentOpenPanel:
                if ([self isHandleVisiblyNubbed]) {
                    self.handle.isNubbed = NO;
                }
                pendingOpenState = NO;
                [self beginSplitSessionIfNeeded];
                break;

            case POHandlePanIntentClosePanel:
                pendingOpenState = YES;
                break;

            case POHandlePanIntentNone:
            case POHandlePanIntentVerticalCardMove:
                return;
        }

        panelPanStartOffsetX = scrollView.contentOffset.x;
        [self removeKeyboardZoomSuspension:POKeyboardZoomSuspensionClosing];
        [self scrollViewWillBeginDragging:scrollView];
        return;
    }

    if (state == UIGestureRecognizerStateChanged) {
        if (handlePanIntent == POHandlePanIntentVerticalCardMove) {
            CGFloat translationY = [recognizer translationInView:self.view].y;
            [self applyPortraitHostedLandscapeVerticalHandleAnchorY:
                panelVerticalMoveStartAnchorY + translationY];
            return;
        }
        if (handlePanIntent != POHandlePanIntentOpenPanel &&
            handlePanIntent != POHandlePanIntentClosePanel) {
            return;
        }
        CGFloat translationX = [recognizer translationInView:self.view].x;
        CGFloat maximumOffset = [self maximumContentOffsetX];
        CGFloat nextOffset = MIN(MAX(0, panelPanStartOffsetX - translationX), maximumOffset);
        [scrollView setContentOffset:CGPointMake(nextOffset, 0) animated:NO];
        return;
    }

    if (state == UIGestureRecognizerStateEnded ||
        state == UIGestureRecognizerStateCancelled ||
        state == UIGestureRecognizerStateFailed) {
        if (handlePanIntent == POHandlePanIntentVerticalCardMove) {
            CGFloat translationY = [recognizer translationInView:self.view].y;
            [self applyPortraitHostedLandscapeVerticalHandleAnchorY:
                panelVerticalMoveStartAnchorY + translationY];
            handlePanIntent = POHandlePanIntentNone;
            [self resetAutoNubTimer];
            return;
        }
        if (handlePanIntent == POHandlePanIntentRevealHandle) {
            BOOL cancelled = state == UIGestureRecognizerStateCancelled ||
                state == UIGestureRecognizerStateFailed;
            handlePanIntent = POHandlePanIntentNone;
            if (cancelled) {
                self.handle.isNubbed = handlePanStartedNubbed;
            } else {
                [self resetAutoNubTimerWithMinimumDelay:PO_HANDLE_GUARD_MINIMUM_REVEAL_DURATION];
            }
            return;
        }
        if (handlePanIntent == POHandlePanIntentNubHandle) {
            if (state == UIGestureRecognizerStateCancelled ||
                state == UIGestureRecognizerStateFailed) {
                self.handle.isNubbed = handlePanStartedNubbed;
            }
            handlePanIntent = POHandlePanIntentNone;
            return;
        }
        if (handlePanIntent != POHandlePanIntentOpenPanel &&
            handlePanIntent != POHandlePanIntentClosePanel) {
            handlePanIntent = POHandlePanIntentNone;
            return;
        }

        if (state == UIGestureRecognizerStateCancelled ||
            state == UIGestureRecognizerStateFailed) {
            pendingOpenState = handlePanIntent == POHandlePanIntentClosePanel;
        } else {
            CGFloat maximumOffset = [self maximumContentOffsetX];
            CGFloat velocityX = [recognizer velocityInView:self.view].x;
            if (fabs(velocityX) > 120) {
                pendingOpenState = velocityX < 0;
            } else {
                pendingOpenState = scrollView.contentOffset.x >= maximumOffset / 2.0;
            }
        }
        handlePanIntent = POHandlePanIntentNone;
        [self scrollViewDidEndDragging:scrollView willDecelerate:NO];
    }
}

-(void)handle:(POHandle *)handle didLongPress:(UILongPressGestureRecognizer *)recognizer{
    UIGestureRecognizerState state = recognizer.state;
    if (state == UIGestureRecognizerStateBegan) {
        if (![self canBeginQuickSwitchSession]) {
            return;
        }

        POQuickSwitchLayoutMode candidateMode = [self currentQuickSwitchLayoutMode];
        POQuickSwitchLayoutMode selectedMode = (panelState == POPanelStateOpen)
            ? candidateMode
            : POQuickSwitchLayoutModeVerticalSide;
        [self cancelAutoNubTimer];

        if (selectedMode == POQuickSwitchLayoutModeVerticalSide && self.handle.isNubbed) {
            self.handle.isNubbed = NO;
        }

        UIView<POQuickSwitchMenuPresenting> *candidateMenu =
            [self quickSwitchMenuForLayoutMode:selectedMode];
        BOOL menuHandledGesture = [candidateMenu presentFromHandle:handle withRecognizer:recognizer state:state];
        if (!menuHandledGesture && selectedMode == POQuickSwitchLayoutModeHorizontalBottom) {
            selectedMode = POQuickSwitchLayoutModeVerticalSide;
            if (self.handle.isNubbed) {
                self.handle.isNubbed = NO;
            }
            candidateMenu = [self quickSwitchMenuForLayoutMode:selectedMode];
            menuHandledGesture = [candidateMenu presentFromHandle:handle withRecognizer:recognizer state:state];
        }
        if (!menuHandledGesture) {
            [self restoreQuickSwitchContentYieldIfNeededAnimated:NO];
            [scrollView bringSubviewToFront:keyboardZoomContainer];
            [quickSwitchDragCoordinator cancelAnimated:NO];
            [self resetAutoNubTimer];
        }
        return;
    }

    UIView<POQuickSwitchMenuPresenting> *presentingMenu = presentedQuickSwitchMenu;
    if (!presentingMenu) {
        return;
    }

    [presentingMenu presentFromHandle:handle withRecognizer:recognizer state:state];
}


#pragma mark - QuickSwitch

-(void)cancelQuickSwitchPrewarm{
    quickSwitchPrewarmGeneration += 1;
    quickSwitchPrewarmBundleId = nil;
}

-(void)quickSwitchTableView:(UIView<POQuickSwitchMenuPresenting> *)quickSwitchTableView didHoverBundleId:(NSString *)bundleId{
    [self cancelQuickSwitchPrewarm];
    if (panelState != POPanelStateOpen || bundleId.length == 0 ||
        [bundleId isEqualToString:hostSession.activeBundleId]) {
        return;
    }

    quickSwitchPrewarmBundleId = [bundleId copy];
    __weak UIView *presentingMenu = quickSwitchTableView;
    NSUInteger generation = quickSwitchPrewarmGeneration;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.08 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if (generation != self->quickSwitchPrewarmGeneration ||
            ![self->quickSwitchPrewarmBundleId isEqualToString:bundleId] ||
            self->panelState != POPanelStateOpen || !presentingMenu || presentingMenu != self->presentedQuickSwitchMenu) {
            return;
        }
        [self->hostSession prewarmBundleId:bundleId];
    });
}

-(void)quickSwitchTableViewDidClearHover:(UIView<POQuickSwitchMenuPresenting> *)quickSwitchTableView{
    [self cancelQuickSwitchPrewarm];
}

-(void)quickSwitchTableView:(UIView<POQuickSwitchMenuPresenting> *)quickSwitchTableView didSelectBundleId:(NSString *)bundleId{
    [self cancelQuickSwitchPrewarm];
    quickSwitchOpeningApp = YES;
    [self cancelAutoNubTimer];
    [self pinAppWithBundleId:bundleId deferOpen:YES];
}

-(void)applyQuickSwitchContentYieldIfNeededAnimated:(BOOL)animated{
    if (panelState != POPanelStateOpen || !self.quickSwitchTableView ||
        presentedQuickSwitchMenu != (UIView<POQuickSwitchMenuPresenting> *)self.quickSwitchTableView) {
        return;
    }

    CGRect menuInScroll = [self.quickSwitchTableView convertRect:self.quickSwitchTableView.bounds
                                                          toView:scrollView];
    CGRect baseContainerFrame = quickSwitchYieldActive ? quickSwitchSavedContainerFrame : keyboardZoomContainer.frame;

    CGRect containerFrame = baseContainerFrame;
    CGFloat gap = CONTENT_EDGE_GAP; // 5pt
    CGFloat menuMidX = CGRectGetMidX(menuInScroll);
    CGFloat contentMidX = CGRectGetMidX(containerFrame);
    BOOL menuIsLeftOfContent = menuMidX <= contentMidX;
    CGFloat deltaX = 0;

    if (menuIsLeftOfContent) {
        CGFloat desiredMinX = CGRectGetMaxX(menuInScroll) + gap;
        deltaX = desiredMinX - CGRectGetMinX(containerFrame);
    } else {
        CGFloat desiredMaxX = CGRectGetMinX(menuInScroll) - gap;
        deltaX = desiredMaxX - CGRectGetMaxX(containerFrame);
    }

    if (fabs(deltaX) <= 0.5) {
        if (quickSwitchYieldActive) {
            [self restoreQuickSwitchContentYieldIfNeededAnimated:animated];
        }
        return;
    }

    if (!quickSwitchYieldActive) {
        quickSwitchSavedContainerFrame = baseContainerFrame;
        quickSwitchYieldActive = YES;
    }

    containerFrame.origin.x += deltaX;
    CGFloat screenScale = UIScreen.mainScreen.scale;
    containerFrame.origin.x = round(containerFrame.origin.x * screenScale) / screenScale;

    void (^applyFrames)(void) = ^{
        self->keyboardZoomContainer.frame = containerFrame;
    };

    if (animated) {
        [UIView animateWithDuration:0.22
                              delay:0
                            options:(UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionBeginFromCurrentState)
                         animations:applyFrames
                         completion:nil];
    } else {
        applyFrames();
    }
}

-(void)restoreQuickSwitchContentYieldIfNeededAnimated:(BOOL)animated{
    if (!quickSwitchYieldActive) {
        return;
    }
    quickSwitchYieldActive = NO;
    CGRect containerFrame = CGRectIsEmpty(keyboardZoomBaseFrame)
        ? quickSwitchSavedContainerFrame
        : keyboardZoomBaseFrame;

    void (^applyFrames)(void) = ^{
        self->keyboardZoomContainer.frame = containerFrame;
    };

    if (animated) {
        [UIView animateWithDuration:0.22
                              delay:0
                            options:(UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionBeginFromCurrentState)
                         animations:applyFrames
                         completion:nil];
    } else {
        [keyboardZoomContainer.layer removeAllAnimations];
        [UIView performWithoutAnimation:applyFrames];
    }
}

-(void)beginQuickSwitchSessionForMenu:(UIView<POQuickSwitchMenuPresenting> *)menu{
    if (!menu || presentedQuickSwitchMenu) {
        if (menu && presentedQuickSwitchMenu && menu != presentedQuickSwitchMenu) {
            [menu dismissImmediately];
        }
        return;
    }

    presentedQuickSwitchMenu = menu;
    [self cancelQuickSwitchPrewarm];
    quickSwitchOpeningApp = NO;
    [quickSwitchBackdropView.layer removeAllAnimations];
    quickSwitchBackdropView.alpha = 0;
    quickSwitchInteractionOverlayView.hidden = NO;
    [self.view bringSubviewToFront:quickSwitchInteractionOverlayView];
    [quickSwitchDragCoordinator cancelAnimated:NO];
    self.handle.alpha = 0;
    [self updateInteractionBackdropsAnimated:YES];

    if ([self isHorizontalQuickSwitchMenu:menu]) {
        [quickSwitchInteractionOverlayView bringSubviewToFront:quickSwitchHorizontalBarView];
        return;
    }

    [scrollView bringSubviewToFront:handleScrollView];
    [handleScrollView insertSubview:self.handle belowSubview:self.quickSwitchTableView];
    [handleScrollView bringSubviewToFront:self.quickSwitchTableView];
    if (fabs([self resolvedCardScale] - 1.0) <= PO_CARD_SCALE_EPSILON) {
        [self applyQuickSwitchContentYieldIfNeededAnimated:YES];
    }
}

-(void)finishQuickSwitchSessionForMenu:(UIView<POQuickSwitchMenuPresenting> *)menu{
    if (!menu || menu != presentedQuickSwitchMenu) {
        return;
    }

    presentedQuickSwitchMenu = nil;
    [self cancelQuickSwitchPrewarm];
    [self restoreQuickSwitchContentYieldIfNeededAnimated:NO];
    [self hideQuickSwitchBackdropImmediately];
    quickSwitchInteractionOverlayView.hidden = YES;
    self.handle.alpha = 1;
    [self updateInteractionBackdropsAnimated:NO];
    [self reconcileCardChromeZOrder];
    [self reevaluateKeyboardZoomAnimated:NO];
    [quickSwitchDragCoordinator cancelAnimated:NO];
    if (quickSwitchOpeningApp) {
        if (panelState != POPanelStateClosed) {
            quickSwitchOpeningApp = NO;
            return;
        }
        NSUInteger menuGeneration = quickSwitchPrewarmGeneration;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
            if (menuGeneration != self->quickSwitchPrewarmGeneration) return;
            self->quickSwitchOpeningApp = NO;
            if (self->panelState == POPanelStateClosed) {
                [self resetAutoNubTimer];
            }
        });
        return;
    }
    [self resetAutoNubTimer];
}

-(void)dismissPresentedQuickSwitchMenuImmediately{
    if (!presentedQuickSwitchMenu) {
        return;
    }
    [presentedQuickSwitchMenu dismissImmediately];
}

-(void)hideQuickSwitchBackdropImmediately{
    if (!quickSwitchBackdropView) {
        return;
    }
    [quickSwitchBackdropView.layer removeAllAnimations];
    quickSwitchBackdropView.alpha = 0;
}

-(void)quickSwitchTableViewWillAppear:(UIView<POQuickSwitchMenuPresenting> *)quickSwitchTableView{
    [self beginQuickSwitchSessionForMenu:quickSwitchTableView];
}

-(void)quickSwitchTableView:(UIView<POQuickSwitchMenuPresenting> *)quickSwitchTableView draggingBundleId:(NSString *)bundleId withPoint:(CGPoint)point{
    [quickSwitchDragCoordinator updateDraggingBundleId:bundleId
                                             fromMenu:quickSwitchTableView
                                              atPoint:point
                                      allowsMirroring:![self isHorizontalQuickSwitchMenu:quickSwitchTableView]];
}

-(void)quickSwitchTableView:(UIView<POQuickSwitchMenuPresenting> *)quickSwitchTableView didDropBundleId:(NSString *)bundleId atPoint:(CGPoint)point{
    [self cancelQuickSwitchPrewarm];
    POQuickSwitchDropAction action = [quickSwitchDragCoordinator finishDraggingFromView:quickSwitchTableView atPoint:point];
    quickSwitchOpeningApp = action == POQuickSwitchDropOpen;
    if (action == POQuickSwitchDropSwitchSide) {
        [self commitMirrorSideSwitch];
    } else if (quickSwitchOpeningApp) {
        [self cancelAutoNubTimer];
        NSUInteger generation = deferredOpenGeneration;
        dispatch_async(dispatch_get_main_queue(), ^{
            if (generation == self->deferredOpenGeneration && [POApplicationHelper isEnabled]) {
                [self openApplicationExternallyFromQuickSwitch:bundleId];
            }
        });
    }
}

-(void)routeExternalApplicationInsidePullOver:(NSString *)bundleId{
    if (bundleId.length == 0 || [bundleId isEqualToString:pinnedBundleId] ||
        ![POApplicationHelper isUserFacingApplicationBundleId:bundleId]) {
        return;
    }

    BOOL sourcePresentationVisible = contextView && !contextView.hidden &&
        contextView.superview == self.contentView &&
        [presentationBundleId isEqualToString:pinnedBundleId] &&
        [hostSession.activeBundleId isEqualToString:pinnedBundleId];
    if (!sourcePresentationVisible) {
        [self showTargetTransitionPresentationForBundleId:bundleId];
    }

    [hostSession activateBundleId:bundleId];
}

-(void)prepareForNativeApplicationTakeover:(NSString *)bundleId{
    if (bundleId.length == 0) {
        return;
    }

    NSString *activeHostedBundleId = [ContextHostManager activeHostedBundleId];
    BOOL targetIsCurrentHostedApp = activeHostedBundleId.length > 0 &&
        [activeHostedBundleId isEqualToString:bundleId];
    if (targetIsCurrentHostedApp) {
        [self closeAndReleaseForNativeTakeover:YES];
        [self resetAutoNubTimer];
        return;
    }

    deferredOpenGeneration += 1;
    pendingHostActivationBundleId = nil;
    [[POSplitSessionController sharedInstance] end];
    [self cancelQuickSwitchPrewarm];

    BOOL panelHasVisibleTransaction = panelState != POPanelStateClosed;
    if (panelHasVisibleTransaction) {
        [self cancelAutoNubTimer];
        [self addKeyboardZoomSuspension:POKeyboardZoomSuspensionClosing];
        [self restoreQuickSwitchContentYieldIfNeededAnimated:NO];

        [quickSwitchDragCoordinator cancelAnimated:NO];

        if (panelState != POPanelStateClosing) {
            [self snapPanelToOpenState:NO];
            [self capturePresentationSnapshotForRotation:NO];
        }
        [self hidePresentationContainer];
        [self updateCardShadowForOffset:0];
    }

    if (activeHostedBundleId.length == 0) {
        return;
    }

    [hostSession releaseActiveSessionPreservingPresentation];
    [self detachHostedPresentation];
}

-(void)openApplicationExternallyFromQuickSwitch:(NSString *)bundleId{
    if (bundleId.length == 0) {
        quickSwitchOpeningApp = NO;
        return;
    }

    [self prepareForNativeApplicationTakeover:bundleId];
    [[UIApplication sharedApplication] launchApplicationWithIdentifier:bundleId suspended:NO];
}

-(void)draggingDidEnterBoundsOfQuickSwitchTableView:(UIView<POQuickSwitchMenuPresenting> *)quickSwitchTableView{
    [quickSwitchDragCoordinator cancelAnimated:YES];
}

-(void)commitMirrorSideSwitch{
    BOOL leftHanded = rl_pref_bool("PullOverX", "leftHanded");
    prefs_set(@"PullOverX", @"leftHanded", @(!leftHanded));
    [POApplicationHelper reloadSettings];
    SEL applySelector = NSSelectorFromString(@"applyLeftHanded:animated:");
    id hostWindow = self.view.window;
    if ([hostWindow respondsToSelector:applySelector]) {
        ((void (*)(id, SEL, BOOL, BOOL))objc_msgSend)(hostWindow, applySelector, !leftHanded, YES);
    }
    [self applyCurrentSettings];
}

-(void)quickSwitchTableViewDidDisappear:(UIView<POQuickSwitchMenuPresenting> *)quickSwitchTableView{
    [self finishQuickSwitchSessionForMenu:quickSwitchTableView];
}



#pragma mark - UIScrollViewDelegate

-(void)scrollViewWillEndDragging:(UIScrollView *)sv
                     withVelocity:(CGPoint)velocity
              targetContentOffset:(inout CGPoint *)targetContentOffset{
    if (sv != scrollView) {
        return;
    }

    CGFloat maximumOffset = [self maximumContentOffsetX];
    if (maximumOffset <= 0) {
        targetContentOffset->x = 0;
        targetContentOffset->y = 0;
        return;
    }

    CGFloat projectedOffset = MIN(MAX(0, targetContentOffset->x), maximumOffset);
    BOOL shouldOpen = velocity.x > 0.15 ||
        (velocity.x >= -0.15 && projectedOffset >= maximumOffset / 2.0);
    pendingOpenState = shouldOpen;
    targetContentOffset->x = sv.contentOffset.x;
    targetContentOffset->y = 0;
}

-(void)scrollViewWillBeginDragging:(UIScrollView *)sv{
    if (sv == handleScrollView) handleIslandAdjustment = 0;
    if (sv == scrollView || sv == handleScrollView) {
        [self cancelAutoNubTimer];
    }
    if (sv == scrollView) {
        deferredOpenGeneration++;
        BOOL startedClosed = panelState == POPanelStateClosed &&
            fabs(scrollView.contentOffset.x) <= CLOSED_CONTENT_OFFSET_EPSILON;
        BOOL interruptedClosing = panelState == POPanelStateClosing;
        interactiveHostIntentIssued = !startedClosed;
        interactiveHostResumeRequired = interruptedClosing;
        POQuickSwitchLayoutMode previousLayoutMode = [self currentQuickSwitchLayoutMode];
        UIView *handleHandoffSnapshot = nil;
        if (startedClosed &&
            [self shouldUsePortraitHostedLandscapeOptimizationForOrientation:
                [self resolvedCardLayoutOrientation]]) {
            handleHandoffSnapshot = [self beginHandleVisualHandoffSnapshot];
        }
        panelState = POPanelStateInteractive;
        if (previousLayoutMode != [self currentQuickSwitchLayoutMode]) {
            [self applyLayoutPreservingHandlePosition:YES];
        }
        if (handleHandoffSnapshot) {
            [self completeHandleVisualHandoffFromSnapshot:handleHandoffSnapshot];
        }
        [self addKeyboardZoomSuspension:POKeyboardZoomSuspensionDragging];
        scrollSnapAnimationInProgress = NO;
    }
}

-(void)finishHandleDrag{
    [self setRestingHandleOffset:handleScrollView.contentOffset.y];
    [self storeHandlePosition];
    [self resetAutoNubTimer];
}

-(void)scrollViewDidEndDragging:(UIScrollView *)sv willDecelerate:(BOOL)decelerate{
    if (sv == handleScrollView) {
        if (!decelerate) [self finishHandleDrag];
        return;
    }
    if (sv != scrollView) {
        return;
    }
    if (pendingOpenState) {
        if (interactiveHostResumeRequired) {
            interactiveHostIntentIssued = NO;
        }
        [self issueInteractiveHostIntentIfNeeded];
    }
    interactiveHostResumeRequired = NO;
    [self snapPanelToOpenState:pendingOpenState];
    [self scheduleFinishPanelDragZoomIfIdle];
}

-(void)scrollViewDidEndDecelerating:(UIScrollView *)sv{
    if (sv == handleScrollView) {
        [self finishHandleDrag];
        return;
    }
    if (sv != scrollView) {
        return;
    }
    if (!pendingOpenState && [self isPanelFullyClosedAndIdle]) {
        [self storeHandlePosition];
        [self resetAutoNubTimer];
    }
    [self scheduleFinishPanelDragZoomIfIdle];
}

-(void)scrollViewDidEndScrollingAnimation:(UIScrollView *)sv{
    if (sv != scrollView || layingOutPanel || scaledProgrammaticCloseAnimating) return;
    if (!scrollSnapAnimationInProgress) {
        [self scheduleFinishPanelDragZoomIfIdle];
        return;
    }

    CGFloat targetOffset = pendingOpenState ? [self maximumContentOffsetX] : 0;
    CGPoint offset = sv.contentOffset;
    if (fabs(offset.x - targetOffset) <= CLOSED_CONTENT_OFFSET_EPSILON &&
        fabs(offset.y) <= CLOSED_CONTENT_OFFSET_EPSILON) {
        [self finishPanelSnapToOpenState:pendingOpenState];
        return;
    }
    NSUInteger generation = snapGeneration;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, 34 * NSEC_PER_MSEC), dispatch_get_main_queue(), ^{
        if (generation != self->snapGeneration || !self->scrollSnapAnimationInProgress ||
            self->scaledProgrammaticCloseAnimating || self->handlePanIntent != POHandlePanIntentNone ||
            !CGPointEqualToPoint(offset, self->scrollView.contentOffset)) return;
        [self snapPanelToOpenState:self->pendingOpenState];
    });
}

-(void)scrollViewDidScroll:(UIScrollView *)sv{
    if (sv != scrollView || layingOutPanel || scaledProgrammaticCloseAnimating) return;
    CGRect viewport = sv.bounds;
    CGFloat offset = viewport.origin.x;
    CGFloat progress = POOpenProgress(offset, panelTravel);
    if (self.handle.layoutMode == POHandleLayoutModeLandscapeFixedBottomLeft) {
        [self updateBottomHandleForOffset:offset progress:progress];
    }
    POInteractionMode mode = [self currentInteractionMode];
    if (mode == POInteractionModeDrawerModal) {
        panelBackdropView.alpha = 0.5 * progress;
    } else if (mode == POInteractionModeQuickSwitchModal) {
        quickSwitchBackdropView.frame = viewport;
    }
    [self updateCardShadowForOffset:offset];

    if (scrollSnapAnimationInProgress && panelState == POPanelStateClosing &&
        fabs(offset) <= CLOSED_CONTENT_OFFSET_EPSILON && fabs(viewport.origin.y) <= CLOSED_CONTENT_OFFSET_EPSILON &&
        !sv.dragging && !sv.decelerating) {
        [self finishPanelSnapToOpenState:NO];
    } else if (panelState == POPanelStateInteractive && !interactiveHostIntentIssued && offset > 0.5) {
        [self issueInteractiveHostIntentIfNeeded];
    }
}

-(void)cancelAutoNubTimer{
    autoNubGeneration++;
}

-(void)resetAutoNubTimer{
    [self resetAutoNubTimerWithMinimumDelay:0];
}

-(void)resetAutoNubTimerWithMinimumDelay:(NSTimeInterval)minimumDelay{
    [self cancelAutoNubTimer];
    if ([self isPanelActive] || presentedQuickSwitchMenu || ![POApplicationHelper isEnabled] ||
        ![[POApplicationHelper settings][@"autoNub"] boolValue] || self.handle.isNubbed) {
        return;
    }

    NSTimeInterval configuredDelay = MAX(0, [[POApplicationHelper settings][@"autoNub-time"] doubleValue]);
    NSTimeInterval delay = MAX(configuredDelay, minimumDelay);
    NSUInteger generation = autoNubGeneration;
    __weak typeof(self) weakSelf = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        __strong typeof(weakSelf) owner = weakSelf;
        if (!owner || generation != owner->autoNubGeneration || owner.isPanelActive ||
            owner->presentedQuickSwitchMenu || owner.handle.isNubbed || ![POApplicationHelper isEnabled] ||
            ![[POApplicationHelper settings][@"autoNub"] boolValue]) return;
        UIView *root = owner.viewIfLoaded;
        if (!root.window.userInteractionEnabled || root.alpha <= 0.01 || generation != owner->autoNubGeneration) return;
        owner.handle.isNubbed = YES;
    });
}

-(UIInterfaceOrientation)presentationOrientationInCard:(UIInterfaceOrientation)sourceOrientation{
    UIInterfaceOrientation card = [self resolvedCardLayoutOrientation];
    if (POIsConcreteInterfaceOrientation(sourceOrientation) &&
        UIInterfaceOrientationIsLandscape(sourceOrientation) == UIInterfaceOrientationIsLandscape(card)) {
        return sourceOrientation;
    }
    return card;
}

// 直接设置最终几何，避免托管内容先还原再缩放。
static void POApplySurfacePlacement(UIView *surface, CGSize canvas, POSurfacePlacement placement) {
    CGRect bounds = (CGRect){CGPointZero, canvas};
    BOOL resize = !CGRectEqualToRect(surface.bounds, bounds);
    BOOL move = !CGPointEqualToPoint(surface.center, placement.center);
    BOOL transform = !CGAffineTransformEqualToTransform(surface.transform, placement.transform);
    if (!resize && !move && !transform) return;
    [UIView performWithoutAnimation:^{
        if (resize) surface.bounds = bounds;
        if (move) surface.center = placement.center;
        if (transform) surface.transform = placement.transform;
    }];
}

-(void)layoutExternalSceneStack{
    if (!externalSceneStack || externalSceneStack.superview != self.contentView) {
        return;
    }

    UIInterfaceOrientation appOrientation = POIsConcreteInterfaceOrientation(presentationSourceOrientation)
        ? presentationSourceOrientation : [self contextManagerPreferredHostedInterfaceOrientation:nil];
    UIInterfaceOrientation targetOrientation = [self presentationOrientationInCard:appOrientation];
    CGSize sourceCanvas = hostedKeyboardLayerPresent
        ? externalSceneStack.bounds.size
        : [self hostSessionPreferredSystemSceneStackSize:hostSession];
    if (sourceCanvas.width <= 0 || sourceCanvas.height <= 0) {
        sourceCanvas = externalSceneStack.bounds.size;
    }
    if (sourceCanvas.width <= 0 || sourceCanvas.height <= 0) {
        return;
    }

    UIInterfaceOrientation sourceOrientation = appOrientation;
    if (!hostedKeyboardLayerPresent) {
        sourceOrientation = [[ContextHostManager sharedInstance] currentSystemInterfaceOrientation];
        if (!POIsConcreteInterfaceOrientation(sourceOrientation)) {
            sourceOrientation = self.view.window.windowScene.interfaceOrientation;
        }
        if (!POIsConcreteInterfaceOrientation(sourceOrientation)) {
            sourceOrientation = sourceCanvas.width > sourceCanvas.height
                ? UIInterfaceOrientationLandscapeLeft
                : UIInterfaceOrientationPortrait;
        }
    }
    if (!POIsConcreteInterfaceOrientation(sourceOrientation)) {
        sourceOrientation = targetOrientation;
    }
    POSurfacePlacement placement = POPlaceSurface(self.contentView.bounds, sourceCanvas, sourceOrientation,
        targetOrientation, CGSizeZero, UIEdgeInsetsZero, [[POApplicationHelper settings][@"leftHanded"] boolValue]);
    POApplySurfacePlacement(externalSceneStack, sourceCanvas, placement);
}

-(void)layoutContextView{
    if (!contextView) {
        return;
    }

    BOOL wasAlreadyAttached = contextView.superview == self.contentView;
    if (!wasAlreadyAttached) {
        [self.contentView addSubview:contextView];
    }

    UIInterfaceOrientation sourceOrientation = POIsConcreteInterfaceOrientation(presentationSourceOrientation)
        ? presentationSourceOrientation : presentationOrientation;
    UIInterfaceOrientation targetOrientation = [self presentationOrientationInCard:sourceOrientation];

    CGSize sourceCanvas = presentationSourceCanvasSize;
    if (sourceCanvas.width <= 0 || sourceCanvas.height <= 0) {
        sourceCanvas = contextView.bounds.size;
    }
    if (sourceCanvas.width <= 0 || sourceCanvas.height <= 0) {
        sourceCanvas = [self canvasSizeForOrientation:sourceOrientation];
    }

    POSurfacePlacement placement = POPlaceSurface(self.contentView.bounds, sourceCanvas, sourceOrientation,
        targetOrientation, windowGeometry.portraitViewport, [ContextHostManager sharedInstance].portraitViewportInsets,
        [[POApplicationHelper settings][@"leftHanded"] boolValue]);
    POApplySurfacePlacement(contextView, sourceCanvas, placement);
    if (CGSizeEqualToSize([ContextHostManager.sharedInstance publishedSourceCanvasSizeForScene:presentationSceneIdentity],
                          CGSizeZero)) {
        CGRect surfaceBounds = (CGRect){CGPointZero, sourceCanvas};
        for (UIView *v in contextView.subviews) {
            v.frame = surfaceBounds;
            v.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
        }
    }
    [self layoutExternalSceneStack];

    if (!wasAlreadyAttached) {
        [UIView animateWithDuration:0.3 animations:^{
            self->contextView.alpha = 1;
        }];
    }

    if (POSystemMajorVersion() >= 26 &&
        presentationSnapshotView && !presentationSnapshotIsTargetPlaceholder) {
        [self layoutPresentationSnapshotView];
    }
}

-(void)cleanUpSubviews{
    keyboardNotificationState = POKeyboardNotificationStateUnknown;
    hostedKeyboardLayerPresent = NO;
    keyboardHideAnimationInFlight = NO;
    keyboardStateHostGeneration = 0;
    keyboardZoomSuppressedForCurrentSession = NO;
    [self restoreKeyboardZoomImmediately];
    [self detachHostedPresentation];
    for (UIView *v in self.contentView.subviews) {
        if (v == cantHostCanvas) {
            cantHostCanvas = nil;
            cantHostIconView = nil;
            cantHostLabel = nil;
        }
        [v removeFromSuperview];
    }
    [self clearPresentationSnapshot];
}

-(void)forceCloseAndReleaseImmediately{
    [self closeAndReleaseForNativeTakeover:NO];
}

-(void)closeAndReleaseForNativeTakeover:(BOOL)takeover{
    deferredOpenGeneration += 1;
    pendingHostActivationBundleId = nil;
    [self cancelPresentationHandoff];
    [self cancelAutoNubTimer];
    keyboardZoomGeneration++;
    snapGeneration++;
    handleIconRefreshGeneration++;
    scrollSnapAnimationInProgress = NO;
    scaledProgrammaticCloseAnimating = NO;
    scaledProgrammaticCloseNeedsLayout = NO;
    [keyboardZoomContainer.layer removeAllAnimations];
    [handleScrollView.layer removeAllAnimations];
    handlePanIntent = POHandlePanIntentNone;
    pendingOpenState = NO;
    interactiveHostIntentIssued = NO;
    interactiveHostResumeRequired = NO;
    quickSwitchOpeningApp = NO;
    POQuickSwitchLayoutMode previousLayoutMode = [self currentQuickSwitchLayoutMode];
    CGFloat inheritedHandleScreenY = NAN;
    if (previousLayoutMode == POQuickSwitchLayoutModeHorizontalBottom) {
        CGRect handleInView = [handleScrollView convertRect:self.handle.frame toView:self.view];
        if (!CGRectIsEmpty(handleInView) && isfinite(CGRectGetMinY(handleInView))) {
            inheritedHandleScreenY = CGRectGetMinY(handleInView);
        }
    }
    panelState = POPanelStateClosed;
    [scrollView setContentOffset:CGPointZero animated:NO];
    if (previousLayoutMode != [self currentQuickSwitchLayoutMode]) {
        [self applyLayoutPreservingHandlePosition:YES];
        [self inheritVerticalHandleScreenY:inheritedHandleScreenY];
        [self storeHandlePosition];
    }
    [self updateCardShadowForOffset:0];
    [self dismissTransientInteractionUI];
    showingCantHost = NO;
    if (origOffset && handleScrollView) {
        [handleScrollView setContentOffset:CGPointMake(0, [self clampedHandleOffset:origOffset.floatValue]) animated:NO];
        if (self.handle) {
            [self storeHandlePosition];
        }
    }
    origOffset = nil;
    keyboardNotificationState = POKeyboardNotificationStateUnknown;
    hostedKeyboardLayerPresent = NO;
    keyboardHideAnimationInFlight = NO;
    keyboardStateHostGeneration = 0;
    keyboardZoomSuppressedForCurrentSession = NO;
    keyboardZoomSuspensionReasons = POKeyboardZoomSuspensionNone;
    [self hidePresentationContainer];
    [[POSplitSessionController sharedInstance] end];
    if (takeover) {
        NSString *target = hostSession.activeBundleId;
        if (target.length) {
            [presentationSnapshotCache removeObjectForKey:target];
            [presentationSnapshotCacheOrder removeObject:target];
        }
        [hostSession releaseActiveSessionForExternalTakeoverPreservingPresentation];
    } else {
        [hostSession invalidate];
        [self purgeCachedSnapshots:nil];
    }
    [self cancelQuickSwitchPrewarm];
    [self cancelAutoNubTimer];
    [self cleanUpSubviews];
    [self updateInteractionBackdropsAnimated:NO];
}

-(void)showCantHostViewForFrontmostApp:(BOOL)frontmost{
    showingCantHost = YES;

    if (!rl_on_tweak_thread()) {
        dispatch_async(dispatch_get_main_queue(), ^{
            [self showCantHostViewForFrontmostApp:frontmost];
        });
        return;
    }

    if (!cantHostCanvas) {
        cantHostCanvas = [[UIView alloc] initWithFrame:CGRectZero];
        cantHostCanvas.backgroundColor = [UIColor clearColor];
        [self.contentView addSubview:cantHostCanvas];

        UIImageConfiguration *config = [UIImageSymbolConfiguration configurationWithPointSize:96 weight:UIImageSymbolWeightRegular];
        UIImage *scannerImage = [UIImage systemImageNamed:@"scanner" withConfiguration:config]
            ?: [UIImage systemImageNamed:@"scanner.fill" withConfiguration:config];
        cantHostIconView = [[UIImageView alloc] initWithImage:scannerImage];
        cantHostIconView.contentMode = UIViewContentModeScaleAspectFit;
        cantHostIconView.tintColor = [UIColor labelColor];
        [cantHostIconView sizeToFit];
        [cantHostCanvas addSubview:cantHostIconView];

        cantHostLabel = [[UILabel alloc] initWithFrame:CGRectZero];
        cantHostLabel.numberOfLines = 0;
        cantHostLabel.lineBreakMode = NSLineBreakByWordWrapping;
        cantHostLabel.textAlignment = NSTextAlignmentCenter;
        cantHostLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightMedium];
        cantHostLabel.textColor = [UIColor labelColor];
        [cantHostCanvas addSubview:cantHostLabel];
    }
    NSString *message = frontmost ? @"The current app is already open and can't be shown." : @"The app could not be opened.";
    cantHostLabel.text = POLocalizedString(message, @"Tweak");
    cantHostCanvas.hidden = NO;
    [self.contentView bringSubviewToFront:cantHostCanvas];
    [self layoutCantHostView];
}

-(void)layoutCantHostView{
    if (!cantHostCanvas || !cantHostIconView || !cantHostLabel) {
        return;
    }

    cantHostCanvas.transform = CGAffineTransformScale(CGAffineTransformIdentity, scale, scale);
    if ([[POApplicationHelper settings][@"leftHanded"] boolValue]){
        cantHostCanvas.transform = CGAffineTransformConcat(cantHostCanvas.transform, CGAffineTransformMakeScale(-1.0, 1.0));
    }
    CGRect canvasFrame = cantHostCanvas.frame;
    canvasFrame.origin = CGPointZero;
    canvasFrame.size = self.contentView.bounds.size;
    cantHostCanvas.frame = canvasFrame;

    CGSize canvas = cantHostCanvas.bounds.size;
    CGFloat textWidth = MAX(0, canvas.width - 32);
    CGFloat textHeight = MAX(30, ceil([cantHostLabel sizeThatFits:CGSizeMake(textWidth, CGFLOAT_MAX)].height));
    CGFloat halfIcon = CGRectGetHeight(cantHostIconView.bounds) / 2;
    CGFloat textY = MIN(canvas.height / 2 - 40 + halfIcon + 17, canvas.height - 16 - textHeight);
    cantHostIconView.center = CGPointMake(canvas.width / 2, textY - 17 - halfIcon);
    cantHostLabel.frame = CGRectMake(16, textY, textWidth, textHeight);
}

#pragma mark - POHostSessionControllerDelegate

-(void)hostSessionController:(POHostSessionController *)controller
hostedPresentationContentDidBecomeUnavailableForBundleId:(NSString *)bundleId
                    generation:(NSUInteger)generation{
    if (POSystemMajorVersion() < 26 ||
        controller != hostSession || generation != controller.currentGeneration ||
        ![bundleId isEqualToString:controller.requestedBundleId] ||
        panelState == POPanelStateClosed || panelState == POPanelStateClosing ||
        !rotationSnapshotFallbackArmed ||
        !presentationSnapshotView ||
        ![presentationSnapshotBundleId isEqualToString:bundleId]) {
        return;
    }
    [self cancelPresentationHandoff];
    [self showRotationSnapshotFallback];
    [self schedulePresentationSnapshotRetirementForBundleId:bundleId generation:generation];
}

-(POWindowGeometry)windowGeometryForBundleId:(NSString *)bundleId{
    UIInterfaceOrientation orientation = [[ContextHostManager sharedInstance] preferredHostedInterfaceOrientationForBundleId:bundleId];
    NSString *ratio = [POApplicationHelper supportsLandscapeWindowRatio] ? [POApplicationHelper settings][@"landscapeWindowRatio"] : nil;
    return POWindowGeometryMake(self.view.bounds.size, UIScreen.mainScreen.bounds.size, orientation, ratio);
}

-(UIInterfaceOrientation)hostSessionPreferredHostedInterfaceOrientation:(POHostSessionController *)controller{
    return [self contextManagerPreferredHostedInterfaceOrientation:nil];
}

-(void)hostSessionController:(POHostSessionController *)controller
             didPublishScene:(FBScene *)scene
                 sceneStack:(UIView *)sceneStack
                   bundleId:(NSString *)bundleId
                 generation:(NSUInteger)generation{
    if (controller != hostSession || !sceneStack || generation != controller.currentGeneration ||
        ![bundleId isEqualToString:controller.requestedBundleId]) {
        if (sceneStack && sceneStack != contextView) {
            [[ContextHostManager sharedInstance] invalidateIOS26PresentationContainersInSceneStack:sceneStack];
        }
        return;
    }
    if (![bundleId isEqualToString:pinnedBundleId]) {
        [self commitPinnedBundleId:bundleId];
    }

    ContextHostManager *manager = ContextHostManager.sharedInstance;
    UIInterfaceOrientation publishedSourceOrientation = [manager publishedSourceOrientationForScene:scene];
    CGSize publishedSourceCanvas = [manager publishedSourceCanvasSizeForScene:scene];
    if (keyboardStateHostGeneration == generation && presentationSceneIdentity == scene &&
        contextView == sceneStack && [presentationBundleId isEqualToString:bundleId] &&
        !presentationSnapshotView && !showingCantHost &&
        presentationSourceOrientation == publishedSourceOrientation &&
        CGSizeEqualToSize(presentationSourceCanvasSize, publishedSourceCanvas) &&
        presentationOrientation == manager.hostedInterfaceOrientation &&
        contextView.superview == self.contentView && !contextView.hidden && contextView.alpha == 1) return;

    if (keyboardStateHostGeneration != generation || presentationSceneIdentity != scene) {
        [self cancelPresentationHandoff];
        [externalSceneStack removeFromSuperview];
        externalSceneStack = nil;
        keyboardStateHostGeneration = generation;
        keyboardNotificationState = POKeyboardNotificationStateUnknown;
        hostedKeyboardLayerPresent = NO;
        keyboardHideAnimationInFlight = NO;
        keyboardZoomSuppressedForCurrentSession = NO;
    }

    UIInterfaceOrientation currentHostedOrientation = [self contextManagerPreferredHostedInterfaceOrientation:nil];
    UIView *previousContextView = contextView;
    UIView *previousCantHostCanvas = cantHostCanvas;
    BOOL replacingVisibleMainStack = previousContextView && previousContextView != sceneStack &&
        previousContextView.superview == self.contentView && !previousContextView.hidden &&
        !presentationSnapshotView && panelState != POPanelStateClosed;
    BOOL updatingKeyboard = presentationSceneIdentity == scene &&
        (keyboardNotificationState == POKeyboardNotificationStateVisible || keyboardHideAnimationInFlight);
    if (replacingVisibleMainStack && !updatingKeyboard && presentationOrientation == currentHostedOrientation) {
        [self capturePresentationSnapshotForRotation:NO];
        if (presentationSnapshotView) {
            presentationSnapshotView.hidden = NO;
        }
    }
    if (POIsConcreteInterfaceOrientation(publishedSourceOrientation) &&
        publishedSourceCanvas.width > 0 && publishedSourceCanvas.height > 0) {
        presentationSourceOrientation = publishedSourceOrientation;
        presentationSourceCanvasSize = publishedSourceCanvas;
    } else if (presentationSceneIdentity != scene || ![presentationBundleId isEqualToString:bundleId] ||
               presentationSourceCanvasSize.width <= 0 || presentationSourceCanvasSize.height <= 0 ||
               !POIsConcreteInterfaceOrientation(presentationSourceOrientation)) {
        UIInterfaceOrientation sourceOrientation =
            [manager preferredHostedInterfaceOrientationForBundleId:bundleId];
        if (!POIsConcreteInterfaceOrientation(sourceOrientation)) {
            sourceOrientation = currentHostedOrientation;
        }
        presentationSourceCanvasSize = sceneStack.bounds.size;
        presentationSourceOrientation = sourceOrientation;
    }

    presentationBundleId = [bundleId copy];
    presentationSceneIdentity = scene;
    presentationCanvasSize = [self currentPresentationCanvasSize];
    presentationOrientation = currentHostedOrientation;

    contextView = sceneStack;
    sceneStack.hidden = NO;
    sceneStack.alpha = 1;

    UIInterfaceOrientation preferredCardOrientation = [self preferredCardLayoutOrientation];
    BOOL layoutCategoryMismatch = !POIsConcreteInterfaceOrientation(windowGeometry.cardOrientation) ||
        UIInterfaceOrientationIsLandscape(windowGeometry.cardOrientation) !=
            UIInterfaceOrientationIsLandscape(preferredCardOrientation);
    if (layoutCategoryMismatch && panelState != POPanelStateClosed &&
        panelState != POPanelStateClosing) {
        [self addKeyboardZoomSuspension:POKeyboardZoomSuspensionRotation];
        [self applyLayoutPreservingHandlePosition:YES];
        [self removeKeyboardZoomSuspension:POKeyboardZoomSuspensionRotation];
        [self reevaluateKeyboardZoomAnimated:NO];
    } else {
        [self layoutContextView];
    }
    [self reconcilePresentedContainerGeometry];

    if (previousContextView && previousContextView != sceneStack && previousContextView.superview) {
        [manager invalidateIOS26PresentationContainersInSceneStack:previousContextView];
        [previousContextView removeFromSuperview];
    }
    if (previousCantHostCanvas && previousCantHostCanvas.superview) {
        [previousCantHostCanvas removeFromSuperview];
    }
    if (cantHostCanvas == previousCantHostCanvas) {
        cantHostCanvas = nil;
        cantHostIconView = nil;
        cantHostLabel = nil;
    }

    showingCantHost = NO;
    [self.contentView bringSubviewToFront:contextView];

    if (POSystemMajorVersion() >= 26 &&
        rotationSnapshotActive && presentationSnapshotView &&
        !presentationSnapshotIsTargetPlaceholder &&
        [presentationSnapshotBundleId isEqualToString:bundleId] &&
        presentationSnapshotSceneIdentity == scene) {
        UIInterfaceOrientation snapshotTargetOrientation = currentHostedOrientation;
        [self retargetRotationSnapshotForOrientation:snapshotTargetOrientation];
    }

    BOOL snapshotCanBridgeHandoff = presentationSnapshotView && !presentationSnapshotIsTargetPlaceholder &&
        !presentationSnapshotView.hidden && [self hasCompatiblePresentationSnapshotForBundleId:bundleId];
    BOOL snapshotCanRemainForOrientationHandoff = presentationSnapshotView &&
        !presentationSnapshotIsTargetPlaceholder && rotationSnapshotFallbackArmed &&
        [presentationSnapshotBundleId isEqualToString:bundleId] &&
        (!presentationSnapshotSceneIdentity || presentationSnapshotSceneIdentity == scene);
    if (snapshotCanBridgeHandoff || snapshotCanRemainForOrientationHandoff) {
        presentationSnapshotView.hidden = NO;
        presentationSnapshotView.alpha = 1.0;
        [self layoutPresentationSnapshotView];
        [self.contentView bringSubviewToFront:presentationSnapshotView];
        [self schedulePresentationSnapshotRetirementForBundleId:bundleId generation:generation];
    } else if (presentationSnapshotView) {
        [self clearPresentationSnapshot];
    }
}

-(void)hostSessionController:(POHostSessionController *)controller
             didPublishScene:(FBScene *)scene
          externalSceneStack:(UIView *)sceneStack
       containsKeyboardLayer:(BOOL)containsKeyboardLayer
                   bundleId:(NSString *)bundleId
                 generation:(NSUInteger)generation{
    if (controller != hostSession || generation != controller.currentGeneration ||
        ![bundleId isEqualToString:controller.requestedBundleId]) {
        return;
    }

    if (!sceneStack && !externalSceneStack && !containsKeyboardLayer && !hostedKeyboardLayerPresent &&
        keyboardNotificationState == POKeyboardNotificationStateHidden && !keyboardHideAnimationInFlight &&
        !keyboardZoomApplied) return;
    hostedKeyboardLayerPresent = containsKeyboardLayer;
    if (!keyboardZoomSupported) {
        [self reconcileCardChromeZOrder];
    } else if (keyboardNotificationState == POKeyboardNotificationStateUnknown) {
        if (!containsKeyboardLayer) {
            keyboardNotificationState = POKeyboardNotificationStateHidden;
        } else if (!keyboardHideAnimationInFlight) {
            keyboardNotificationState = POKeyboardNotificationStateVisible;
        }
    }

    if (externalSceneStack && externalSceneStack != sceneStack) {
        [externalSceneStack removeFromSuperview];
        externalSceneStack = nil;
    }
    if (contextView && sceneStack.subviews.count > 0) {
        externalSceneStack = sceneStack;
        [self.contentView addSubview:sceneStack];
        [self layoutExternalSceneStack];
        [self.contentView bringSubviewToFront:sceneStack];
        if (presentationSnapshotView && !presentationSnapshotView.hidden &&
            presentationSnapshotView.superview == self.contentView) {
            [self.contentView bringSubviewToFront:presentationSnapshotView];
        }
    }
    if (keyboardZoomSupported) {
        [self reevaluateKeyboardZoomAnimated:YES];
    }
    [[ContextHostManager sharedInstance] updateViewportForKeyboardLayer:containsKeyboardLayer];
}

-(void)hostSessionController:(POHostSessionController *)controller
didFailToHostBundleId:(NSString *)bundleId
                  frontmost:(BOOL)frontmost{
    BOOL pendingExternalRoute = pinnedBundleId.length > 0 &&
        ![bundleId isEqualToString:pinnedBundleId];
    if (pendingExternalRoute) {
        if (presentationSnapshotIsTargetPlaceholder &&
            [presentationSnapshotBundleId isEqualToString:bundleId]) {
            [self clearPresentationSnapshot];
        }
        [hostSession activateBundleId:pinnedBundleId];
        return;
    }
    if (![bundleId isEqualToString:pinnedBundleId]) {
        return;
    }
    [[POSplitSessionController sharedInstance] end];
    [self cleanUpSubviews];
    if (panelState != POPanelStateClosed) {
        keyboardZoomContainer.hidden = NO;
        [self showCantHostViewForFrontmostApp:frontmost];
    }
    [self reevaluateKeyboardZoomAnimated:NO];
}

@end
