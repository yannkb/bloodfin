#pragma once
#import <UIKit/UIKit.h>

typedef struct UiMetal UiMetal;

/// The app's one window, as Blood draws it. Main thread only.
@interface BloodView : UIView <UIKeyInput, UIEditMenuInteractionDelegate>
@property(nonatomic, readonly) UiMetal *metal;
@property(nonatomic, readonly) CGFloat pixelsPerPoint; // of Blood's own points
@property(nonatomic) BOOL active; // something moves, so frames are wanted
@property(nonatomic) BOOL types;  // a text field has the focus
@property(nonatomic) NSLayoutConstraint *whole, *aboveKeyboard; // where it ends: the latter while a field has the focus
@property(nonatomic) CGRect caret; // of that field, in Blood's points
@property(nonatomic) BOOL films; // the player fills the window, where a finger moving sideways drags the timeline
- (BOOL)ticks; // whether frames come by themselves now
- (void)tellSize;
@property(nonatomic) BOOL slides; // a slider is under the finger
- (BOOL)takePress; // whether something was held since the last call
- (void)opened; // ... and it was a title, whose menu is there now
@end

void blood_host_use(BloodView *v);
BloodView *blood_host_view(void);

/// The layer that mpv draws the film into, made when the first player opens.
CAMetalLayer *jf_film_layer(void);
