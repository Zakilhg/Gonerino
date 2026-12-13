// CallMedia.x
// Call-related playback improvements:
//   - GonerinoCallAudio:      keep the video playing (mixed with the call audio) during calls
//   - GonerinoCallPiP:        allow picture-in-picture while a call is active
//   - GonerinoPauseOnUnplug:  pause the video when headphones / Bluetooth audio disconnect
//   - GonerinoCallDebug:      show on-screen messages describing what happened (for testing)
//
// Mostly uses Apple's public AVAudioSession / CallKit APIs plus two small, optional
// YouTube hooks (PiP permission and pausing the player), so it should keep working
// across YouTube versions. Every feature is off until enabled in Gonerino settings.

#import <AVFoundation/AVFoundation.h>
#import <CallKit/CallKit.h>
#import <UIKit/UIKit.h>
#import <objc/message.h>
#import <objc/runtime.h>

static NSString *const kCallAudioKey     = @"GonerinoCallAudio";
static NSString *const kCallPiPKey       = @"GonerinoCallPiP";
static NSString *const kPauseOnUnplugKey = @"GonerinoPauseOnUnplug";
static NSString *const kCallDebugKey     = @"GonerinoCallDebug";

static BOOL GNPref(NSString *key)
{
    return [[NSUserDefaults standardUserDefaults] boolForKey:key];
}

#pragma mark - Debug messages

@interface GNToastEvent : NSObject
+ (instancetype)eventWithMessage:(NSString *)message firstResponder:(id)responder;
- (void)send;
@end

static UIViewController *GNTopViewController(void)
{
    UIWindow *keyWindow = nil;
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes)
    {
        if (![scene isKindOfClass:[UIWindowScene class]])
            continue;
        for (UIWindow *window in ((UIWindowScene *) scene).windows)
        {
            if (window.isKeyWindow)
            {
                keyWindow = window;
                break;
            }
        }
        if (keyWindow)
            break;
    }
    UIViewController *controller = keyWindow.rootViewController;
    while (controller.presentedViewController)
        controller = controller.presentedViewController;
    return controller;
}

static void GNDebug(NSString *format, ...) NS_FORMAT_FUNCTION(1, 2);
static void GNDebug(NSString *format, ...)
{
    va_list args;
    va_start(args, format);
    NSString *message = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSLog(@"[Gonerino][Calls] %@", message);
    if (!GNPref(kCallDebugKey))
        return;
    dispatch_async(dispatch_get_main_queue(), ^{
        id               toastClass = (id) objc_getClass("YTToastResponderEvent");
        UIViewController *responder  = GNTopViewController();
        if (!toastClass || !responder)
            return;
        NSString *text = [@"Gonerino: " stringByAppendingString:message];
        [[toastClass eventWithMessage:text firstResponder:responder] send];
    });
}

static NSString *GNRouteDescription(AVAudioSessionRouteDescription *route)
{
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    for (AVAudioSessionPortDescription *port in route.outputs)
        [names addObject:port.portType ?: @"?"];
    return names.count ? [names componentsJoinedByString:@","] : @"none";
}

#pragma mark - Call state

static BOOL GNObserverHasActiveCall(CXCallObserver *observer)
{
    for (CXCall *call in observer.calls)
    {
        if (!call.hasEnded)
            return YES;
    }
    return NO;
}

@interface GNCallMonitor : NSObject <CXCallObserverDelegate>
@property (nonatomic, strong) CXCallObserver *observer;
@property (nonatomic, assign) BOOL            onCall;
+ (instancetype)shared;
@end

// What YouTube itself last asked for, so it can be restored after the call.
static BOOL                          gHasRequestedCategory = NO;
static AVAudioSessionCategory        gRequestedCategory;
static AVAudioSessionMode            gRequestedMode;
static AVAudioSessionCategoryOptions gRequestedOptions     = 0;
static BOOL                          gWasPlayingBeforeCall = NO;
// Set while this file calls AVAudioSession itself with already-adjusted options.
static BOOL gInternalCategoryChange = NO;

static BOOL GNIsOnCall(void)
{
    return GNObserverHasActiveCall([GNCallMonitor shared].observer);
}

static BOOL GNShouldMixNow(void)
{
    return GNPref(kCallAudioKey) && GNIsOnCall();
}

static AVAudioSessionCategoryOptions GNAdjustedOptions(AVAudioSessionCategory category,
                                                       AVAudioSessionCategoryOptions options)
{
    if (!GNShouldMixNow())
        return options;
    if (![category isEqualToString:AVAudioSessionCategoryPlayback] &&
        ![category isEqualToString:AVAudioSessionCategoryAmbient])
        return options;
    options |= AVAudioSessionCategoryOptionMixWithOthers;
    options &= ~AVAudioSessionCategoryOptionDuckOthers;
    return options;
}

static void GNRecordRequest(AVAudioSessionCategory category, AVAudioSessionMode mode,
                            AVAudioSessionCategoryOptions options)
{
    if (gInternalCategoryChange || category.length == 0)
        return;
    gHasRequestedCategory = YES;
    gRequestedCategory    = [category copy];
    gRequestedMode        = mode.length ? [mode copy] : AVAudioSessionModeDefault;
    gRequestedOptions     = options;
}

#pragma mark - Player access

// The most recently shown YouTube player, used to pause / resume.
static __weak UIViewController *gActivePlayerViewController;

static BOOL GNSendIfPossible(id target, SEL selector)
{
    if (target && [target respondsToSelector:selector])
    {
        ((void (*)(id, SEL)) objc_msgSend)(target, selector);
        return YES;
    }
    return NO;
}

static id GNActiveVideo(void)
{
    UIViewController *player = gActivePlayerViewController;
    if (player && [player respondsToSelector:@selector(activeVideo)])
        return ((id (*)(id, SEL)) objc_msgSend)(player, @selector(activeVideo));
    return nil;
}

static BOOL GNIsPlaying(void)
{
    id video = GNActiveVideo();
    for (NSString *name in @[ @"isPlaying", @"playing" ])
    {
        SEL selector = NSSelectorFromString(name);
        if ([video respondsToSelector:selector])
            return ((BOOL (*)(id, SEL)) objc_msgSend)(video, selector);
    }
    return NO;
}

static BOOL GNPausePlayer(void)
{
    UIViewController *player = gActivePlayerViewController;
    if (GNSendIfPossible(GNActiveVideo(), @selector(pause)))
        return YES;
    if (GNSendIfPossible(player, @selector(pause)))
        return YES;
    SEL overlaySelector = @selector(activeVideoPlayerOverlay);
    id  overlay         = [player respondsToSelector:overlaySelector]
                              ? ((id (*)(id, SEL)) objc_msgSend)(player, overlaySelector)
                              : nil;
    SEL pressPause = NSSelectorFromString(@"didPressPause:");
    if (overlay && [overlay respondsToSelector:pressPause])
    {
        ((void (*)(id, SEL, id)) objc_msgSend)(overlay, pressPause, nil);
        return YES;
    }
    return NO;
}

static void GNResumePlaybackIfNeeded(void)
{
    if (!gWasPlayingBeforeCall || GNIsPlaying())
        return;
    if (GNSendIfPossible(GNActiveVideo(), @selector(play)) ||
        GNSendIfPossible(gActivePlayerViewController, @selector(play)))
        GNDebug(@"resumed the video");
}

#pragma mark - Audio session

// Re-applies YouTube's own category. Our setCategory hook adds MixWithOthers while a
// call is active, and leaves it untouched otherwise.
static void GNApplyCategory(void)
{
    AVAudioSession *session = [AVAudioSession sharedInstance];
    AVAudioSessionCategory category =
        gHasRequestedCategory ? gRequestedCategory : AVAudioSessionCategoryPlayback;
    AVAudioSessionMode mode =
        gHasRequestedCategory ? gRequestedMode : AVAudioSessionModeMoviePlayback;
    AVAudioSessionCategoryOptions options = gHasRequestedCategory ? gRequestedOptions : 0;
    NSError *error = nil;
    if (![session setCategory:category mode:mode options:options error:&error])
        GNDebug(@"couldn't change audio category: %@", error.localizedDescription);
}

static void GNActivateForCall(NSString *reason, NSUInteger attempt)
{
    if (!GNShouldMixNow())
        return;
    GNApplyCategory();
    AVAudioSession *session = [AVAudioSession sharedInstance];
    NSError        *error   = nil;
    if ([session setActive:YES error:&error])
    {
        GNDebug(@"%@: video audio is on (options 0x%lx, output %@)", reason,
                (unsigned long) session.categoryOptions, GNRouteDescription(session.currentRoute));
        GNResumePlaybackIfNeeded();
        return;
    }
    // While a call is being set up, iOS can refuse for a moment, so retry a few times.
    if (attempt < 4)
    {
        NSTimeInterval delay = 0.4 * (attempt + 1);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t) (delay * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ GNActivateForCall(reason, attempt + 1); });
        return;
    }
    GNDebug(@"%@: iOS refused to play video audio during the call (%@)", reason,
            error.localizedDescription ?: @"unknown error");
}

@implementation GNCallMonitor

+ (instancetype)shared
{
    static GNCallMonitor  *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{ instance = [GNCallMonitor new]; });
    return instance;
}

- (instancetype)init
{
    if ((self = [super init]))
    {
        _observer = [CXCallObserver new];
        [_observer setDelegate:self queue:dispatch_get_main_queue()];
        _onCall = GNObserverHasActiveCall(_observer);
    }
    return self;
}

- (void)callObserver:(CXCallObserver *)callObserver callChanged:(CXCall *)call
{
    BOOL nowOnCall = GNObserverHasActiveCall(callObserver);
    if (nowOnCall == self.onCall)
        return;
    self.onCall = nowOnCall;

    if (!GNPref(kCallAudioKey))
    {
        GNDebug(@"call %@ (call audio option is off)", nowOnCall ? @"started" : @"ended");
        return;
    }

    if (nowOnCall)
    {
        gWasPlayingBeforeCall = GNIsPlaying();
        GNDebug(@"call started (video playing: %@)", gWasPlayingBeforeCall ? @"yes" : @"no");
        if (gWasPlayingBeforeCall)
            GNActivateForCall(@"call started", 0);
        return;
    }

    // Call ended: go back to YouTube's normal (non-mixing) audio. Only re-activate if
    // the video is still playing, so music from other apps isn't stopped for nothing.
    GNDebug(@"call ended, restoring normal audio");
    GNApplyCategory();
    if (GNIsPlaying())
        [[AVAudioSession sharedInstance] setActive:YES error:nil];
    gWasPlayingBeforeCall = NO;
}

@end

%hook AVAudioSession

- (BOOL)setCategory:(AVAudioSessionCategory)category error:(NSError **)outError
{
    GNRecordRequest(category, self.mode, 0);
    AVAudioSessionCategoryOptions adjusted = GNAdjustedOptions(category, 0);
    if (adjusted == 0)
        return %orig;
    gInternalCategoryChange = YES;
    BOOL result = [self setCategory:category withOptions:adjusted error:outError];
    gInternalCategoryChange = NO;
    return result;
}

- (BOOL)setCategory:(AVAudioSessionCategory)category
        withOptions:(AVAudioSessionCategoryOptions)options
              error:(NSError **)outError
{
    GNRecordRequest(category, self.mode, options);
    return %orig(category, GNAdjustedOptions(category, options), outError);
}

- (BOOL)setCategory:(AVAudioSessionCategory)category
               mode:(AVAudioSessionMode)mode
            options:(AVAudioSessionCategoryOptions)options
              error:(NSError **)outError
{
    GNRecordRequest(category, mode, options);
    return %orig(category, mode, GNAdjustedOptions(category, options), outError);
}

- (BOOL)setCategory:(AVAudioSessionCategory)category
                  mode:(AVAudioSessionMode)mode
    routeSharingPolicy:(AVAudioSessionRouteSharingPolicy)policy
               options:(AVAudioSessionCategoryOptions)options
                 error:(NSError **)outError
{
    GNRecordRequest(category, mode, options);
    return %orig(category, mode, policy, GNAdjustedOptions(category, options), outError);
}

%end

// A call normally sends YouTube an "audio interrupted" message, and YouTube pauses.
// With the call audio option on, that message is held back during calls, and the
// audio session is re-activated as mixable so the video keeps going.
static BOOL GNShouldSwallowNotification(NSNotificationName name, NSDictionary *userInfo)
{
    if (name != AVAudioSessionInterruptionNotification &&
        ![name isEqualToString:AVAudioSessionInterruptionNotification])
        return NO;
    if (!GNPref(kCallAudioKey))
        return NO;
    NSUInteger type = [userInfo[AVAudioSessionInterruptionTypeKey] unsignedIntegerValue];
    if (type != AVAudioSessionInterruptionTypeBegan)
        return NO;
    if (!GNIsOnCall())
    {
        GNDebug(@"audio interrupted, but not by a call, so the video pauses as normal");
        return NO;
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        gWasPlayingBeforeCall = gWasPlayingBeforeCall || GNIsPlaying();
        GNDebug(@"stopped the call from pausing the video");
        GNActivateForCall(@"interruption", 0);
    });
    return YES;
}

%hook NSNotificationCenter

- (void)postNotification:(NSNotification *)notification
{
    if (GNShouldSwallowNotification(notification.name, notification.userInfo))
        return;
    %orig;
}

- (void)postNotificationName:(NSNotificationName)name
                      object:(id)object
                    userInfo:(NSDictionary *)userInfo
{
    if (GNShouldSwallowNotification(name, userInfo))
        return;
    %orig;
}

%end

%hook YTPlayerViewController

- (void)viewDidLoad
{
    %orig;
    gActivePlayerViewController = (UIViewController *) self;
}

- (void)viewDidAppear:(BOOL)animated
{
    %orig;
    gActivePlayerViewController = (UIViewController *) self;
}

%end

%hook YTPlayerPIPController

- (BOOL)canEnablePictureInPicture
{
    BOOL allowed = %orig;
    if (!allowed && GNPref(kCallPiPKey) && GNIsOnCall())
    {
        GNDebug(@"YouTube blocked picture-in-picture during the call, allowing it");
        return YES;
    }
    return allowed;
}

- (BOOL)canInvokePictureInPicture
{
    BOOL allowed = %orig;
    if (!allowed && GNPref(kCallPiPKey) && GNIsOnCall())
    {
        GNDebug(@"YouTube blocked picture-in-picture during the call, allowing it");
        return YES;
    }
    return allowed;
}

%end

#pragma mark - Headphones disconnect

static BOOL GNIsHeadphonePort(AVAudioSessionPort port)
{
    static NSSet<AVAudioSessionPort> *ports;
    static dispatch_once_t            onceToken;
    dispatch_once(&onceToken, ^{
        ports = [NSSet setWithArray:@[
            AVAudioSessionPortHeadphones, AVAudioSessionPortBluetoothA2DP,
            AVAudioSessionPortBluetoothHFP, AVAudioSessionPortBluetoothLE,
            AVAudioSessionPortUSBAudio
        ]];
    });
    return port && [ports containsObject:port];
}

static void GNRouteChanged(NSNotification *notification)
{
    if (!GNPref(kPauseOnUnplugKey))
        return;
    NSUInteger reason =
        [notification.userInfo[AVAudioSessionRouteChangeReasonKey] unsignedIntegerValue];
    if (reason != AVAudioSessionRouteChangeReasonOldDeviceUnavailable)
        return;
    AVAudioSessionRouteDescription *previous =
        notification.userInfo[AVAudioSessionRouteChangePreviousRouteKey];
    BOOL hadHeadphones = NO;
    for (AVAudioSessionPortDescription *port in previous.outputs)
        hadHeadphones = hadHeadphones || GNIsHeadphonePort(port.portType);
    if (!hadHeadphones)
        return;
    dispatch_async(dispatch_get_main_queue(), ^{
        BOOL paused = GNPausePlayer();
        GNDebug(@"%@", paused ? @"headphones disconnected, paused the video"
                              : @"headphones disconnected, but couldn't find the player to pause");
    });
}

%ctor
{
    %init;
    dispatch_async(dispatch_get_main_queue(), ^{
        [GNCallMonitor shared];
        [[NSNotificationCenter defaultCenter]
            addObserverForName:AVAudioSessionRouteChangeNotification
                        object:nil
                         queue:nil
                    usingBlock:^(NSNotification *notification) { GNRouteChanged(notification); }];
    });
}
