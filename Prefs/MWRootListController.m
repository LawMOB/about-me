#import "MWRootListController.h"
#import "MWAppPickerController.h"
#import <Preferences/PSSpecifier.h>

@implementation MWRootListController

- (NSArray *)specifiers {
    if (!_specifiers) {
        _specifiers = [self loadSpecifiersFromPlistName:@"Root" target:self];
    }
    return _specifiers;
}

// "Favorite apps" row
- (void)openFavoritePicker {
    MWAppPickerController *picker = [[MWAppPickerController alloc] init];
    [self.navigationController pushViewController:picker animated:YES];
}

@end
