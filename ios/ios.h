#pragma once
#import <UIKit/UIKit.h>

typedef struct UiMetal UiMetal;

/// The app's one window, as Blood draws it. Main thread only.
@interface BloodView : UIView <UIKeyInput>
@property(nonatomic, readonly) UiMetal *metal;
@property(nonatomic, readonly) CGFloat pixelsPerPoint; // of Blood's own points
@property(nonatomic) BOOL active; // something moves, so frames are wanted
@property(nonatomic) BOOL types;  // a text field has the focus
- (void)tellSize;
@end

void blood_host_use(BloodView *v);
BloodView *blood_host_view(void);

/// The layer that mpv draws the film into, made when the first player opens.
CAMetalLayer *jf_film_layer(void);
