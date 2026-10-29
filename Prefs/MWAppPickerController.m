#import "MWAppPickerController.h"

#define MW_DOMAIN CFSTR("com.milkyway.reborn")

@interface UIImage (MWPrefsPrivate)
+ (UIImage *)_applicationIconImageForBundleIdentifier:(NSString *)bundleIdentifier format:(int)format scale:(CGFloat)scale;
@end

@interface MWAppPickerController ()
@property (nonatomic, copy) NSArray<NSDictionary *> *allApps;       // @{ @"id", @"name" }
@property (nonatomic, copy) NSArray<NSDictionary *> *shownApps;
@property (nonatomic, strong) NSMutableArray<NSString *> *favorites;
@property (nonatomic, strong) UISearchController *search;
@end

@implementation MWAppPickerController

- (instancetype)init {
    return [super initWithStyle:UITableViewStylePlain];
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.title = @"Favorite apps";

    CFPropertyListRef v = CFPreferencesCopyAppValue(CFSTR("favorites"), MW_DOMAIN);
    NSArray *saved = v ? CFBridgingRelease(v) : nil;
    self.favorites = [NSMutableArray array];
    if ([saved isKindOfClass:[NSArray class]]) [self.favorites addObjectsFromArray:saved];

    self.allApps = [self mw_loadInstalledApps];
    self.shownApps = self.allApps;

    self.search = [[UISearchController alloc] initWithSearchResultsController:nil];
    self.search.searchResultsUpdater = self;
    self.search.obscuresBackgroundDuringPresentation = NO;
    self.navigationItem.searchController = self.search;
    self.navigationItem.hidesSearchBarWhenScrolling = NO;
    self.definesPresentationContext = YES;
}

// All visible apps via LaunchServices (the Settings app is allowed to enumerate them).
- (NSArray<NSDictionary *> *)mw_loadInstalledApps {
    NSMutableArray *apps = [NSMutableArray array];
    @try {
        Class wsClass = NSClassFromString(@"LSApplicationWorkspace");

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"
        id ws = [wsClass performSelector:NSSelectorFromString(@"defaultWorkspace")];
        NSArray *proxies = [ws performSelector:NSSelectorFromString(@"allInstalledApplications")];
#pragma clang diagnostic pop

        for (id proxy in proxies) {
            NSString *bid = [proxy valueForKey:@"applicationIdentifier"];
            NSString *name = [proxy valueForKey:@"localizedName"];
            if (!bid.length || !name.length) continue;
            NSArray *tags = nil;
            @try { tags = [proxy valueForKey:@"appTags"]; } @catch (NSException *e) {}
            if ([tags isKindOfClass:[NSArray class]] && [tags containsObject:@"hidden"]) continue;
            [apps addObject:@{ @"id": bid, @"name": name }];
        }
    } @catch (NSException *e) {}

    [apps sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"name"] localizedCaseInsensitiveCompare:b[@"name"]];
    }];
    return apps;
}

- (void)updateSearchResultsForSearchController:(UISearchController *)searchController {
    NSString *q = searchController.searchBar.text;
    if (!q.length) {
        self.shownApps = self.allApps;
    } else {
        NSPredicate *p = [NSPredicate predicateWithFormat:@"name CONTAINS[cd] %@ OR id CONTAINS[cd] %@", q, q];
        self.shownApps = [self.allApps filteredArrayUsingPredicate:p];
    }
    [self.tableView reloadData];
}

#pragma mark - Table

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)self.shownApps.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *cid = @"mwapp";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:cid];
    if (!cell) cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:cid];

    NSDictionary *app = self.shownApps[indexPath.row];
    NSString *bid = app[@"id"];
    cell.textLabel.text = app[@"name"];
    cell.detailTextLabel.text = bid;
    cell.detailTextLabel.textColor = [UIColor secondaryLabelColor];
    cell.accessoryType = [self.favorites containsObject:bid] ? UITableViewCellAccessoryCheckmark : UITableViewCellAccessoryNone;

    UIImage *icon = nil;
    if ([UIImage respondsToSelector:@selector(_applicationIconImageForBundleIdentifier:format:scale:)]) {
        icon = [UIImage _applicationIconImageForBundleIdentifier:bid format:0 scale:[UIScreen mainScreen].scale];
    }
    if (icon) {
        CGSize size = CGSizeMake(34, 34);
        UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithSize:size];
        icon = [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
            [[UIBezierPath bezierPathWithRoundedRect:CGRectMake(0, 0, size.width, size.height) cornerRadius:size.width * 0.225] addClip];
            [icon drawInRect:CGRectMake(0, 0, size.width, size.height)];
        }];
    }
    cell.imageView.image = icon;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    NSString *bid = self.shownApps[indexPath.row][@"id"];
    if ([self.favorites containsObject:bid]) [self.favorites removeObject:bid];
    else [self.favorites addObject:bid];

    [self mw_saveFavorites];
    [tableView reloadRowsAtIndexPaths:@[indexPath] withRowAnimation:UITableViewRowAnimationNone];
}

- (void)mw_saveFavorites {
    CFPreferencesSetAppValue(CFSTR("favorites"), (__bridge CFArrayRef)[self.favorites copy], MW_DOMAIN);
    CFPreferencesAppSynchronize(MW_DOMAIN);
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         CFSTR("com.milkyway.reborn/prefschanged"), NULL, NULL, YES);
}

- (NSString *)tableView:(UITableView *)tableView titleForFooterInSection:(NSInteger)section {
    return [NSString stringWithFormat:@"%lu selected. Favorites appear in the edge sidebar in the order you picked them.",
            (unsigned long)self.favorites.count];
}

@end
