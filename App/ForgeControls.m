#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <math.h>
#import <string.h>

// The host supplies an owned UIMenu. Its actions are rebuilt on demand.
extern void *gameapp_game_menu(void);
typedef NSArray<UIMenuElement *> *ForgeMenuRows;
typedef void (^ForgeMenuProvider)(void (^)(ForgeMenuRows));
typedef id (*ForgeMenuFactory)(id, SEL, ForgeMenuProvider);

static ForgeMenuRows lockRows(ForgeMenuRows rows, NSSet<NSString *> *titles, BOOL parentLocked) {
    NSMutableArray *result = [NSMutableArray arrayWithCapacity:rows.count];
    for (UIMenuElement *item in rows) {
        NSString *title = nil;
        if ([item isKindOfClass:UIMenu.class]) title = ((UIMenu *)item).title;
        if ([item isKindOfClass:UIAction.class]) title = ((UIAction *)item).title;
        BOOL locked = parentLocked || (title.length && [titles containsObject:title]);
        if ([item isKindOfClass:UIMenu.class]) {
            UIMenu *menu = (UIMenu *)item;
            [result addObject:[menu menuByReplacingChildren:lockRows(menu.children,titles,locked)]];
        } else if (locked && [item isKindOfClass:UIAction.class]) {
            UIAction *copy = [item copy];
            copy.attributes |= UIMenuElementAttributesDisabled;
            [result addObject:copy];
        } else {
            [result addObject:item];
        }
    }
    return result;
}

// Only capture the provider created by the pinned host's synchronous menu
// factory on the main thread. Restore both factories before UIKit displays it.
static NSSet<NSString *> *buildingMenu;
static ForgeMenuFactory cachedFactory, freshFactory;
static id wrapProvider(id receiver, SEL selector, ForgeMenuProvider provider) {
    ForgeMenuFactory make = selector == @selector(elementWithProvider:) ? cachedFactory : freshFactory;
    NSSet *titles = NSThread.isMainThread ? buildingMenu : nil;
    if (!titles || !provider) return make(receiver,selector,provider);
    return make(receiver,selector,^(void (^done)(ForgeMenuRows)) {
        provider(^(ForgeMenuRows rows) { done(lockRows(rows,titles,NO)); });
    });
}

UIMenu *ForgeGameMenu(NSArray<NSString *> *lockedTitles) {
    if (!lockedTitles.count) return (__bridge_transfer UIMenu *)gameapp_game_menu();
    NSCAssert(NSThread.isMainThread, @"Menus are built on the main thread");
    Method cached = class_getClassMethod(UIDeferredMenuElement.class,@selector(elementWithProvider:));
    Method fresh = class_getClassMethod(UIDeferredMenuElement.class,@selector(elementWithUncachedProvider:));
    if (!cached || !fresh || buildingMenu) return nil;
    NSSet *titles = [NSSet setWithArray:lockedTitles];
    cachedFactory = (ForgeMenuFactory)method_getImplementation(cached);
    freshFactory = (ForgeMenuFactory)method_getImplementation(fresh);
    buildingMenu = titles;
    UIMenu *menu;
    @try {
        method_setImplementation(cached,(IMP)wrapProvider);
        method_setImplementation(fresh,(IMP)wrapProvider);
        menu = (__bridge_transfer UIMenu *)gameapp_game_menu();
    } @finally {
        method_setImplementation(fresh,(IMP)freshFactory);
        method_setImplementation(cached,(IMP)cachedFactory);
        buildingMenu = nil;
    }
    return [menu menuByReplacingChildren:lockRows(menu.children,titles,NO)];
}

// DmGamepad in the pinned host owns the stick, camera, touch screen and
// controller state. Intercept only the keys moved by the player.
static char surfaceKey, colorKey;
static NSString *const buttonDefaults = @"ForgeControls.defaultButtons";
static UIColor *ink(NSInteger index) {
    const int colors[] = {0xffffff,0x5bdbff,0x55efa9,0xffc04d,0xff7979,0xbf95ff};
    int rgb = colors[index > 0 && index < 6 ? index : 0];
    return [UIColor colorWithRed:(rgb>>16)/255.0 green:((rgb>>8)&255)/255.0 blue:(rgb&255)/255.0 alpha:1];
}

@interface ForgeControlSurface : UIView
@property(nonatomic,weak) UIView *pad;
@property(nonatomic,strong) NSMapTable *owners;
@property(nonatomic) ptrdiff_t keysOffset;
@property(nonatomic,weak) UIButton *gear;
@property(nonatomic,strong) UIButton *drawer;
@property(nonatomic) ptrdiff_t labelsOffset;
@property(nonatomic) BOOL layoutAllowed;
@property(nonatomic) CGPoint defaultGear;
@property(nonatomic,copy) NSString *profile;
@property(nonatomic,copy) NSString *buttonPath;
@property(nonatomic,strong) NSMutableDictionary *positions;
@end

// Read the existing overlay on the main thread, after the host has resolved
// its bindings, simultaneous face keys, the D-pad and movable buttons.
static __weak ForgeControlSurface *nroSurface;
static void releasePixels(void *ctx,const void *pixels,size_t length) {
    (void)ctx;(void)length;free((void *)pixels);
}
void ForgePresentPixels(unsigned char *pixels,unsigned int width,unsigned int height) {
    static int pending;
    if (__atomic_exchange_n(&pending,1,__ATOMIC_ACQ_REL)) {free(pixels);return;}
    CGDataProviderRef provider=CGDataProviderCreateWithData(NULL,pixels,(size_t)width*height*4,releasePixels);
    if (!provider) {free(pixels);__atomic_store_n(&pending,0,__ATOMIC_RELEASE);return;}
    CGColorSpaceRef rgb=CGColorSpaceCreateDeviceRGB();
    CGImageRef image=CGImageCreate(width,height,8,32,width*4,rgb,
        kCGBitmapByteOrder32Big|kCGImageAlphaNoneSkipLast,provider,NULL,false,kCGRenderingIntentDefault);
    CGColorSpaceRelease(rgb);CGDataProviderRelease(provider);
    if (!image) {__atomic_store_n(&pending,0,__ATOMIC_RELEASE);return;}
    dispatch_async(dispatch_get_main_queue(),^{
        static CALayer *frame;
        UIView *pad=nroSurface.pad;
        if (pad) {
            [CATransaction begin];[CATransaction setDisableActions:YES];
            if (!frame) {frame=[CALayer layer];frame.contentsGravity=kCAGravityResizeAspect;}
            if (frame.superlayer!=pad.layer) [pad.layer insertSublayer:frame atIndex:0];
            frame.frame=pad.bounds;frame.contents=(__bridge id)image;
            [CATransaction commit];
        }
        CGImageRelease(image);
        __atomic_store_n(&pending,0,__ATOMIC_RELEASE);
    });
}

BOOL ForgeReadTouchPad(uint64_t *buttons,int *axes) {
    ForgeControlSurface *surface=nroSurface;
    UIView *pad=surface.pad;
    if (!pad.window || pad.hidden || pad.alpha<0.01 || !pad.userInteractionEnabled) return NO;
    const char *fields[]={"_faceBits","_dpadBits","_btnBits"};
    for (int i=0;i<3;i++) {
        Ivar field=class_getInstanceVariable(object_getClass(pad),fields[i]);
        if (!field) continue;
        const char *type=ivar_getTypeEncoding(field);
        size_t n=type && *type=='Q'?8:type && (*type=='I'||*type=='i')?4:0;
        if (!n) continue;
        uint64_t value=0;
        memcpy(&value,(const char *)(__bridge const void *)pad+ivar_getOffset(field),n);
        *buttons |= value&0xffff;
    }
    SEL center=sel_registerName("stickCentre:"), radius=sel_registerName("stickR:");
    for (UITouch *touch in surface.owners.keyEnumerator) {
        if (touch.phase==UITouchPhaseEnded || touch.phase==UITouchPhaseCancelled) continue;
        NSUInteger control=[[surface.owners objectForKey:touch] unsignedIntegerValue];
        NSUInteger kind=control&255, index=control>>8;
        if (kind==4 && index<16) *buttons|=1ull<<index;
        if (kind!=1 || index>1 || ![pad respondsToSelector:center] || ![pad respondsToSelector:radius]) continue;
        CGPoint c=((CGPoint (*)(id,SEL,int))objc_msgSend)(pad,center,(int)index);
        CGFloat r=((CGFloat (*)(id,SEL,int))objc_msgSend)(pad,radius,(int)index);
        CGPoint p=[touch locationInView:pad];
        CGFloat dx=p.x-c.x,dy=c.y-p.y,dist=hypot(dx,dy);
        if (!(r>0 && dist>r*0.08)) continue;
        CGFloat scale=32767.0/MAX(r,dist);
        axes[2*index]=(int)lrint(dx*scale);
        axes[2*index+1]=(int)lrint(dy*scale);
    }
    return YES;
}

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
- (void)openDrawer {
    [NSNotificationCenter.defaultCenter postNotificationName:@"ForgeDrawer" object:nil];
}
- (NSString *)colorSlot:(NSInteger)i { return [@"color" stringByAppendingString:[self slot:i]]; }
- (NSInteger)colorIndex:(NSInteger)i { return [self.positions[[self colorSlot:i]] firstObject] ? [self.positions[[self colorSlot:i]][0] integerValue] : 0; }
- (UIButton *)menuAt:(NSInteger)i { return i == 16 ? self.gear : i == 17 ? self.drawer : nil; }
- (CGFloat)scaleForKey:(NSInteger)i {
    NSArray *xy = self.positions[[self slot:i]];
    return xy.count >= 3 ? MAX(0.5, MIN(2, [xy[2] doubleValue])) : 1;
}
- (CGPoint)centerForKey:(NSInteger)i {
    if ([self menuAt:i]) return [self menuAt:i].center;
    CAShapeLayer *key = [self key:i];
    if (!key.path) return CGPointZero;
    CGRect r = CGPathGetPathBoundingBox(key.path);
    return [self.pad.layer convertPoint:CGPointMake(CGRectGetMidX(r),CGRectGetMidY(r)) fromLayer:key];
}
- (void)applyPosition:(NSInteger)i {
    UIButton *button = [self menuAt:i];
    if (button) {
        CGRect frame = UIEdgeInsetsInsetRect(self.bounds,self.safeAreaInsets);
        if (CGRectIsEmpty(frame)) return;
        CGPoint center = self.defaultGear;
        if (i == 17) center.y += self.gear.bounds.size.height/2 + 22;
        NSArray *coords = self.positions[[self slot:i]];
        if (coords.count >= 2) center = CGPointMake([coords[0] doubleValue]*self.bounds.size.width,[coords[1] doubleValue]*self.bounds.size.height);
        CGFloat scale = [self scaleForKey:i];
        CGFloat dx = button.bounds.size.width * scale / 2, dy = button.bounds.size.height * scale / 2;
        center.x = MAX(CGRectGetMinX(frame)+dx, MIN(CGRectGetMaxX(frame)-dx, center.x));
        center.y = MAX(CGRectGetMinY(frame)+dy, MIN(CGRectGetMaxY(frame)-dy, center.y));
        if (i == 17) {
            CGRect gear = self.gear.frame;
            CGRect proposed = CGRectMake(center.x-dx,center.y-dy,2*dx,2*dy);
            if (CGRectIntersectsRect(CGRectInset(gear,-4,-4),proposed)) {
                CGFloat below = CGRectGetMaxY(gear) + 8 + dy;
                center.x = MAX(CGRectGetMinX(frame)+dx, MIN(CGRectGetMaxX(frame)-dx,CGRectGetMidX(gear)));
                center.y = below + dy <= CGRectGetMaxY(frame) ? below : CGRectGetMinY(gear) - 8 - dy;
            }
        }
        button.transform = CGAffineTransformMakeScale(scale,scale);
        button.center = center;
        button.tintColor = ink([self colorIndex:i]);
        return;
    }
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
    // The pinned pad can keep the text beside its shape instead of inside it.
    __unsafe_unretained CATextLayer *label = nil;
    if (self.labelsOffset) memcpy(&label, (const char *)(__bridge const void *)self.pad + self.labelsOffset + i*sizeof(id), sizeof(id));
    if (label && label.superlayer == key.superlayer) {
        CGFloat factor = transform.a;
        CGPoint target = [self centerForKey:i];
        label.affineTransform = xy.count >= 2 ? CGAffineTransformMake(factor,0,0,factor,target.x-label.position.x,target.y-label.position.y) : CGAffineTransformIdentity;
    }
    NSInteger index = [self colorIndex:i];
    CAShapeLayer *tint = objc_getAssociatedObject(key,&colorKey);
    if (!index) { [tint removeFromSuperlayer]; return; }
    if (!tint) {
        tint = [CAShapeLayer layer];
        objc_setAssociatedObject(key,&colorKey,tint,OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    }
    if (!tint.superlayer) [key insertSublayer:tint atIndex:0];
    tint.path = key.path;
    tint.fillColor = [ink(index) colorWithAlphaComponent:0.22].CGColor;
    tint.strokeColor = [ink(index) colorWithAlphaComponent:0.7].CGColor;
}
- (void)moveKey:(NSInteger)i center:(CGPoint)p scale:(CGFloat)scale {
    CGSize size = self.bounds.size;
    if (size.width<=0 || size.height<=0 || i<0 || i>=18) return;
    self.positions[[self slot:i]] = @[@(MIN(1,MAX(0,p.x/size.width))), @(MIN(1,MAX(0,p.y/size.height))), @(MAX(0.5,MIN(2,scale)))];
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    [self applyPosition:i];
    if (i == 16) [self applyPosition:17];
    [CATransaction commit];
}
- (void)refreshKeys {
    [CATransaction begin]; [CATransaction setDisableActions:YES];
    for (NSInteger i=0; i<18; i++) [self applyPosition:i];
    [CATransaction commit];
}
- (void)layoutSubviews {
    [super layoutSubviews];
    [self refreshKeys];
}
- (NSInteger)keyAt:(CGPoint)p original:(BOOL)original {
    if (!original) {
        for (NSInteger i=17; i>=16; --i) {
            UIButton *button = [self menuAt:i];
            if (!button.hidden && CGRectContainsPoint(button.frame,p)) return i;
        }
    }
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
    NSInteger hit = [self keyAt:p original:NO];
    if (hit >= 16) return [self menuAt:hit];
    if (hit >= 0 && self.positions[[self slot:hit]]) return self;
    NSInteger old = [self keyAt:p original:YES];
    if (old >= 0 && self.positions[[self slot:old]]) return self;
    return nil;
}
- (void)publish {
    ((void (*)(id,SEL))objc_msgSend)(self.pad,sel_registerName("recompute"));
}
- (void)savePositions {
    [NSUserDefaults.standardUserDefaults setObject:self.positions forKey:self.profile];
    if (self.buttonPath) {
        NSData *data = [NSJSONSerialization dataWithJSONObject:self.positions options:0 error:NULL];
        if (![data writeToFile:self.buttonPath atomically:YES]) NSLog(@"NXForgeGG: button layout saved locally only");
    }
}
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    for (UITouch *t in touches) {
        NSInteger i = [self keyAt:[t locationInView:self] original:NO];
        // DmGamepad uses C_BTN in the low byte and the Switch bit index above it.
        if (i >= 0 && i < 16) [self.owners setObject:@(4 | (i<<8)) forKey:t];
    }
    [self publish];
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    for (UITouch *t in touches) [self.owners removeObjectForKey:t];
    [self publish];
}
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [self touchesEnded:touches withEvent:event];
}
@end

// Reapply after the host recalculates paths (rotation, size or controller mode).
static IMP padLayout, padHit;
static UIView *hitPad(UIView *pad, SEL cmd, CGPoint p, UIEvent *event) {
    ForgeControlSurface *surface = objc_getAssociatedObject(pad, &surfaceKey);
    if (surface && !pad.hidden && pad.userInteractionEnabled && pad.alpha > 0.01) {
        if (CGRectContainsPoint(surface.drawer.frame,p)) return surface.drawer;
        UIView *hit = [surface hitTest:p withEvent:event];
        if (hit) return hit;
    }
    UIView *hit = ((UIView *(*)(id,SEL,CGPoint,UIEvent *))padHit)(pad,cmd,p,event);
    return hit;
}
static void layoutPad(UIView *pad, SEL cmd) {
    ((void (*)(id, SEL))padLayout)(pad, cmd);
    ForgeControlSurface *surface = objc_getAssociatedObject(pad, &surfaceKey);
    if (!surface) return;
    if (!CGRectEqualToRect(surface.frame,pad.bounds)) surface.frame = pad.bounds;
    SEL home = sel_registerName("defaultMenuCenter");
    if ([pad respondsToSelector:home]) surface.defaultGear = ((CGPoint (*)(id,SEL))objc_msgSend)(pad,home);
    else if (CGPointEqualToPoint(surface.defaultGear,CGPointZero)) surface.defaultGear = surface.gear.center;
    if (CGPointEqualToPoint(surface.defaultGear,CGPointZero)) surface.defaultGear = CGPointMake(CGRectGetMidX(pad.bounds), pad.safeAreaInsets.top + 22);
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
@property(nonatomic,weak) UIView *panel;
@property(nonatomic,strong) UIButton *colorButton;
@property(nonatomic) CGPoint offset;
@end
@implementation ForgeKeySelection
- (void)positionPanel {
    UIView *panel = self.panel, *parent = panel.superview;
    if (!parent || CGRectIsEmpty(panel.bounds)) return;
    CGRect area = UIEdgeInsetsInsetRect(parent.bounds,parent.safeAreaInsets);
    CGFloat x = (area.size.width-panel.bounds.size.width)/2;
    CGFloat y = (area.size.height-panel.bounds.size.height)/2;
    CGFloat cx = CGRectGetMidX(area)-panel.center.x, cy = CGRectGetMidY(area)-panel.center.y;
    _offset.x = MAX(cx-MAX(0,x),MIN(cx+MAX(0,x),_offset.x));
    _offset.y = MAX(cy-MAX(0,y),MIN(cy+MAX(0,y),_offset.y));
    panel.transform = CGAffineTransformMakeTranslation(_offset.x,_offset.y);
}
- (void)dragPanel:(UIPanGestureRecognizer *)pan {
    CGPoint motion = [pan translationInView:self.panel.superview];
    [pan setTranslation:CGPointZero inView:self.panel.superview];
    _offset.x += motion.x; _offset.y += motion.y;
    [self positionPanel];
}
- (void)cycleTint {
    if (self.index < 0) return;
    NSInteger i = self.index;
    NSInteger next = ([self.surface colorIndex:i] + 1) % 6;
    self.surface.positions[[self.surface colorSlot:i]] = @[@(next)];
    self.colorButton.tintColor = ink(next);
    [self.surface refreshKeys];
}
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
    if (!surface.layoutAllowed) return nil;
    edit = [ForgeKeySelection new];
    edit.surface = surface;
    edit.before = [surface.positions copy];
    edit.index = -1;
    edit.panel = object_getIvar(editor,editorPanel);
    UILabel *title = object_getIvar(editor,editorTitle);
    title.userInteractionEnabled = YES;
    title.accessibilityHint = @"Перетяни заголовок, чтобы переместить панель";
    [title addGestureRecognizer:[[UIPanGestureRecognizer alloc] initWithTarget:edit action:@selector(dragPanel:)]];
    if ([title.superview isKindOfClass:UIStackView.class]) {
        UIButton *color = [UIButton buttonWithType:UIButtonTypeSystem];
        [color setImage:[UIImage systemImageNamed:@"paintpalette.fill"] forState:UIControlStateNormal];
        color.accessibilityLabel = @"Сменить цвет кнопки";
        [color addTarget:edit action:@selector(cycleTint) forControlEvents:UIControlEventTouchUpInside];
        [(UIStackView *)title.superview addArrangedSubview:color];
        [color.widthAnchor constraintEqualToConstant:38].active = YES;
        edit.colorButton = color;
    }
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
    UIButton *button = [surface menuAt:i];
    edit.outline.hidden = button ? button.hidden : !key.path || key.hidden;
    edit.colorButton.enabled = !edit.outline.hidden;
    edit.colorButton.tintColor = ink([surface colorIndex:i]);
    if (!edit.outline.hidden) {
        CGRect rect = button ? button.frame : [surface.pad.layer convertRect:CGPathGetPathBoundingBox(key.path) fromLayer:key];
        if (editor.superview) rect = [editor convertRect:rect fromView:surface.pad];
        edit.outline.path = [UIBezierPath bezierPathWithRoundedRect:CGRectInset(rect,-5,-5) cornerRadius:10].CGPath;
        NSArray *names = @[@"A",@"B",@"X",@"Y",@"L3",@"R3",@"L",@"R",@"ZL",@"ZR",@"+",@"−",@"←",@"↑",@"→",@"↓",@"Меню",@"Панель"];
        UILabel *title = object_getIvar(editor,editorTitle);
        UISlider *size = object_getIvar(editor,editorSize);
        UILabel *value = object_getIvar(editor,editorValue);
        title.text = [@"⠿  " stringByAppendingString:names[i]];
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
    [edit positionPanel];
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
    for (NSInteger i=0; edit && i<18; i++) {
        [edit.surface.positions removeObjectForKey:[edit.surface slot:i]];
        [edit.surface.positions removeObjectForKey:[edit.surface colorSlot:i]];
    }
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

BOOL ForgeInstallControls(void *raw, NSString *gameID, NSString *buttonPath,
                          NSArray<NSString *> *lockedTitles, BOOL layoutAllowed) {
    UIView *pad = (__bridge UIView *)raw;
    if (!pad) return NO;
    Class base = object_getClass(pad);
    Ivar keys = class_getInstanceVariable(base, "_key");
    Ivar labels = class_getInstanceVariable(base, "_label");
    Ivar owners = class_getInstanceVariable(base, "_owner");
    Ivar menu = class_getInstanceVariable(base, "_menu");
    UIButton *gear = menu ? object_getIvar(pad,menu) : nil;
    if (lockedTitles.count && gear) gear.menu = ForgeGameMenu(lockedTitles);
    if (!layoutAllowed) {
        for (UIGestureRecognizer *gesture in gear.gestureRecognizers) {
            if ([gesture isKindOfClass:UIPanGestureRecognizer.class]) gesture.enabled = NO;
        }
    }
    if (!keys || !owners || !gear || strncmp(ivar_getTypeEncoding(keys),"[16@",4) ||
        ![pad respondsToSelector:sel_registerName("recompute")] ||
        ![pad respondsToSelector:sel_registerName("stickR:")] ||
        ![object_getIvar(pad,owners) isKindOfClass:NSMapTable.class]) return NO;
    static Class controlsClass;
    if (!controlsClass) {
        controlsClass = objc_allocateClassPair(base, "ForgeIndividualGamepad", 0);
        if (!controlsClass) return NO;
        Method layout = class_getInstanceMethod(base, @selector(layoutSubviews));
        padLayout = method_getImplementation(layout);
        class_addMethod(controlsClass, @selector(layoutSubviews), (IMP)layoutPad, method_getTypeEncoding(layout));
        Method hit = class_getInstanceMethod(base, @selector(hitTest:withEvent:));
        padHit = method_getImplementation(hit);
        class_addMethod(controlsClass,@selector(hitTest:withEvent:),(IMP)hitPad,method_getTypeEncoding(hit));
        objc_registerClassPair(controlsClass);
    }
    if (class_getSuperclass(controlsClass) != base) return NO;
    ForgeControlSurface *surface = [[ForgeControlSurface alloc] initWithFrame:pad.bounds];
    surface.pad = pad;
    nroSurface=surface;
    surface.gear = gear;
    surface.layoutAllowed = layoutAllowed;
    surface.buttonPath = buttonPath;
    surface.keysOffset = ivar_getOffset(keys);
    if (labels && !strncmp(ivar_getTypeEncoding(labels),"[16@",4)) surface.labelsOffset = ivar_getOffset(labels);
    surface.owners = object_getIvar(pad, owners);
    surface.profile = [@"ForgeControls." stringByAppendingString:gameID ?: NSBundle.mainBundle.bundleIdentifier ?: @"default"];
    NSUserDefaults *defaults = NSUserDefaults.standardUserDefaults;
    surface.positions = [[defaults dictionaryForKey:surface.profile] mutableCopy] ?:
                        [[defaults dictionaryForKey:buttonDefaults] mutableCopy] ?: [NSMutableDictionary dictionary];
    surface.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    surface.multipleTouchEnabled = YES;
    UIButton *drawer = [UIButton buttonWithType:UIButtonTypeSystem];
    [drawer setImage:[UIImage systemImageNamed:@"slider.horizontal.3"] forState:UIControlStateNormal];
    drawer.bounds = CGRectMake(0,0,44,28);
    drawer.layer.cornerRadius = 14;
    drawer.backgroundColor = [UIColor colorWithWhite:0.15 alpha:0.58];
    drawer.accessibilityLabel = @"Панель игры";
    drawer.accessibilityIdentifier = @"player-drawer-trigger";
    [drawer addTarget:surface action:@selector(openDrawer) forControlEvents:UIControlEventTouchUpInside];
    surface.drawer = drawer;
    objc_setAssociatedObject(pad, &surfaceKey, surface, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    object_setClass(pad, controlsClass);
    [pad insertSubview:surface atIndex:0];
    [pad addSubview:drawer];
    [pad setNeedsLayout];
    if (layoutAllowed) installButtonEditor();
    return YES;
}
