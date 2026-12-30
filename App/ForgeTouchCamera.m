#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <math.h>
#import <string.h>

// DmGamepad assigns each finger to one control before computing its axes.
// Adapt only its camera finger, leaving button ownership and multitouch to the pad.
@interface ForgeTouchCamera : NSObject
@property(nonatomic, weak) UIView *pad;
@property(nonatomic, weak) UITouch *finger;
@property(nonatomic, weak) UITouch *surfaceFinger;
@property(nonatomic) CGPoint point;
@property(nonatomic) CGPoint output;
@property(nonatomic) CGPoint pending;
@property(nonatomic) CGFloat sensitivity;
@property(nonatomic) CADisplayLink *clock;
@end

@implementation ForgeTouchCamera
- (void)stop {
    [_clock invalidate];
    _clock = nil;
    _output = CGPointZero;
    _pending = CGPointZero;
}
- (void)tick:(CADisplayLink *)clock {
    UIView *pad = _pad;
    if (!pad) { [self stop]; return; }
    CGPoint delta = _pending;
    _pending = CGPointZero;
    CGFloat distance = hypot(delta.x, delta.y);
    if (distance > 0) {
        NSTimeInterval frame = clock.targetTimestamp - clock.timestamp;
        if (frame <= 0) frame = clock.duration;
        CGFloat axis = MIN(1, distance * _sensitivity / (650 * MAX(frame, 0.001)));
        CGFloat radius = ((CGFloat (*)(id, SEL, int))objc_msgSend)(pad, sel_registerName("stickR:"), 1);
        // Invert the host's 10% dead zone and 80% full-tilt point.
        CGFloat length = radius * (0.1 + 0.7 * axis);
        _output = CGPointMake(delta.x * length / distance, delta.y * length / distance);
    } else {
        [self stop];
    }
    ((void (*)(id, SEL))objc_msgSend)(pad, sel_registerName("recompute"));
}
@end

static char cameraKey, surfaceKey;
static NSString *const buttonDefaults = @"ForgeControls.defaultButtons";
static IMP originalOffset;
static ptrdiff_t fingersOffset;

static CGPoint cameraOffset(UIView *pad, SEL command, int index) {
    if (index != 1)
        return ((CGPoint (*)(id, SEL, int))originalOffset)(pad, command, index);

    ForgeTouchCamera *camera = objc_getAssociatedObject(pad, &cameraKey);
    __unsafe_unretained UITouch *finger = nil;
    memcpy(&finger, (const char *)(__bridge const void *)pad + fingersOffset + sizeof(id), sizeof(id));
    if (camera.surfaceFinger) finger = camera.surfaceFinger;
    if (!finger) {
        camera.finger = nil;
        [camera stop];
        return CGPointZero;
    }
    CGPoint point = [finger locationInView:pad];
    if (finger != camera.finger) {
        [camera stop];
        camera.finger = finger;
        camera.point = point;
        return CGPointZero;
    }
    CGPoint last = camera.point;
    camera.point = point;
    if (CGPointEqualToPoint(last, point)) return camera.output;
    camera.pending = CGPointMake(camera.pending.x + point.x - last.x,
                                 camera.pending.y + point.y - last.y);
    if (!camera.clock) {
        camera.clock = [CADisplayLink displayLinkWithTarget:camera selector:@selector(tick:)];
        [camera.clock addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
    }
    return camera.output;
}

@interface ForgeControlSurface : UIView
@property(nonatomic,weak) UIView *pad;
@property(nonatomic,strong) NSMapTable *owners;
@property(nonatomic) ptrdiff_t keysOffset;
@property(nonatomic,strong) UIButton *editButton;
@property(nonatomic,strong) UISlider *sensitivitySlider;
@property(nonatomic,strong) UILabel *sensitivityLabel;
@property(nonatomic) BOOL editing;
@property(nonatomic,weak) UITouch *drag;
@property(nonatomic) NSInteger draggedKey;
@property(nonatomic) CGPoint grab;
@property(nonatomic,copy) NSString *profile;
@property(nonatomic,copy) NSString *buttonPath;
@property(nonatomic,strong) NSMutableDictionary *positions;
@end

@implementation ForgeControlSurface

- (CAShapeLayer *)key:(NSInteger)i {
    if (!self.pad || i<0 || i>=16) return nil;
    __unsafe_unretained CAShapeLayer *layer = nil;
    memcpy(&layer, (const char *)(__bridge const void *)self.pad + self.keysOffset + i*sizeof(id), sizeof(id));
    return layer;
}
- (NSString *)slot:(NSInteger)i {
    return [NSString stringWithFormat:@"%c%ld", self.bounds.size.width >= self.bounds.size.height ? 'L' : 'P', (long)i];
}
- (CGFloat)scaleForKey:(NSInteger)i {
    NSArray *xy = self.positions[[self slot:i]];
    return xy.count >= 3 ? MAX(0.5, MIN(2, [xy[2] doubleValue])) : 1;
}
- (CGPoint)centerForKey:(NSInteger)i {
    CAShapeLayer *key = [self key:i];
    if (!key.path) return CGPointZero;
    CGRect r = CGPathGetPathBoundingBox(key.path);
    return [self.pad.layer convertPoint:CGPointMake(CGRectGetMidX(r),CGRectGetMidY(r)) fromLayer:key];
}
- (void)applyPosition:(NSInteger)i {
    CAShapeLayer *key = [self key:i];
    if (!key.path) return;
    NSArray *xy = self.positions[[self slot:i]];
    CGAffineTransform transform = CGAffineTransformIdentity;
    if (xy.count >= 2) {
        CGRect box = CGPathGetPathBoundingBox(key.path);
        CGFloat w = self.bounds.size.width, h = self.bounds.size.height, scale = [self scaleForKey:i];
        CGFloat rx = box.size.width*scale/2, ry = box.size.height*scale/2;
        CGFloat x = MAX(rx, MIN(w-rx, [xy[0] doubleValue]*w));
        CGFloat y = MAX(ry, MIN(h-ry, [xy[1] doubleValue]*h));
        transform = CGAffineTransformMake(scale,0,0,scale,x-scale*CGRectGetMidX(box),y-scale*CGRectGetMidY(box));
    }
    if (!CGAffineTransformEqualToTransform(key.affineTransform,transform)) key.affineTransform=transform;
}
- (void)moveKey:(NSInteger)i center:(CGPoint)p scale:(CGFloat)scale {
    CGSize size = self.bounds.size;
    if (size.width<=0 || size.height<=0 || i<0 || i>=16) return;
    self.positions[[self slot:i]] = @[@(MIN(1,MAX(0,p.x/size.width))), @(MIN(1,MAX(0,p.y/size.height))), @(MAX(0.5,MIN(2,scale)))];
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    [self applyPosition:i];
    [CATransaction commit];
}
- (void)refreshKeys {
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    for (NSInteger i=0; i<16; i++) [self applyPosition:i];
    [CATransaction commit];
}
- (void)layoutSubviews {
    [super layoutSubviews];
    self.editButton.frame = CGRectMake(self.safeAreaInsets.left+6,self.safeAreaInsets.top+5,84,36);
    CGFloat left = CGRectGetMaxX(self.editButton.frame) + 6;
    CGFloat width = MIN(210, self.bounds.size.width - self.safeAreaInsets.right - left - 8);
    self.sensitivityLabel.frame = CGRectMake(left, self.safeAreaInsets.top, width, 20);
    self.sensitivitySlider.frame = CGRectMake(left, self.safeAreaInsets.top + 18, width, 30);
    [self refreshKeys];
}
- (NSInteger)keyAt:(CGPoint)p original:(BOOL)original {
    NSInteger best = -1;
    CGFloat nearest = CGFLOAT_MAX;
    for (NSInteger i=0; i<16; i++) {
        CAShapeLayer *key = [self key:i];
        if (!key.path || key.hidden || key.superlayer.hidden) continue;
        CGPoint q = original ? p : [key convertPoint:p fromLayer:self.pad.layer];
        CGRect box = CGPathGetBoundingBox(key.path);
        BOOL inside = CGPathContainsPoint(key.path,NULL,q,false);
        if (!inside && !CGRectContainsPoint(CGRectInset(box,-3,-3),q)) continue;
        CGFloat distance = hypot(q.x-CGRectGetMidX(box),q.y-CGRectGetMidY(box));
        if (inside) distance -= 1000;
        if (distance < nearest) { best=i; nearest=distance; }
    }
    return best;
}
- (UIView *)hitTest:(CGPoint)p withEvent:(UIEvent *)event {
    if (!self.pad || self.hidden || !CGRectContainsPoint(self.bounds,p)) return nil;
    CAShapeLayer *first = [self key:0];
    if (!first || first.hidden || first.superlayer.hidden) return nil;
    if (CGRectContainsPoint(self.editButton.frame,p)) return self.editButton;
    if (self.editing && CGRectContainsPoint(self.sensitivitySlider.frame,p)) return self.sensitivitySlider;
    if (self.editing || [self keyAt:p original:NO]>=0) return self;
    SEL home = sel_registerName("stickHome"), radius = sel_registerName("stickR:");
    if ([self.pad respondsToSelector:home]) {
        CGPoint c = ((CGPoint (*)(id,SEL))objc_msgSend)(self.pad,home);
        CGFloat r = ((CGFloat (*)(id,SEL,int))objc_msgSend)(self.pad,radius,0);
        if (hypot(p.x-c.x,p.y-c.y)<=r*1.4) return nil;
    }
    if (p.x >= CGRectGetMidX(self.bounds) || [self keyAt:p original:YES]>=0) return self;
    // The host also grabs touches between the original D-pad arms and face buttons.
    for (NSInteger i=0; i<16; i++) {
        if (!self.positions[[self slot:i]]) continue;
        CAShapeLayer *key = [self key:i];
        if (!key.path || key.hidden) continue;
        CGRect box = CGPathGetPathBoundingBox(key.path);
        CGFloat margin = MAX(10,MAX(box.size.width,box.size.height)*0.45);
        if (CGRectContainsPoint(CGRectInset(box,-margin,-margin),p)) return self;
    }
    return nil;
}
- (void)publish {
    ((void (*)(id,SEL))objc_msgSend)(self.pad,sel_registerName("recompute"));
}
- (void)updateSensitivity {
    ForgeTouchCamera *camera = objc_getAssociatedObject(self.pad, &cameraKey);
    camera.sensitivity = round(self.sensitivitySlider.value * 100) / 100;
    NSString *value = [NSString stringWithFormat:@"%.0f%%", camera.sensitivity * 100];
    self.sensitivitySlider.accessibilityValue = value;
    self.sensitivityLabel.text = [@"Чувствительность: " stringByAppendingString:value];
}
- (void)saveSensitivity {
    [NSUserDefaults.standardUserDefaults setDouble:self.sensitivitySlider.value
        forKey:[self.profile stringByAppendingString:@".sensitivity"]];
}
- (void)savePositions {
    [NSUserDefaults.standardUserDefaults setObject:self.positions forKey:self.profile];
    if (self.buttonPath) {
        NSData *data = [NSJSONSerialization dataWithJSONObject:self.positions options:0 error:NULL];
        if (![data writeToFile:self.buttonPath atomically:YES]) NSLog(@"NXForgeGG: button layout saved locally only");
    }
}
- (void)toggle {
    self.editing = !self.editing;
    self.sensitivitySlider.hidden = self.sensitivityLabel.hidden = !self.editing;
    if (!self.editing) [self saveSensitivity];
    [self.editButton setTitle:self.editing ? @"Готово" : @"Править" forState:UIControlStateNormal];
    if (!self.editing) [self savePositions];
}
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    ForgeTouchCamera *camera = objc_getAssociatedObject(self.pad,&cameraKey);
    for (UITouch *t in touches) {
        CGPoint p = [t locationInView:self];
        NSInteger i = [self keyAt:p original:NO];
        if (self.editing) {
            if (self.drag || i<0) continue;
            self.drag=t; self.draggedKey=i;
            CAShapeLayer *k=[self key:i]; CGRect box=CGPathGetBoundingBox(k.path);
            CGPoint c=[self.pad.layer convertPoint:CGPointMake(CGRectGetMidX(box),CGRectGetMidY(box)) fromLayer:k];
            self.grab=CGPointMake(c.x-p.x,c.y-p.y);
        } else if (i>=0) {
            [self.owners setObject:@(4 | (i<<8)) forKey:t];
        } else if (p.x>=CGRectGetMidX(self.bounds) && !camera.surfaceFinger) {
            camera.surfaceFinger=t;
        }
    }
    [self publish];
}
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    if (self.editing && self.drag && [touches containsObject:self.drag]) {
        CGPoint p=[self.drag locationInView:self];
        [self moveKey:self.draggedKey center:CGPointMake(p.x+self.grab.x,p.y+self.grab.y)
                scale:[self scaleForKey:self.draggedKey]];
    }
    [self publish];
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    ForgeTouchCamera *camera=objc_getAssociatedObject(self.pad,&cameraKey);
    for (UITouch *t in touches) {
        [self.owners removeObjectForKey:t];
        if (camera.surfaceFinger==t) camera.surfaceFinger=nil;
        if (self.drag==t) self.drag=nil;
    }
    [self publish];
}
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [self touchesEnded:touches withEvent:event];
}
@end

// Reapply after the host recalculates paths (rotation, size or controller mode).
static IMP padLayout;
static void layoutPad(UIView *pad, SEL cmd) {
    ((void (*)(id, SEL))padLayout)(pad, cmd);
    ForgeControlSurface *surface = objc_getAssociatedObject(pad, &surfaceKey);
    if (!CGRectEqualToRect(surface.frame,pad.bounds)) surface.frame = pad.bounds;
    [surface refreshKeys];
}

// The pinned host builds its own editor over the game. Keep its pause, stick,
// opacity and file handling, but select a single host layer for each gesture.
@interface ForgeKeySelection : NSObject
@property(nonatomic,weak) ForgeControlSurface *surface;
@property(nonatomic,strong) NSDictionary *before;
@property(nonatomic,strong) CAShapeLayer *outline;
@property(nonatomic) NSInteger index;
@property(nonatomic) CGPoint start;
@property(nonatomic) CGFloat scale;
@property(nonatomic) BOOL stick, portrait, pinching;
@end
@implementation ForgeKeySelection
@end

static char selectionKey;
static Ivar editorPad, editorTitle, editorSize, editorValue, editorPanel, editorBoxes, editorNames;
static IMP hostLayout, hostTap, hostPan, hostPinch, hostSize, hostReset, hostCancel, hostDone, hostDefault, hostUpdate;
typedef void (*EditorAction)(UIView *, SEL);
typedef void (*EditorInput)(UIView *, SEL, id);

static ForgeKeySelection *selection(UIView *editor) {
    ForgeKeySelection *edit = objc_getAssociatedObject(editor, &selectionKey);
    if (edit) return edit;
    UIView *pad = object_getIvar(editor, editorPad);
    ForgeControlSurface *surface = objc_getAssociatedObject(pad, &surfaceKey);
    if (!surface) return nil;
    if (surface.editing) [surface toggle];
    edit = [ForgeKeySelection new];
    edit.surface = surface;
    edit.before = [surface.positions copy];
    edit.index = -1;
    edit.outline = [CAShapeLayer layer];
    edit.outline.strokeColor = UIColor.systemYellowColor.CGColor;
    edit.outline.fillColor = nil;
    edit.outline.lineWidth = 2;
    edit.outline.lineDashPattern = @[@6,@4];
    [editor.layer insertSublayer:edit.outline atIndex:0];
    objc_setAssociatedObject(editor, &selectionKey, edit, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    return edit;
}

static void hideGroupLayers(UIView *editor, Ivar ivar, int first, int count) {
    const char *base = (const char *)(__bridge const void *)editor + ivar_getOffset(ivar);
    for (int i=first; i<count; ++i) {
        __unsafe_unretained CALayer *layer = nil;
        memcpy(&layer, base+i*sizeof(id), sizeof(id));
        layer.opacity = 0;
    }
}

static void highlight(UIView *editor, ForgeKeySelection *edit) {
    if (!edit) return;
    ForgeControlSurface *surface = edit.surface;
    NSInteger i = edit.index;
    CAShapeLayer *key = [surface key:i];
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    edit.outline.hidden = !key.path || key.hidden;
    if (!edit.outline.hidden) {
        CGRect rect = [surface.pad.layer convertRect:CGPathGetPathBoundingBox(key.path) fromLayer:key];
        if (editor.superview) rect = [editor convertRect:rect fromView:surface.pad];
        edit.outline.path = [UIBezierPath bezierPathWithRoundedRect:CGRectInset(rect,-5,-5) cornerRadius:10].CGPath;
        NSArray *names = @[@"A",@"B",@"X",@"Y",@"L3",@"R3",@"L",@"R",@"ZL",@"ZR",@"+",@"−",@"←",@"↑",@"→",@"↓"];
        UILabel *title = object_getIvar(editor,editorTitle);
        UISlider *size = object_getIvar(editor,editorSize);
        UILabel *value = object_getIvar(editor,editorValue);
        title.text = names[i];
        size.enabled = YES;
        size.value = [surface scaleForKey:i];
        value.text = [NSString stringWithFormat:@"%.0f%%",size.value*100];
    }
    [CATransaction commit];
}
static void updateEditor(UIView *editor, SEL cmd) {
    ((EditorAction)hostUpdate)(editor,cmd);
    highlight(editor,selection(editor));
}
static void layoutEditor(UIView *editor, SEL cmd) {
    ((EditorAction)hostLayout)(editor,cmd);
    ForgeKeySelection *edit = selection(editor);
    if (!edit) return;
    BOOL portrait = editor.bounds.size.height > editor.bounds.size.width;
    if (edit.portrait != portrait) {
        edit.index = -1;
        edit.stick = edit.pinching = NO;
        edit.portrait = portrait;
        ((UIView *)object_getIvar(editor,editorPanel)).alpha = 1;
        ((EditorAction)hostUpdate)(editor,sel_registerName("updatePanel"));
    }
    // Group zero is the analog stick, whose native behavior stays intact.
    hideGroupLayers(editor,editorBoxes,2,16);
    hideGroupLayers(editor,editorNames,1,8);
    [edit.surface refreshKeys];
    highlight(editor,edit);
}

static void pickButton(UIView *editor, ForgeKeySelection *edit, CGPoint point) {
    ForgeControlSurface *surface = edit.surface;
    edit.index = [surface keyAt:point original:NO];
    edit.stick = NO;
    if (edit.index < 0 && [surface.pad respondsToSelector:sel_registerName("stickHome")]) {
        CGPoint home = ((CGPoint (*)(id,SEL))objc_msgSend)(surface.pad,sel_registerName("stickHome"));
        CGFloat radius = ((CGFloat (*)(id,SEL,int))objc_msgSend)(surface.pad,sel_registerName("stickR:"),0);
        edit.stick = hypot(point.x-home.x,point.y-home.y) <= radius;
    }
    edit.start = [surface centerForKey:edit.index];
    edit.scale = [surface scaleForKey:edit.index];
    ((EditorAction)hostUpdate)(editor,sel_registerName("updatePanel"));
    highlight(editor,edit);
}
static void tapButton(UIView *editor, SEL cmd, UITapGestureRecognizer *tap) {
    ForgeKeySelection *edit = selection(editor);
    if (edit) pickButton(editor,edit,[tap locationInView:edit.surface.pad]);
    if (!edit || edit.stick) ((EditorInput)hostTap)(editor,cmd,tap);
}
static void panButton(UIView *editor, SEL cmd, UIPanGestureRecognizer *pan) {
    ForgeKeySelection *edit = selection(editor);
    if (!edit) { ((EditorInput)hostPan)(editor,cmd,pan); return; }
    if (edit.pinching) return;
    ForgeControlSurface *surface = edit.surface;
    CGPoint delta = [pan translationInView:surface.pad];
    if (pan.state == UIGestureRecognizerStateBegan) {
        CGPoint p = [pan locationInView:surface.pad];
        pickButton(editor,edit,CGPointMake(p.x-delta.x,p.y-delta.y));
    }
    if (edit.stick) { ((EditorInput)hostPan)(editor,cmd,pan); return; }
    if (edit.index < 0) return;
    BOOL moving = pan.state == UIGestureRecognizerStateBegan || pan.state == UIGestureRecognizerStateChanged;
    ((UIView *)object_getIvar(editor,editorPanel)).alpha = moving ? 0.25 : 1;
    if (pan.state == UIGestureRecognizerStateCancelled) delta = CGPointZero;
    [surface moveKey:edit.index center:CGPointMake(edit.start.x+delta.x,edit.start.y+delta.y) scale:edit.scale];
    highlight(editor,edit);
}
static void pinchButton(UIView *editor, SEL cmd, UIPinchGestureRecognizer *pinch) {
    ForgeKeySelection *edit = selection(editor);
    if (!edit) { ((EditorInput)hostPinch)(editor,cmd,pinch); return; }
    if (pinch.state == UIGestureRecognizerStateBegan) {
        CGPoint p = [pinch locationInView:edit.surface.pad];
        if ([edit.surface keyAt:p original:NO]>=0 || edit.index<0) pickButton(editor,edit,p);
        edit.scale = [edit.surface scaleForKey:edit.index];
    }
    if (edit.stick) { ((EditorInput)hostPinch)(editor,cmd,pinch); return; }
    if (edit.index<0) return;
    edit.pinching = pinch.state == UIGestureRecognizerStateBegan || pinch.state == UIGestureRecognizerStateChanged;
    ((UIView *)object_getIvar(editor,editorPanel)).alpha = edit.pinching ? 0.25 : 1;
    [edit.surface moveKey:edit.index center:[edit.surface centerForKey:edit.index] scale:edit.scale*pinch.scale];
    highlight(editor,edit);
}
static void resizeButton(UIView *editor, SEL cmd, UISlider *slider) {
    ForgeKeySelection *edit = selection(editor);
    if (!edit || edit.stick) { ((EditorInput)hostSize)(editor,cmd,slider); return; }
    if (edit.index < 0) return;
    [edit.surface moveKey:edit.index center:[edit.surface centerForKey:edit.index] scale:slider.value];
    highlight(editor,edit);
}
static void resetButtons(UIView *editor, SEL cmd) {
    ForgeKeySelection *edit = selection(editor);
    edit.index = -1;
    edit.stick = NO;
    for (NSInteger i=0; edit && i<16; i++) [edit.surface.positions removeObjectForKey:[edit.surface slot:i]];
    ((EditorAction)hostReset)(editor,cmd);
    [edit.surface refreshKeys];
    highlight(editor,edit);
}
static void finishButtons(UIView *editor, SEL cmd) {
    ForgeKeySelection *edit = selection(editor);
    BOOL cancel = cmd == sel_registerName("cancel"), global = cmd == sel_registerName("saveDefault");
    if (edit && cancel) {
        edit.surface.positions = [edit.before mutableCopy];
        [edit.surface refreshKeys];
    } else if (edit.surface) {
        NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
        [edit.surface savePositions];
        if (global) [defaults setObject:edit.surface.positions forKey:buttonDefaults];
    }
    ((EditorAction)(cancel ? hostCancel : global ? hostDefault : hostDone))(editor,cmd);
}
static void installButtonEditor(void) {
    Class cls = NSClassFromString(@"FrontTouchEditor");
    if (!cls || hostLayout || ![cls isSubclassOfClass:UIView.class]) return;
    editorPad = class_getInstanceVariable(cls,"_pad");
    editorPanel = class_getInstanceVariable(cls,"_panel");
    editorTitle = class_getInstanceVariable(cls,"_title");
    editorSize = class_getInstanceVariable(cls,"_size");
    editorValue = class_getInstanceVariable(cls,"_sizeValue");
    editorBoxes = class_getInstanceVariable(cls,"_box");
    editorNames = class_getInstanceVariable(cls,"_name");
    if (!editorPad || !editorPanel || !editorTitle || !editorSize || !editorValue || !editorBoxes || !editorNames ||
        strncmp(ivar_getTypeEncoding(editorBoxes),"[8[2@",5) || strncmp(ivar_getTypeEncoding(editorNames),"[8@",3)) return;
    struct Hook { const char *name; IMP impl; IMP *original; } hooks[] = {
        {"relayout",(IMP)layoutEditor,&hostLayout}, {"updatePanel",(IMP)updateEditor,&hostUpdate},
        {"tap:",(IMP)tapButton,&hostTap}, {"pan:",(IMP)panButton,&hostPan},
        {"pinch:",(IMP)pinchButton,&hostPinch}, {"sizeChanged:",(IMP)resizeButton,&hostSize},
        {"reset",(IMP)resetButtons,&hostReset}, {"cancel",(IMP)finishButtons,&hostCancel},
        {"done",(IMP)finishButtons,&hostDone}, {"saveDefault",(IMP)finishButtons,&hostDefault}
    };
    const size_t count = sizeof(hooks)/sizeof(hooks[0]);
    for (size_t i=0; i<count; ++i) {
        SEL sel = sel_registerName(hooks[i].name);
        Method m = class_getInstanceMethod(cls,sel);
        if (!m || m == class_getInstanceMethod(class_getSuperclass(cls),sel) ||
            method_getNumberOfArguments(m) != (strchr(hooks[i].name,':') ? 3 : 2)) return;
    }
    for (size_t i=0; i<count; ++i) {
        Method m = class_getInstanceMethod(cls,sel_registerName(hooks[i].name));
        *hooks[i].original = method_setImplementation(m,hooks[i].impl);
    }
}

void ForgeInstallTouchCamera(void *raw, NSString *gameID, NSString *buttonPath) {
    UIView *pad = (__bridge UIView *)raw;
    if (!pad || objc_getAssociatedObject(pad, &cameraKey)) return;
    Class base = object_getClass(pad);
    SEL offset = sel_registerName("knobOffset:");
    Method method = class_getInstanceMethod(base, offset);
    Ivar fingers = class_getInstanceVariable(base, "_stick");
    if (!method || !fingers || strncmp(ivar_getTypeEncoding(fingers), "[2@", 3) != 0 ||
        ![pad respondsToSelector:sel_registerName("recompute")] ||
        ![pad respondsToSelector:sel_registerName("stickR:")]) return;
    static Class cameraClass;
    if (!cameraClass) {
        cameraClass = objc_allocateClassPair(base, "ForgeCameraGamepad", 0);
        if (!cameraClass) return;
        fingersOffset = ivar_getOffset(fingers);
        originalOffset = method_getImplementation(method);
        class_addMethod(cameraClass, offset, (IMP)cameraOffset, method_getTypeEncoding(method));
        Method layout = class_getInstanceMethod(base, @selector(layoutSubviews));
        padLayout = method_getImplementation(layout);
        class_addMethod(cameraClass, @selector(layoutSubviews), (IMP)layoutPad, method_getTypeEncoding(layout));
        objc_registerClassPair(cameraClass);
    }
    if (class_getSuperclass(cameraClass) != base) return;
    ForgeTouchCamera *camera = [ForgeTouchCamera new];
    camera.pad = pad;
    camera.sensitivity = 1;
    objc_setAssociatedObject(pad, &cameraKey, camera, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    object_setClass(pad, cameraClass);
    Ivar keys = class_getInstanceVariable(base, "_key");
    Ivar owners = class_getInstanceVariable(base, "_owner");
    if (!keys || !owners || strncmp(ivar_getTypeEncoding(keys),"[16@",4)!=0) return;
    ForgeControlSurface *surface = [[ForgeControlSurface alloc] initWithFrame:pad.bounds];
    surface.pad = pad;
    surface.buttonPath = buttonPath;
    surface.keysOffset = ivar_getOffset(keys);
    surface.owners = object_getIvar(pad, owners);
    surface.profile = [@"ForgeControls." stringByAppendingString:gameID ?: NSBundle.mainBundle.bundleIdentifier ?: @"default"];
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    surface.positions = [[defaults dictionaryForKey:surface.profile] mutableCopy] ?:
                        [[defaults dictionaryForKey:buttonDefaults] mutableCopy] ?: [NSMutableDictionary dictionary];
    surface.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    surface.multipleTouchEnabled = YES;
    surface.editButton = [UIButton buttonWithType:UIButtonTypeSystem];
    [surface.editButton setTitle:@"Править" forState:UIControlStateNormal];
    surface.editButton.accessibilityLabel = @"Изменить расположение кнопок";
    [surface.editButton addTarget:surface action:@selector(toggle) forControlEvents:UIControlEventTouchUpInside];
    surface.sensitivitySlider = [UISlider new];
    surface.sensitivitySlider.minimumValue = 0.25;
    surface.sensitivitySlider.maximumValue = 3;
    NSNumber *saved = [NSUserDefaults.standardUserDefaults objectForKey:[surface.profile stringByAppendingString:@".sensitivity"]];
    surface.sensitivitySlider.value = saved ? saved.floatValue : 1;
    surface.sensitivitySlider.accessibilityLabel = @"Чувствительность камеры";
    [surface.sensitivitySlider addTarget:surface action:@selector(updateSensitivity) forControlEvents:UIControlEventValueChanged];
    surface.sensitivityLabel = [UILabel new];
    surface.sensitivityLabel.textColor = UIColor.whiteColor;
    surface.sensitivityLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightSemibold];
    surface.sensitivityLabel.backgroundColor = [UIColor.blackColor colorWithAlphaComponent:0.6];
    surface.sensitivitySlider.hidden = surface.sensitivityLabel.hidden = YES;
    [surface updateSensitivity];
    [surface addSubview:surface.sensitivityLabel];
    [surface addSubview:surface.sensitivitySlider];
    [surface addSubview:surface.editButton];
    objc_setAssociatedObject(pad, &surfaceKey, surface, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    [pad insertSubview:surface atIndex:0];
    installButtonEditor();
}
