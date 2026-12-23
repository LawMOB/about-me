#import "MWBackgrounderManager.h"

@implementation MWBackgrounderManager {
    // A pending launch reserves its bundle, then gets the exact hosted scene ID.
    // FrontBoard queries this state from queues other than the UI queue.
    NSMutableDictionary<NSString *, NSString *> *_sceneIDs;
}

+ (instancetype)sharedInstance {
    static MWBackgrounderManager *instance;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[self alloc] init];
    });
    return instance;
}

- (instancetype)init {
    if ((self = [super init])) _sceneIDs = [NSMutableDictionary dictionary];
    return self;
}

- (void)setForeground:(NSString *)bundleID enabled:(BOOL)enabled {
    if (!bundleID.length) return;
    @synchronized (self) {
        if (!enabled) [_sceneIDs removeObjectForKey:bundleID];
        else if (!_sceneIDs[bundleID]) _sceneIDs[bundleID] = @"";
    }
}

- (BOOL)isForeground:(NSString *)bundleID {
    if (!bundleID.length) return NO;
    @synchronized (self) { return _sceneIDs[bundleID] != nil; }
}

- (void)setForegroundSceneID:(NSString *)sceneID forBundleID:(NSString *)bundleID {
    if (!bundleID.length || ![sceneID isKindOfClass:NSString.class] || !sceneID.length) return;
    @synchronized (self) {
        if (_sceneIDs[bundleID]) _sceneIDs[bundleID] = [sceneID copy];
    }
}

- (BOOL)isForegroundScene:(NSString *)sceneID {
    if (![sceneID isKindOfClass:NSString.class] || !sceneID.length) return NO;
    @synchronized (self) {
        for (NSString *bundleID in _sceneIDs) {
            if ([_sceneIDs[bundleID] isEqualToString:sceneID]) return YES;
        }
        return NO;
    }
}

- (BOOL)shouldKeepForeground:(FBScene *)scene {
    if (![scene respondsToSelector:@selector(identifier)]) return NO;
    return [self isForegroundScene:scene.identifier];
}

@end
