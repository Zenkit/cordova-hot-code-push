//
//  HCPAppUpdateRequestAlertDialog.m
//
//  Created by Nikolay Demyankov on 26.08.15.
//

#import "HCPAppUpdateRequestAlertDialog.h"

@interface HCPAppUpdateRequestAlertDialog() {
    NSString *_message;
    NSString *_storeUrl;
    void (^_onSuccess)();
    void (^_onFailure)();
}

@end

@implementation HCPAppUpdateRequestAlertDialog

- (instancetype)initWithMessage:(NSString *)message storeUrl:(NSString *)storeUrl onSuccessBlock:(void (^)())onSuccess onFailureBlock:(void (^)())onFailure {
    self = [super init];
    if (self) {
        _message = message;
        _storeUrl = storeUrl;
        _onSuccess = onSuccess;
        _onFailure = onFailure;
    }
    
    return self;
}

- (void)showFromViewController:(UIViewController *)viewController {
    NSString *positiveButtonTitle = NSLocalizedString(@"OK", @"");
    NSString *negativeButtontitle = NSLocalizedString(@"Cancel", @"");

    UIViewController *presenter = viewController;
    while (presenter.presentedViewController) {
        presenter = presenter.presentedViewController;
    }
    if (presenter == nil) {
        NSLog(@"HotCodePushError: Can't present app update dialog, no view controller.");
        return;
    }

    void (^onSuccess)() = _onSuccess;
    void (^onFailure)() = _onFailure;
    NSString *storeUrl = _storeUrl;

    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@""
                                                                   message:_message
                                                            preferredStyle:UIAlertControllerStyleAlert];

    [alert addAction:[UIAlertAction actionWithTitle:positiveButtonTitle style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        if (onSuccess) {
            onSuccess();
        }
        NSURL *url = [NSURL URLWithString:storeUrl];
        if (url != nil) {
            [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:nil];
        }
    }]];
    [alert addAction:[UIAlertAction actionWithTitle:negativeButtontitle style:UIAlertActionStyleCancel handler:^(UIAlertAction *action) {
        if (onFailure) {
            onFailure();
        }
    }]];

    [presenter presentViewController:alert animated:YES completion:nil];
}

@end
