#import <objc/runtime.h>
#import "Core/SGCore.h"
#import "Redesigned/ContextMenu/ContextMenu.h"
#import "Shared/Player/PlayerState.h"
#import "Redesigned/Navbar/Navbar.h"
#import "Player.h"

// One UIKit menu button follows the visible ellipsis. Keep Spotify's original
// control alive as the source of the track-specific actions.
static __weak UIView *sg_moreButton, *sg_anchor;
static __weak UIControl *sg_source;
static BOOL sg_moved;
static CGFloat sg_savedAlpha;
static char kProxy, kInvisibleMore;

static NSString *sheetKind(void) {
    NSArray<NSString *> *parts = [SGURIString(SGPlayerState().track.URI) componentsSeparatedByString:@":"];
    return parts.count > 2 ? parts[1] : @"";
}

static void placeMenu(void) {
    UIView *button = sg_moreButton;
    UIControl *front = SGRSystemMenuFront(sg_source);
    BOOL move = front && sg_anchor.window && sg_anchor.window == button.window;
    sg_anchor.hidden = !move;
    UIView *target = move ? sg_anchor : button;
    if (front && target) {
        if (front.superview != target) {
            [target addSubview:front];
            // UIKit animates the actual menu button, including its symbol.
            // There is no second ellipsis beneath the lifted button.
            if ([front isKindOfClass:UIButton.class]) {
                UIButton *menu = (UIButton *)front;
                UIImage *dots = move ? [UIImage systemImageNamed:@"ellipsis" withConfiguration:
                    [UIImageSymbolConfiguration configurationWithPointSize:21 weight:UIImageSymbolWeightBold]] : nil;
                [menu setImage:dots forState:UIControlStateNormal];
                menu.tintColor = UIColor.whiteColor;
            }
        }
        if (!CGRectEqualToRect(front.frame, target.bounds)) front.frame = target.bounds;
        front.overrideUserInterfaceStyle = SGFlag(SGRKeyPlayerMenuDarkFilm, YES)
            ? UIUserInterfaceStyleDark : UIUserInterfaceStyleUnspecified;
    }
    BOOL changed = sg_moved != move;
    if (changed && move) sg_savedAlpha = button.alpha;
    sg_moved = move;
    // Header reuse can reset alpha mid-transition. Keep a drawing mask
    // while UIKit's real ellipsis lives in the information row.
    CALayer *mask = objc_getAssociatedObject(button, &kInvisibleMore);
    if (move && !button.layer.mask) {
        if (!mask) {
            mask = [CALayer layer];
            objc_setAssociatedObject(button,&kInvisibleMore,mask,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        }
        button.layer.mask = mask;
    } else if (!move && mask && button.layer.mask == mask) button.layer.mask = nil;
    if (move && button.alpha > 0) button.alpha = 0;
    if (move && !button.layer.hidden) button.layer.hidden = YES;
    if (changed && !move) button.layer.hidden = NO;
    if (changed && !move) button.alpha = sg_savedAlpha;
    if (changed) {
        [sg_anchor.superview.superview setNeedsLayout];
        SGRPlayerHeaderCoverButton(button, move);
    }
}

void SGRPlayerMenuWatch(UIView *button) {
    if (!button) return;
    if (button != sg_moreButton) {
        // Spotify replaces the header on some track changes. The old
        // front must not survive as a second button in the title row.
        UIControl *previous = SGRSystemMenuFront(sg_source);
        if (previous.superview == sg_anchor) [previous removeFromSuperview];
        if (sg_moved) {
            if (sg_moreButton.layer.mask == objc_getAssociatedObject(sg_moreButton,&kInvisibleMore)) sg_moreButton.layer.mask = nil;
            sg_moreButton.layer.hidden = NO;
            sg_moreButton.alpha = sg_savedAlpha;
        }
        sg_moved = NO;
        sg_moreButton = button;
        __block UIControl *control = [button isKindOfClass:UIControl.class] ? (UIControl *)button : nil;
        if (!control) SGForEachView(button, ^(UIView *v) {
            if (!control && [v isKindOfClass:UIControl.class] && [(UIControl *)v allControlEvents])
                control = (UIControl *)v;
        });
        if (control) {
            sg_source = control;
        } else {
            // Some Spotify headers expose only a tap recognizer.
            UIButton *proxy = objc_getAssociatedObject(button, &kProxy);
            if (!proxy) {
                proxy = [UIButton buttonWithType:UIButtonTypeCustom];
                __weak UIView *weakButton = button;
                [proxy addAction:[UIAction actionWithHandler:^(__unused UIAction *a) {
                    if (![weakButton accessibilityActivate]) SGRFireTapRecognizers(weakButton);
                }] forControlEvents:UIControlEventTouchUpInside];
                objc_setAssociatedObject(button, &kProxy, proxy, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            sg_source = proxy;
        }
    }
    if (!SGRSystemMenuFront(sg_source)) {
        SGRSystemMenuWatch(sg_source, ^{ return SGRPlayerNativeItems(); }, ^{ return sheetKind(); });
    }
    placeMenu();
}

void SGRPlayerMenuDetach(UIView *anchor) {
    if (sg_anchor == anchor) SGRPlayerMenuAnchor(nil);
}

void SGRPlayerMenuAnchor(UIView *anchor) {
    if (sg_anchor != anchor) sg_anchor.hidden = YES;
    sg_anchor = anchor;
    placeMenu();
}
