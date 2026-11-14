#import "overview-panel.h"
#import "panel-style.h"
#import "control-panel.h"
#import <ScreenCaptureKit/ScreenCaptureKit.h>
#import <ApplicationServices/ApplicationServices.h>
#include <dlfcn.h>
#include <unistd.h>

// Read-only SkyLight metadata, also used by yabai (src/misc/extern.h).
// Switching uses the user's existing horizontal Space shortcuts, with readback.
static int (*connectionID)(void);
static CFArrayRef (*copyDisplays)(int);
static CFArrayRef (*copyWindowSpaces)(int,int,CFArrayRef);
static NSPanel *panel;
static NSArray<NSMutableDictionary *> *spaces;
static NSMutableArray<NSButton *> *cards;
static NSString *displayIdentifier,*overviewError;
static NSArray<NSDictionary *> *displayGroups;
static NSTextField *feedback;
static dispatch_block_t afterSwitch;
static NSUInteger revision,selection,images;
static BOOL capturePending,switching;
static double openedAt;
static id outsideMonitor;

static NSArray *displays(void) {
    static dispatch_once_t once;
    dispatch_once(&once,^{
        void *lib=dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",RTLD_LAZY);
        if(lib){connectionID=dlsym(lib,"SLSMainConnectionID");copyDisplays=dlsym(lib,"SLSCopyManagedDisplaySpaces");copyWindowSpaces=dlsym(lib,"SLSCopySpacesForWindows");}
    });
    return connectionID && copyDisplays ? CFBridgingRelease(copyDisplays(connectionID())) : @[];
}
static NSDictionary *displayNamed(NSString *identifier) {
    for(NSDictionary *display in displays())if([display[@"Display Identifier"] isEqual:identifier])return display;
    return nil;
}
static NSInteger spaceIndex(NSArray *list,NSNumber *identifier) {
    for(NSUInteger i=0;i<list.count;i++)if([list[i][@"ManagedSpaceID"] isEqual:identifier])return (NSInteger)i;
    return NSNotFound;
}
static BOOL includeSpace(NSDictionary *space,NSSet *occupied) {
    return [space[@"fullscreen"] boolValue] || [occupied containsObject:space[@"ManagedSpaceID"]];
}
static NSRect cardFrame(NSUInteger index,NSUInteger columns,CGFloat width) {
    CGFloat cardWidth=(width-56-(columns-1)*16)/columns;
    return NSMakeRect(28+(index%columns)*(cardWidth+16),80+(index/columns)*204,cardWidth,188);
}
static void failOverview(NSString *code,NSString *message) {
    switching=NO;afterSwitch=nil;overviewError=code;feedback.stringValue=message;
    [panel orderFrontRegardless];[panel makeKeyWindow];
}
static id axValue(id element,CFStringRef key) {
    CFTypeRef value=NULL;if(!element || AXUIElementCopyAttributeValue((__bridge AXUIElementRef)element,key,&value)!=kAXErrorSuccess)return nil;
    return CFBridgingRelease(value);
}
static NSDictionary *fullscreenTile(NSDictionary *space) {
    NSArray *tiles=[space[@"TileLayoutManager"] isKindOfClass:NSDictionary.class] ? space[@"TileLayoutManager"][@"TileSpaces"] : nil;
    return [tiles isKindOfClass:NSArray.class] && [tiles.firstObject isKindOfClass:NSDictionary.class] ? tiles.firstObject : nil;
}
static NSNumber *fullscreenWindowID(NSDictionary *space,NSArray *occupants) {
    NSDictionary *tile=fullscreenTile(space),*window=[occupants.firstObject isKindOfClass:NSDictionary.class] ? occupants.firstObject : nil;
    for(NSNumber *candidate in @[space[@"fs_wid"]?:NSNull.null,tile[@"fs_wid"]?:NSNull.null,tile[@"TileWindowID"]?:NSNull.null,window[(id)kCGWindowNumber]?:NSNull.null])
        if([candidate isKindOfClass:NSNumber.class] && candidate.unsignedIntValue)return candidate;
    return nil;
}
static NSNumber *fullscreenPID(NSDictionary *space,NSArray *occupants) {
    NSDictionary *tile=fullscreenTile(space),*window=[occupants.firstObject isKindOfClass:NSDictionary.class] ? occupants.firstObject : nil;
    for(NSNumber *candidate in @[space[@"pid"]?:NSNull.null,tile[@"pid"]?:NSNull.null,window[(id)kCGWindowOwnerPID]?:NSNull.null])
        if([candidate isKindOfClass:NSNumber.class] && candidate.intValue>0)return candidate;
    return nil;
}
static pid_t entryPID(NSDictionary *entry) {
    pid_t pid=[entry[@"pid"] intValue];if(pid>0)return pid;
    NSRunningApplication *app=entry[@"app"];return (app && !app.terminated && app.processIdentifier>0) ? app.processIdentifier : 0;
}
static void activateEntryProcess(NSDictionary *entry) {
    NSRunningApplication *app=entry[@"app"];if(app && !app.terminated){[app unhide];[app activateWithOptions:0];}
    pid_t pid=entryPID(entry);if(pid<=0)return;
    id root=CFBridgingRelease(AXUIElementCreateApplication(pid));
    if(root){AXUIElementSetMessagingTimeout((__bridge AXUIElementRef)root,.25);AXUIElementSetAttributeValue((__bridge AXUIElementRef)root,kAXFrontmostAttribute,kCFBooleanTrue);}
}
static id exactAXWindow(NSDictionary *entry) {
    pid_t pid=entryPID(entry);if(pid<=0 || !entry[@"window_id"])return nil;
    AXError (*windowID)(AXUIElementRef,CGWindowID *)=dlsym(RTLD_DEFAULT,"_AXUIElementGetWindow");if(!windowID)return nil;
    id root=CFBridgingRelease(AXUIElementCreateApplication(pid));AXUIElementSetMessagingTimeout((__bridge AXUIElementRef)root,.25);
    NSMutableArray *candidates=NSMutableArray.new;id list=axValue(root,kAXWindowsAttribute);if([list isKindOfClass:NSArray.class])[candidates addObjectsFromArray:list];
    id mainWin=axValue(root,kAXMainWindowAttribute);if(mainWin && ![candidates containsObject:mainWin])[candidates addObject:mainWin];
    id focusedWin=axValue(root,kAXFocusedWindowAttribute);if(focusedWin && ![candidates containsObject:focusedWin])[candidates addObject:focusedWin];
    for(id window in candidates){CGWindowID identifier=0;if(windowID((__bridge AXUIElementRef)window,&identifier)==kAXErrorSuccess && identifier==[entry[@"window_id"] unsignedIntValue])return window;}
    if([entry[@"fullscreen"] boolValue] && candidates.count==1)return candidates.firstObject;
    return nil;
}
static id resolveAXWindow(NSDictionary *entry,double timeout) {
    activateEntryProcess(entry);
    double end=NSProcessInfo.processInfo.systemUptime+timeout;
    do{id window=exactAXWindow(entry);if(window)return window;[NSThread sleepForTimeInterval:.04];}while(NSProcessInfo.processInfo.systemUptime<end);
    return nil;
}
static NSScreen *screenNamed(NSString *identifier) {
    for(NSScreen *screen in NSScreen.screens){CGDirectDisplayID display=[screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue];CFUUIDRef uuid=CGDisplayCreateUUIDFromDisplayID(display);
        NSString *name=uuid ? CFBridgingRelease(CFUUIDCreateString(NULL,uuid)) : nil;if(uuid)CFRelease(uuid);if([name isEqual:identifier])return screen;}
    return nil;
}
static void redrawSelection(void) {for(NSButton *card in cards)card.needsDisplay=YES;}
static void chooseSpace(NSUInteger index);
static void moveWindowToScreen(NSDictionary *entry,NSScreen *screen);
static void beginEntrySwitch(NSDictionary *entry,dispatch_block_t completion);
@interface OverviewPanel : NSPanel
@end
@implementation OverviewPanel
- (BOOL)canBecomeKeyWindow {return YES;}
- (void)keyDown:(NSEvent *)event {
    if(event.keyCode==53){DFOverviewHide();return;}
    if(!spaces.count || switching)return;
    if(event.keyCode==36 || event.keyCode==76){chooseSpace(selection);return;}
    NSInteger delta=0;
    if(event.keyCode==123)delta=-1;else if(event.keyCode==124)delta=1;
    else if(event.keyCode==125)delta=MIN(3,spaces.count);else if(event.keyCode==126)delta=-(NSInteger)MIN(3,spaces.count);
    else if(event.characters.length==1){NSInteger digit=event.characters.integerValue;if(digit>0 && digit<=9 && (NSUInteger)digit<=spaces.count){chooseSpace(digit-1);return;}}
    if(delta){selection=(selection+spaces.count+delta)%spaces.count;redrawSelection();}
}
@end
@interface OverviewSurface : NSView
@end
@implementation OverviewSurface
- (BOOL)isFlipped {return YES;}
- (BOOL)acceptsFirstResponder {return YES;}
- (void)keyDown:(NSEvent *)event {[self.window keyDown:event];}
- (void)drawRect:(__unused NSRect)rect {
    NSBezierPath *shape=[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds,1,1) xRadius:22 yRadius:22];
    [DFPanelColor(0x11151d) setFill];[shape fill];[DFPanelColor(0x2a3447) setStroke];[shape stroke];
}
@end
@interface DisplayDropZone : NSView <NSDraggingDestination>
@property NSScreen *targetScreen;
@property NSString *displayIdentifier;
@property NSString *titleText;
@property BOOL highlighted;
@end
@interface SpaceCard : DFPanelButton <NSDraggingSource,NSDraggingDestination>
@property NSUInteger index;
@property (weak) DisplayDropZone *dropZone;
@end
@implementation SpaceCard
- (instancetype)initWithFrame:(NSRect)frame {self=[super initWithFrame:frame];if(self)[self registerForDraggedTypes:@[@"local.dotfiles.desktop.window"]];return self;}
- (BOOL)isFlipped {return YES;}
- (BOOL)acceptsCardDrag:(id<NSDraggingInfo>)sender {
    SpaceCard *source=sender.draggingSource;
    return [source isKindOfClass:SpaceCard.class] && source.index<spaces.count && self.index<spaces.count
        && ![spaces[source.index][@"display"] isEqual:spaces[self.index][@"display"]];
}
- (void)drawRect:(__unused NSRect)rect {
    if(self.index>=spaces.count)return;
    NSDictionary *entry=spaces[self.index];NSRect bounds=NSInsetRect(self.bounds,1,1);
    NSBezierPath *shape=[NSBezierPath bezierPathWithRoundedRect:bounds xRadius:12 yRadius:12];
    [DFPanelColor(0x202735) setFill];[shape fill];
    [DFPanelColor(self.index==selection || self.hovered ? 0xb8a6ff : 0x2a3447) setStroke];shape.lineWidth=self.index==selection ? 2 : 1;[shape stroke];
    NSRect preview=NSMakeRect(10,10,bounds.size.width-18,126);
    NSImage *image=entry[@"image"],*icon=[entry[@"app"] icon];
    [NSGraphicsContext saveGraphicsState];[[NSBezierPath bezierPathWithRoundedRect:preview xRadius:8 yRadius:8] addClip];
    if(image){CGFloat scale=MIN(preview.size.width/image.size.width,preview.size.height/image.size.height);
        [image drawInRect:NSMakeRect(NSMidX(preview)-image.size.width*scale/2,NSMidY(preview)-image.size.height*scale/2,image.size.width*scale,image.size.height*scale) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:YES hints:nil];}
    else if(icon)[icon drawInRect:NSMakeRect(NSMidX(preview)-24,NSMidY(preview)-24,48,48) fromRect:NSZeroRect operation:NSCompositingOperationSourceOver fraction:1 respectFlipped:YES hints:nil];
    else {NSImage *symbol=[NSImage imageWithSystemSymbolName:@"rectangle.on.rectangle" accessibilityDescription:@"Desktop"];
        [symbol drawInRect:NSMakeRect(NSMidX(preview)-20,NSMidY(preview)-16,40,32)];}
    [NSGraphicsContext restoreGraphicsState];
    NSMutableParagraphStyle *style=NSMutableParagraphStyle.new;style.lineBreakMode=NSLineBreakByTruncatingTail;
    [entry[@"title"] drawInRect:NSMakeRect(12,143,bounds.size.width-24,18) withAttributes:@{NSFontAttributeName:[NSFont systemFontOfSize:13 weight:NSFontWeightSemibold],NSForegroundColorAttributeName:DFPanelColor(0xe6edf7),NSParagraphStyleAttributeName:style}];
    NSString *detail=[entry[@"desktop"] stringByAppendingString:[entry[@"current"] boolValue] ? @" · current" : @""];
    [[NSString stringWithFormat:@"%lu   %@",(unsigned long)self.index+1,detail] drawAtPoint:NSMakePoint(12,166) withAttributes:@{NSFontAttributeName:[NSFont systemFontOfSize:10],NSForegroundColorAttributeName:DFPanelColor(0x94a3b8)}];
}
- (void)choose:(__unused id)sender {chooseSpace(self.index);}
- (void)mouseDown:(NSEvent *)event {
    if(self.index>=spaces.count)return;NSPoint start=event.locationInWindow;
    while(YES){NSEvent *next=[self.window nextEventMatchingMask:NSEventMaskLeftMouseDragged|NSEventMaskLeftMouseUp];if(!next)return;
        if(next.type==NSEventTypeLeftMouseUp){chooseSpace(self.index);return;}
        if(hypot(next.locationInWindow.x-start.x,next.locationInWindow.y-start.y)<6)continue;
        if(!spaces[self.index][@"window_id"])return;
        NSPasteboardItem *item=NSPasteboardItem.new;[item setString:[NSString stringWithFormat:@"%lu:%lu",(unsigned long)revision,(unsigned long)self.index] forType:@"local.dotfiles.desktop.window"];
        NSDraggingItem *drag=[[NSDraggingItem alloc] initWithPasteboardWriter:item];NSImage *icon=[spaces[self.index][@"app"] icon] ?: [NSImage imageWithSystemSymbolName:@"macwindow" accessibilityDescription:nil];
        NSPoint point=[self convertPoint:next.locationInWindow fromView:nil];[drag setDraggingFrame:NSMakeRect(point.x-24,point.y-24,48,48) contents:icon];
        [self beginDraggingSessionWithItems:@[drag] event:next source:self];return;
    }
}
- (NSDragOperation)draggingSession:(__unused NSDraggingSession *)session sourceOperationMaskForDraggingContext:(__unused NSDraggingContext)context {return NSDragOperationMove;}
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender {
    if(![self acceptsCardDrag:sender])return NSDragOperationNone;
    self.dropZone.highlighted=YES;self.dropZone.needsDisplay=YES;return NSDragOperationMove;
}
- (void)draggingExited:(__unused id<NSDraggingInfo>)sender {self.dropZone.highlighted=NO;self.dropZone.needsDisplay=YES;}
- (BOOL)prepareForDragOperation:(id<NSDraggingInfo>)sender {return [self acceptsCardDrag:sender];}
- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
    self.dropZone.highlighted=NO;self.dropZone.needsDisplay=YES;SpaceCard *source=sender.draggingSource;if(![self acceptsCardDrag:sender])return NO;
    NSString *token=[sender.draggingPasteboard stringForType:@"local.dotfiles.desktop.window"];
    if(![token isEqual:[NSString stringWithFormat:@"%lu:%lu",(unsigned long)revision,(unsigned long)source.index]])return NO;
    moveWindowToScreen(spaces[source.index],self.dropZone.targetScreen ?: screenNamed(spaces[self.index][@"display"]));return YES;
}
- (void)moveMenu:(NSMenuItem *)item {if([item.representedObject[@"revision"] unsignedIntegerValue]==revision)moveWindowToScreen(item.representedObject[@"entry"],item.representedObject[@"screen"]);}
- (NSMenu *)menuForEvent:(__unused NSEvent *)event {
    if(self.index>=spaces.count)return nil;NSDictionary *entry=spaces[self.index];NSMenu *menu=NSMenu.new;
    for(NSDictionary *group in displayGroups)if(![group[@"identifier"] isEqual:entry[@"display"]]){
        NSMenuItem *item=[[NSMenuItem alloc] initWithTitle:[@"Move to " stringByAppendingString:group[@"name"]] action:@selector(moveMenu:) keyEquivalent:@""];item.target=self;
        item.representedObject=@{@"entry":entry,@"screen":group[@"screen"],@"revision":@(revision)};[menu addItem:item];
    }
    if(!menu.itemArray.count){NSMenuItem *item=[[NSMenuItem alloc] initWithTitle:@"Connect another display to move this window" action:nil keyEquivalent:@""];item.enabled=NO;[menu addItem:item];}return menu;
}
@end
@implementation DisplayDropZone
- (instancetype)initWithFrame:(NSRect)frame {self=[super initWithFrame:frame];if(self)[self registerForDraggedTypes:@[@"local.dotfiles.desktop.window"]];return self;}
- (BOOL)isFlipped {return YES;}
- (BOOL)acceptsCardDrag:(id<NSDraggingInfo>)sender {
    SpaceCard *card=sender.draggingSource;
    return [card isKindOfClass:SpaceCard.class] && card.index<spaces.count && ![spaces[card.index][@"display"] isEqual:self.displayIdentifier];
}
- (void)drawRect:(__unused NSRect)rect {
    if(self.highlighted){
        NSBezierPath *outline=[NSBezierPath bezierPathWithRoundedRect:NSInsetRect(self.bounds,1,1) xRadius:12 yRadius:12];
        [[DFPanelColor(0xb8a6ff) colorWithAlphaComponent:.06] setFill];[outline fill];
        [DFPanelColor(0xb8a6ff) setStroke];outline.lineWidth=1.5;[outline stroke];
    }
    NSBezierPath *shape=[NSBezierPath bezierPathWithRoundedRect:NSMakeRect(1,1,self.bounds.size.width-2,42) xRadius:10 yRadius:10];
    [DFPanelColor(self.highlighted ? 0x29313b : 0x202735) setFill];[shape fill];[DFPanelColor(self.highlighted ? 0xb8a6ff : 0x2a3447) setStroke];[shape stroke];
    NSMutableParagraphStyle *style=NSMutableParagraphStyle.new;style.lineBreakMode=NSLineBreakByTruncatingTail;
    [self.titleText drawInRect:NSMakeRect(13,13,self.bounds.size.width-26,20) withAttributes:@{NSFontAttributeName:[NSFont systemFontOfSize:12 weight:NSFontWeightSemibold],NSForegroundColorAttributeName:DFPanelColor(0xe6edf7),NSParagraphStyleAttributeName:style}];
}
- (NSDragOperation)draggingEntered:(id<NSDraggingInfo>)sender {if(![self acceptsCardDrag:sender])return NSDragOperationNone;self.highlighted=YES;self.needsDisplay=YES;return NSDragOperationMove;}
- (void)draggingExited:(__unused id<NSDraggingInfo>)sender {self.highlighted=NO;self.needsDisplay=YES;}
- (BOOL)prepareForDragOperation:(id<NSDraggingInfo>)sender {return [self acceptsCardDrag:sender];}
- (BOOL)performDragOperation:(id<NSDraggingInfo>)sender {
    self.highlighted=NO;self.needsDisplay=YES;SpaceCard *card=sender.draggingSource;if(![self acceptsCardDrag:sender])return NO;
    NSString *token=[sender.draggingPasteboard stringForType:@"local.dotfiles.desktop.window"];
    if(![token isEqual:[NSString stringWithFormat:@"%lu:%lu",(unsigned long)revision,(unsigned long)card.index]])return NO;
    moveWindowToScreen(spaces[card.index],self.targetScreen);return YES;
}
@end
@interface OverviewActions : NSObject
- (void)close:(id)sender;
- (void)displayControls:(id)sender;
@end
@implementation OverviewActions
- (void)close:(__unused id)sender {DFOverviewHide();}
- (void)displayControls:(__unused id)sender {
    DFOverviewHide();NSTask *task=NSTask.new;NSString *python=[NSFileManager.defaultManager isExecutableFileAtPath:@"/opt/homebrew/bin/python3"] ? @"/opt/homebrew/bin/python3" : @"/usr/bin/python3";
    task.executableURL=[NSURL fileURLWithPath:python];NSString *config=NSProcessInfo.processInfo.environment[@"XDG_CONFIG_HOME"] ?: [NSHomeDirectory() stringByAppendingPathComponent:@".config"];
    task.arguments=@[@"-B",[config stringByAppendingPathComponent:@"sketchybar/plugins/controls.py"],@"click",@"brightness"];task.standardOutput=NSFileHandle.fileHandleWithNullDevice;task.standardError=NSFileHandle.fileHandleWithNullDevice;[task launchAndReturnError:nil];
}
@end
static OverviewActions *actions;
static void heading(NSView *view,NSString *text,NSRect frame,CGFloat size,unsigned color) {
    NSTextField *field=[NSTextField labelWithString:text];field.frame=frame;field.font=[NSFont systemFontOfSize:size weight:NSFontWeightMedium];field.textColor=DFPanelColor(color);[view addSubview:field];
}
static void switchStep(NSNumber *target,NSString *display,NSUInteger attempt,NSUInteger token) {
    if(token!=revision || !switching)return;
    NSDictionary *live=displayNamed(display);NSArray *list=live[@"Spaces"];
    NSInteger from=spaceIndex(list,live[@"Current Space"][@"ManagedSpaceID"]),to=spaceIndex(list,target);
    if(from==to && from!=NSNotFound){dispatch_block_t completion=afterSwitch;afterSwitch=nil;if(completion)completion();else DFOverviewHide();return;}
    if(from==NSNotFound || to==NSNotFound || attempt>=32 || !AXIsProcessTrusted()){
        failOverview(@"switch_unavailable",@"Could not reach that workspace. Your windows have not been moved.");return;
    }
    BOOL right=to>from;
    NSDictionary *hotkeys=CFBridgingRelease(CFPreferencesCopyAppValue(CFSTR("AppleSymbolicHotKeys"),CFSTR("com.apple.symbolichotkeys")));
    NSDictionary *binding=hotkeys[right ? @"81" : @"79"];
    if(binding[@"enabled"] && ![binding[@"enabled"] boolValue]){failOverview(@"space_shortcut_disabled",@"Horizontal desktop switching is disabled in your keyboard settings.");return;}
    NSArray *parameters=binding[@"value"][@"parameters"];
    CGKeyCode key=right ? 124 : 123;CGEventFlags flags=kCGEventFlagMaskControl|kCGEventFlagMaskSecondaryFn|kCGEventFlagMaskNumericPad;
    if(parameters.count==3){key=[parameters[1] unsignedShortValue];flags=[parameters[2] unsignedLongLongValue]|kCGEventFlagMaskSecondaryFn|kCGEventFlagMaskNumericPad;}
    if(key>127){failOverview(@"space_shortcut_unavailable",@"The configured desktop shortcut is unavailable.");return;}
    // macOS 27 normalizes arrow flags against actual modifier state. Send a
    // complete chord, and always release only modifiers synthesized here.
    CGEventSourceRef source=CGEventSourceCreate(kCGEventSourceStateHIDSystemState);
    CGEventFlags held=CGEventSourceFlagsState(kCGEventSourceStateHIDSystemState),added=0;
    CGKeyCode codes[]={59,56,58,55};CGEventFlags masks[]={kCGEventFlagMaskControl,kCGEventFlagMaskShift,kCGEventFlagMaskAlternate,kCGEventFlagMaskCommand};
    for(NSUInteger i=0;i<4;i++)if((flags&masks[i]) && !(held&masks[i])){
        added|=masks[i];CGEventRef event=CGEventCreateKeyboardEvent(source,codes[i],true);
        if(event){CGEventSetFlags(event,held|added);CGEventPost(kCGHIDEventTap,event);CFRelease(event);usleep(12000);}
    }
    CGEventRef down=CGEventCreateKeyboardEvent(source,key,true),up=CGEventCreateKeyboardEvent(source,key,false);
    if(down && up){CGEventSetFlags(down,flags);CGEventSetFlags(up,flags);CGEventPost(kCGHIDEventTap,down);CGEventPost(kCGHIDEventTap,up);}
    if(down)CFRelease(down);if(up)CFRelease(up);usleep(12000);
    for(NSInteger i=3;i>=0;i--)if(added&masks[i]){added&=~masks[i];CGEventRef event=CGEventCreateKeyboardEvent(source,codes[i],false);if(event){CGEventSetFlags(event,held|added);CGEventPost(kCGHIDEventTap,event);CFRelease(event);}}
    if(source)CFRelease(source);
    NSNumber *before=live[@"Current Space"][@"ManagedSpaceID"];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,600*NSEC_PER_MSEC),dispatch_get_main_queue(),^{
        if(token!=revision)return;
        if([displayNamed(display)[@"Current Space"][@"ManagedSpaceID"] isEqual:before]){failOverview(@"switch_no_progress",@"The desktop switch did not complete. Try your horizontal swipe, then reopen this view.");return;}
        switchStep(target,display,attempt+1,token);
    });
}
static void activateDisplayEntry(NSDictionary *entry) {
    if(entryPID(entry)<=0)return;
    activateEntryProcess(entry);
    id window=exactAXWindow(entry);
    if(window){AXUIElementSetAttributeValue((__bridge AXUIElementRef)window,kAXMainAttribute,kCFBooleanTrue);AXUIElementPerformAction((__bridge AXUIElementRef)window,kAXRaiseAction);}
}
static void focusStep(NSDictionary *entry,NSNumber *target,NSString *display,NSUInteger attempt,NSUInteger token) {
    if(token!=revision || !switching)return;
    NSNumber *current=displayNamed(display)[@"Current Space"][@"ManagedSpaceID"];
    if([current isEqual:target]){switchStep(target,display,0,token);return;}
    if(attempt>=4){
        for(NSDictionary *candidate in spaces)if([candidate[@"display"] isEqual:display] && [candidate[@"ManagedSpaceID"] isEqual:current] && exactAXWindow(candidate)){activateDisplayEntry(candidate);break;}
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW,150*NSEC_PER_MSEC),dispatch_get_main_queue(),^{switchStep(target,display,0,token);});return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,120*NSEC_PER_MSEC),dispatch_get_main_queue(),^{focusStep(entry,target,display,attempt+1,token);});
}
static void beginEntrySwitch(NSDictionary *entry,dispatch_block_t completion) {
    NSNumber *target=entry[@"ManagedSpaceID"];NSString *display=entry[@"display"];
    if(spaceIndex(displayNamed(display)[@"Spaces"],target)==NSNotFound){failOverview(@"space_closed",@"That workspace has closed. Reopen the overview to refresh.");return;}
    switching=YES;afterSwitch=completion;[panel orderOut:nil];
    if(![display isEqual:displayIdentifier] && ![displayNamed(display)[@"Current Space"][@"ManagedSpaceID"] isEqual:target]){
        activateDisplayEntry(entry);focusStep(entry,target,display,0,revision);return;
    }
    switchStep(target,display,0,revision);
}
static void chooseSpace(NSUInteger index) {
    if(index>=spaces.count || switching)return;NSDictionary *entry=spaces[index];
    beginEntrySwitch(entry,^{id window=resolveAXWindow(entry,.6);if(window){AXUIElementSetAttributeValue((__bridge AXUIElementRef)window,kAXMainAttribute,kCFBooleanTrue);AXUIElementPerformAction((__bridge AXUIElementRef)window,kAXRaiseAction);activateEntryProcess(entry);}DFOverviewHide();});
}
static BOOL setAX(id window,CFStringRef key,CFTypeRef value) {return AXUIElementSetAttributeValue((__bridge AXUIElementRef)window,key,value)==kAXErrorSuccess;}
static BOOL waitFullscreen(id window,BOOL expected,double timeout) {
    double end=NSProcessInfo.processInfo.systemUptime+timeout;
    do{if([axValue(window,CFSTR("AXFullScreen")) boolValue]==expected)return YES;[NSThread sleepForTimeInterval:.04];}while(NSProcessInfo.processInfo.systemUptime<end);return NO;
}
static BOOL waitWindowMovable(NSDictionary *entry,id *windowRef,double timeout) {
    double end=NSProcessInfo.processInfo.systemUptime+timeout;
    do{
        NSDictionary *currentSpace=displayNamed(entry[@"display"])[@"Current Space"];
        BOOL spaceExited=[currentSpace[@"type"] intValue]==0 && ![currentSpace[@"ManagedSpaceID"] isEqual:entry[@"ManagedSpaceID"]];
        id current=exactAXWindow(entry) ?: *windowRef;Boolean settable=false;
        BOOL posReady=current && AXUIElementIsAttributeSettable((__bridge AXUIElementRef)current,kAXPositionAttribute,&settable)==kAXErrorSuccess && settable;
        if(spaceExited && ![axValue(current,CFSTR("AXFullScreen")) boolValue] && posReady){
            *windowRef=exactAXWindow(entry) ?: current;[NSThread sleepForTimeInterval:.2];*windowRef=exactAXWindow(entry) ?: *windowRef;return YES;
        }
        [NSThread sleepForTimeInterval:.05];
    }while(NSProcessInfo.processInfo.systemUptime<end);
    return NO;
}
static CGRect destinationRect(CGRect screen,CGSize original) {
    CGFloat width=MIN(MAX(160,original.width),MAX(160,screen.size.width-80));
    CGFloat height=MIN(MAX(100,original.height),MAX(100,screen.size.height-128));
    return CGRectMake(CGRectGetMidX(screen)-width/2,CGRectGetMinY(screen)+64,width,height);
}
static void moveWindowToScreen(NSDictionary *entry,NSScreen *screen) {
    if(switching)return;
    if(!AXIsProcessTrusted() || !entry[@"window_id"]){failOverview(@"move_unavailable",@"This window cannot be moved right now.");return;}
    CGDirectDisplayID target=[screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue];BOOL connected=NO;
    for(NSScreen *live in NSScreen.screens)if([live.deviceDescription[@"NSScreenNumber"] unsignedIntValue]==target)connected=YES;
    if(!connected){failOverview(@"display_disconnected",@"That display disconnected. Reopen the overview to refresh.");return;}
    if([screenNamed(entry[@"display"]).deviceDescription[@"NSScreenNumber"] unsignedIntValue]==target)return;
    CGRect bounds=CGDisplayBounds(target);
    beginEntrySwitch(entry,^{
        id initialWindow=resolveAXWindow(entry,1.2);if(!initialWindow){failOverview(@"window_unavailable",@"The selected window is no longer available.");return;}
        NSUInteger token=revision;
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED,0),^{
            id window=initialWindow;
            BOOL fullscreen=[axValue(window,CFSTR("AXFullScreen")) boolValue],exited=NO,success=YES;
            id originalPosition=axValue(window,kAXPositionAttribute),originalSize=axValue(window,kAXSizeAttribute);
            if(fullscreen){exited=setAX(window,CFSTR("AXFullScreen"),kCFBooleanFalse) && waitWindowMovable(entry,&window,4);success=exited;}
            if(success){
                CGSize natural=CGSizeMake(bounds.size.width*.7,bounds.size.height*.7);id currentSize=axValue(window,kAXSizeAttribute);
                if(currentSize && CFGetTypeID((__bridge CFTypeRef)currentSize)==AXValueGetTypeID())AXValueGetValue((__bridge AXValueRef)currentSize,kAXValueCGSizeType,&natural);
                CGRect destination=destinationRect(bounds,natural);CGPoint position=destination.origin,actual=CGPointZero;CGSize size=destination.size,actualSize=size;
                AXValueRef point=AXValueCreate(kAXValueCGPointType,&position),dimensions=AXValueCreate(kAXValueCGSizeType,&size);
                // Clamp to destination dimensions, move across displays, then assert size and position once settled.
                double deadline=NSProcessInfo.processInfo.systemUptime+.6;
                do{
                    setAX(window,kAXSizeAttribute,dimensions);setAX(window,kAXPositionAttribute,point);
                    setAX(window,kAXSizeAttribute,dimensions);setAX(window,kAXPositionAttribute,point);
                    [NSThread sleepForTimeInterval:.12];
                    id posValue=axValue(window,kAXPositionAttribute),sizeValue=axValue(window,kAXSizeAttribute);
                    if(sizeValue && CFGetTypeID((__bridge CFTypeRef)sizeValue)==AXValueGetTypeID())AXValueGetValue((__bridge AXValueRef)sizeValue,kAXValueCGSizeType,&actualSize);
                    if(posValue && CFGetTypeID((__bridge CFTypeRef)posValue)==AXValueGetTypeID() && AXValueGetValue((__bridge AXValueRef)posValue,kAXValueCGPointType,&actual)){
                        CGPoint center=CGPointMake(actual.x+actualSize.width/2,actual.y+actualSize.height/2);
                        if(CGRectContainsPoint(bounds,actual) || CGRectContainsPoint(bounds,center)){success=YES;break;}
                    }
                    success=NO;
                }while(NSProcessInfo.processInfo.systemUptime<deadline);
                CFRelease(point);CFRelease(dimensions);
            }
            if(!success){if(originalSize)setAX(window,kAXSizeAttribute,(__bridge CFTypeRef)originalSize);if(originalPosition)setAX(window,kAXPositionAttribute,(__bridge CFTypeRef)originalPosition);}
            if(fullscreen && (success || exited)){
                if(success)[NSThread sleepForTimeInterval:.2];
                window=exactAXWindow(entry) ?: window;
                BOOL restored=setAX(window,CFSTR("AXFullScreen"),kCFBooleanTrue) && waitFullscreen(window,YES,3.5);
                if(!restored){[NSThread sleepForTimeInterval:.25];window=exactAXWindow(entry) ?: window;restored=setAX(window,CFSTR("AXFullScreen"),kCFBooleanTrue) && waitFullscreen(window,YES,3.5);}
                success=success && restored;
            }
            dispatch_async(dispatch_get_main_queue(),^{if(token!=revision)return;if(success)DFOverviewHide();else failOverview(@"move_failed",@"The app could not complete the move. Check the window and try again.");});
        });
    });
}
void DFOverviewShow(void) {
    if(panel.visible){DFOverviewHide();return;}
    DFOverviewHide();NSArray *inventory=displays();
    NSScreen *screen=NSScreen.mainScreen;for(NSScreen *candidate in NSScreen.screens)if(NSPointInRect(NSEvent.mouseLocation,candidate.frame)){screen=candidate;break;}
    CGDirectDisplayID did=[screen.deviceDescription[@"NSScreenNumber"] unsignedIntValue];
    CFUUIDRef uuid=CGDisplayCreateUUIDFromDisplayID(did);NSString *name=uuid ? CFBridgingRelease(CFUUIDCreateString(NULL,uuid)) : nil;if(uuid)CFRelease(uuid);
    displayIdentifier=name;NSMutableArray *entries=NSMutableArray.new,*groups=NSMutableArray.new;
    NSArray *windows=CFBridgingRelease(CGWindowListCopyWindowInfo(kCGWindowListOptionAll,kCGNullWindowID));
    NSMutableDictionary *occupants=NSMutableDictionary.new;NSMutableSet *occupied=NSMutableSet.new,*titled=NSMutableSet.new;
    for(NSDictionary *window in windows){
        if([window[(id)kCGWindowLayer] intValue]!=0)continue;
        NSRunningApplication *app=[NSRunningApplication runningApplicationWithProcessIdentifier:[window[(id)kCGWindowOwnerPID] intValue]];
        if(!app || app.activationPolicy!=NSApplicationActivationPolicyRegular || app.processIdentifier==getpid())continue;
        CGRect bounds;if(!CGRectMakeWithDictionaryRepresentation((__bridge CFDictionaryRef)window[(id)kCGWindowBounds],&bounds) || bounds.size.width<80 || bounds.size.height<60)continue;
        if(copyWindowSpaces){NSArray *membership=CFBridgingRelease(copyWindowSpaces(connectionID(),7,(__bridge CFArrayRef)@[window[(id)kCGWindowNumber]]));
            BOOL named=[window[(id)kCGWindowName] isKindOfClass:NSString.class] && [window[(id)kCGWindowName] length]>0;
            for(NSNumber *sid in membership){if(!occupants[sid])occupants[sid]=NSMutableArray.new;[occupants[sid] addObject:window];[occupied addObject:sid];
                if(named)[titled addObject:[NSString stringWithFormat:@"%@:%@",sid,window[(id)kCGWindowOwnerPID]]];}}
    }
    for(NSNumber *sid in [occupants allKeys]){
        NSMutableArray *filtered=NSMutableArray.new;
        for(NSDictionary *window in occupants[sid]){
            BOOL named=[window[(id)kCGWindowName] isKindOfClass:NSString.class] && [window[(id)kCGWindowName] length]>0;
            if(named || ![titled containsObject:[NSString stringWithFormat:@"%@:%@",sid,window[(id)kCGWindowOwnerPID]]])[filtered addObject:window];
        }
        [filtered sortUsingComparator:^NSComparisonResult(NSDictionary *a,NSDictionary *b){
            BOOL an=[a[(id)kCGWindowName] isKindOfClass:NSString.class] && [a[(id)kCGWindowName] length]>0;
            BOOL bn=[b[(id)kCGWindowName] isKindOfClass:NSString.class] && [b[(id)kCGWindowName] length]>0;
            return an==bn ? NSOrderedSame : an ? NSOrderedAscending : NSOrderedDescending;
        }];
        occupants[sid]=filtered;
    }
    for(NSDictionary *display in inventory){
        NSString *identifier=display[@"Display Identifier"];NSScreen *connected=screenNamed(identifier);if(!connected && inventory.count==1)connected=screen;
        if(!connected || !identifier)continue;
        NSMutableArray *indexes=NSMutableArray.new;NSUInteger desktop=0;
        for(NSDictionary *space in display[@"Spaces"]){
            if(entries.count>=96)break;
            NSNumber *sid=space[@"ManagedSpaceID"];if(![sid isKindOfClass:NSNumber.class])continue;
            BOOL fullscreen=[space[@"type"] intValue]!=0;if(!fullscreen)desktop++;
            if(copyWindowSpaces && !includeSpace(@{@"ManagedSpaceID":sid,@"fullscreen":@(fullscreen)},occupied))continue;
            NSArray *items=occupants[sid],*members=fullscreen ? @[@{}] : (items.count ? items : @[@{}]);
            for(NSDictionary *window in members){
                if(entries.count>=96)break;
                pid_t pid=fullscreen ? [fullscreenPID(space,items) intValue] : [window[(id)kCGWindowOwnerPID] intValue];
                NSRunningApplication *app=pid>0 ? [NSRunningApplication runningApplicationWithProcessIdentifier:pid] : nil;
                NSString *title=window[(id)kCGWindowName];
                if(fullscreen){NSString *tileName=fullscreenTile(space)[@"name"];title=[tileName isKindOfClass:NSString.class] && tileName.length ? tileName : ([items.firstObject isKindOfClass:NSDictionary.class] ? items.firstObject[(id)kCGWindowName] : nil);}
                if(![title isKindOfClass:NSString.class] || !title.length)title=app.localizedName ?: @"Desktop";
                if(title.length>180)title=[title substringToIndex:180];
                NSMutableDictionary *entry=[@{@"ManagedSpaceID":sid,@"title":title,@"fullscreen":@(fullscreen),@"display":identifier,
                    @"desktop":fullscreen ? @"Full screen" : [NSString stringWithFormat:@"Desktop %lu",(unsigned long)desktop],
                    @"current":@([sid isEqual:display[@"Current Space"][@"ManagedSpaceID"]])} mutableCopy];
                if(pid>0)entry[@"pid"]=@(pid);if(app)entry[@"app"]=app;NSNumber *wid=fullscreen ? fullscreenWindowID(space,items) : window[(id)kCGWindowNumber];if(wid)entry[@"window_id"]=wid;
                [indexes addObject:@(entries.count)];[entries addObject:entry];
            }
        }
        [groups addObject:@{@"identifier":identifier,@"screen":connected,@"name":connected.localizedName ?: @"Display",@"indexes":indexes}];
    }
    [groups sortUsingComparator:^NSComparisonResult(NSDictionary *a,NSDictionary *b){CGFloat x=[a[@"screen"] frame].origin.x,y=[b[@"screen"] frame].origin.x;return x<y ? NSOrderedAscending : x>y ? NSOrderedDescending : NSOrderedSame;}];
    spaces=entries;displayGroups=groups;selection=0;for(NSUInteger i=0;i<spaces.count;i++)if([spaces[i][@"current"] boolValue] && [spaces[i][@"display"] isEqual:displayIdentifier]){selection=i;break;}
    if(!panel){panel=[[OverviewPanel alloc] initWithContentRect:NSZeroRect styleMask:NSWindowStyleMaskBorderless|NSWindowStyleMaskNonactivatingPanel backing:NSBackingStoreBuffered defer:NO];DFPanelPrepare(panel);
        panel.collectionBehavior|=NSWindowCollectionBehaviorCanJoinAllApplications;panel.becomesKeyOnlyIfNeeded=NO;
        panel.level=CGWindowLevelForKey(kCGStatusWindowLevelKey)+4;panel.opaque=NO;panel.backgroundColor=NSColor.clearColor;panel.hasShadow=YES;}
    NSUInteger columns=3;CGFloat width=MIN(1120,screen.frame.size.width-64),contentHeight=0;
    for(NSDictionary *group in displayGroups)contentHeight+=72+MAX(1,ceil([group[@"indexes"] count]/3.0))*204;
    CGFloat height=MIN(screen.frame.size.height-100,MAX(350,contentHeight+126));
    [panel setFrame:NSMakeRect(NSMidX(screen.frame)-width/2,NSMidY(screen.frame)-height/2,width,height) display:NO];
    OverviewSurface *view=[[OverviewSurface alloc] initWithFrame:NSMakeRect(0,0,width,height)];panel.contentView=view;
    heading(view,@"Workspaces",NSMakeRect(28,22,width-240,30),24,0xe6edf7);
    heading(view,@"Drag a window anywhere in another display section to move it. Right-click a card for Move to…",NSMakeRect(29,54,width-58,18),11,0x94a3b8);
    if(!actions)actions=OverviewActions.new;
    NSButton *displayButton=[NSButton buttonWithTitle:@"Display controls…" target:actions action:@selector(displayControls:)];displayButton.frame=NSMakeRect(width-268,26,140,28);displayButton.bezelStyle=NSBezelStyleRounded;[view addSubview:displayButton];
    NSButton *close=[NSButton buttonWithTitle:@"Close  ×" target:actions action:@selector(close:)];close.frame=NSMakeRect(width-112,26,88,28);close.bezelStyle=NSBezelStyleRounded;[view addSubview:close];
    NSScrollView *scroll=[[NSScrollView alloc] initWithFrame:NSMakeRect(0,80,width,height-122)];scroll.drawsBackground=NO;scroll.hasVerticalScroller=YES;scroll.autohidesScrollers=YES;
    OverviewSurface *content=[[OverviewSurface alloc] initWithFrame:NSMakeRect(0,0,width,MAX(contentHeight,height-122))];cards=NSMutableArray.new;
    // Card array preserves stable flat indexing even when monitor sections reorder.
    for(NSUInteger i=0;i<spaces.count;i++)[cards addObject:(id)NSNull.null];
    CGFloat y=0;
    for(NSDictionary *group in displayGroups){
        NSArray *indexes=group[@"indexes"];CGFloat sectionHeight=72+MAX(1,ceil(indexes.count/3.0))*204;
        DisplayDropZone *zone=[[DisplayDropZone alloc] initWithFrame:NSMakeRect(28,y+8,width-56,sectionHeight-16)];zone.targetScreen=group[@"screen"];zone.displayIdentifier=group[@"identifier"];
        NSScreen *target=group[@"screen"];zone.titleText=[NSString stringWithFormat:@"%@   ·   %.0f × %.0f%@   ·   Drop here to move",group[@"name"],target.frame.size.width,target.frame.size.height,target==NSScreen.mainScreen ? @"   ·   Main" : @""];
        [content addSubview:zone];
        for(NSUInteger n=0;n<indexes.count;n++){NSUInteger i=[indexes[n] unsignedIntegerValue];NSRect frame=cardFrame(n,columns,width);frame.origin.y+=y-16;
            SpaceCard *card=[[SpaceCard alloc] initWithFrame:frame];card.index=i;card.dropZone=zone;card.target=card;card.action=@selector(choose:);card.accessibilityLabel=spaces[i][@"title"];[content addSubview:card];cards[i]=card;}
        if(!indexes.count)heading(content,@"No open windows — empty desktops are hidden. Drop a window here to use this display.",NSMakeRect(40,y+82,width-80,30),12,0x94a3b8);
        y+=sectionHeight;
    }
    if(!displayGroups.count){overviewError=@"spaces_unavailable";heading(content,@"Display map is unavailable. Close and retry.",NSMakeRect(28,30,width-56,24),14,0x94a3b8);}
    scroll.documentView=content;[view addSubview:scroll];
    feedback=[NSTextField labelWithString:@"← →  Select    Return  Switch    1–9  Jump    Esc / three-finger down  Close"];
    feedback.frame=NSMakeRect(28,height-30,width-56,18);feedback.font=[NSFont systemFontOfSize:11];feedback.textColor=DFPanelColor(0x94a3b8);[view addSubview:feedback];
    openedAt=NSProcessInfo.processInfo.systemUptime;DFPanelPresent(panel);
    NSUInteger focusToken=revision;
    dispatch_async(dispatch_get_main_queue(),^{
        if(focusToken!=revision || !panel.visible)return;
        [panel makeKeyAndOrderFront:nil];[panel makeFirstResponder:panel.contentView];
    });
    outsideMonitor=[NSEvent addGlobalMonitorForEventsMatchingMask:NSEventMaskLeftMouseDown|NSEventMaskRightMouseDown handler:^(__unused NSEvent *event){if(!NSPointInRect(NSEvent.mouseLocation,panel.frame))DFOverviewHide();}];
    if(!CGPreflightScreenCaptureAccess())return;
    NSUInteger token=revision;
    [SCShareableContent getShareableContentExcludingDesktopWindows:YES onScreenWindowsOnly:NO completionHandler:^(SCShareableContent *content,__unused NSError *error){
        dispatch_async(dispatch_get_main_queue(),^{
            if(token!=revision || !panel.visible)return;
            for(NSMutableDictionary *entry in spaces){
                for(SCWindow *window in content.windows){
                    if(window.windowLayer!=0 || window.frame.size.width<80 || window.frame.size.height<60 || window.owningApplication.processID==getpid())continue;
                    BOOL matches=[entry[@"window_id"] unsignedIntValue]==window.windowID;
                    if(!entry[@"window_id"] && copyWindowSpaces){NSArray *membership=CFBridgingRelease(copyWindowSpaces(connectionID(),7,(__bridge CFArrayRef)@[@(window.windowID)]));matches=[membership containsObject:entry[@"ManagedSpaceID"]];}
                    if(matches){entry[@"capture"]=window;if(!entry[@"window_id"])entry[@"window_id"]=@(window.windowID);if(window.owningApplication.processID>0)entry[@"pid"]=@(window.owningApplication.processID);NSRunningApplication *app=[NSRunningApplication runningApplicationWithProcessIdentifier:window.owningApplication.processID];if(app)entry[@"app"]=app;break;}
                }
            }redrawSelection();
        });
    }];
}
void DFOverviewHide(void) {
    revision++;[panel orderOut:nil];panel.contentView=nil;spaces=nil;cards=nil;displayGroups=nil;feedback=nil;afterSwitch=nil;images=0;capturePending=NO;switching=NO;overviewError=nil;selection=0;
    if(outsideMonitor){[NSEvent removeMonitor:outsideMonitor];outsideMonitor=nil;}
}
void DFOverviewKeyCode(unsigned short code) {
    if(!panel.visible && !switching)return;
    unsigned short digits[]={18,19,20,21,23,22,26,28,25};NSString *characters=@"";
    for(NSUInteger i=0;i<9;i++)if(code==digits[i])characters=[NSString stringWithFormat:@"%lu",(unsigned long)i+1];
    NSEvent *event=[NSEvent keyEventWithType:NSEventTypeKeyDown location:NSZeroPoint modifierFlags:0 timestamp:0 windowNumber:panel.windowNumber context:nil characters:characters charactersIgnoringModifiers:characters isARepeat:NO keyCode:code];
    [panel keyDown:event];
}
void DFOverviewTick(void) {
    if(!panel.visible)return;
    if(NSProcessInfo.processInfo.systemUptime-openedAt>120){DFOverviewHide();return;}
    if(capturePending)return;
    for(NSUInteger i=0;i<spaces.count;i++){
        NSMutableDictionary *entry=spaces[i];SCWindow *window=entry[@"capture"];if(!window || entry[@"attempted"])continue;
        entry[@"attempted"]=@YES;capturePending=YES;NSUInteger token=revision;
        SCStreamConfiguration *config=SCStreamConfiguration.new;CGFloat scale=MIN(1,MIN(560/window.frame.size.width,280/window.frame.size.height));
        config.width=MAX(1,lround(window.frame.size.width*scale));config.height=MAX(1,lround(window.frame.size.height*scale));config.showsCursor=NO;
        [SCScreenshotManager captureImageWithFilter:[[SCContentFilter alloc] initWithDesktopIndependentWindow:window] configuration:config completionHandler:^(CGImageRef image,__unused NSError *error){
            NSImage *thumbnail=image ? [[NSImage alloc] initWithCGImage:image size:NSZeroSize] : nil;
            dispatch_async(dispatch_get_main_queue(),^{if(token!=revision)return;capturePending=NO;if(thumbnail){entry[@"image"]=thumbnail;images++;}redrawSelection();});
        }];break;
    }
}
NSDictionary *DFOverviewStatus(void) {
    return @{@"key":@(panel.keyWindow),@"selected":@(selection),@"visible":@(panel.visible || switching),@"spaces":@(spaces.count),@"displays":@(displayGroups.count),@"thumbnails":@(images),@"switching":@(switching),@"error":overviewError ?: @""};
}
int DFOverviewSelfTest(void) {
    if(includeSpace(@{@"ManagedSpaceID":@1,@"fullscreen":@NO},[NSSet set])
       || !includeSpace(@{@"ManagedSpaceID":@1,@"fullscreen":@NO},[NSSet setWithObject:@1])
       || !includeSpace(@{@"ManagedSpaceID":@1,@"fullscreen":@YES},[NSSet set]))return 1;
    NSArray *list=@[@{@"ManagedSpaceID":@19},@{@"ManagedSpaceID":@42},@{@"ManagedSpaceID":@7}];
    if(spaceIndex(list,@42)!=1 || spaceIndex(list,@6)!=NSNotFound || spaceIndex(@[],@42)!=NSNotFound)return 1;
    for(NSUInteger columns=1;columns<=3;columns++)for(NSUInteger i=0;i<48;i++){
        NSRect rect=cardFrame(i,columns,800);if(NSMinX(rect)<28 || NSMaxX(rect)>772.01 || rect.size.width<1)return 1;
    }
    for(NSValue *value in @[[NSValue valueWithRect:NSMakeRect(-1920,0,1920,1080)], [NSValue valueWithRect:NSMakeRect(0,-1080,1920,1080)], [NSValue valueWithRect:NSMakeRect(2056,0,1280,720)]]){
        CGRect display=NSRectToCGRect(value.rectValue),destination=destinationRect(display,CGSizeMake(2400,1800));
        if(!CGRectContainsRect(display,destination))return 1;
    }
    CGRect retained=destinationRect(CGRectMake(-1920,0,1920,1080),CGSizeMake(640,480));if(retained.size.width!=640 || retained.size.height!=480)return 1;
    if(![fullscreenWindowID(@{@"fs_wid":@99},nil) isEqual:@99]
       || ![fullscreenWindowID(@{@"TileLayoutManager":@{@"TileSpaces":@[@{@"fs_wid":@304,@"TileWindowID":@304,@"pid":@1854}]}},nil) isEqual:@304]
       || ![fullscreenWindowID(@{@"TileLayoutManager":@{@"TileSpaces":@[@{@"TileWindowID":@512}]}},nil) isEqual:@512]
       || ![fullscreenWindowID(@{},@[@{(id)kCGWindowNumber:@777}]) isEqual:@777]
       || ![fullscreenPID(@{@"TileLayoutManager":@{@"TileSpaces":@[@{@"pid":@1854}]}},nil) isEqual:@1854]
       || ![fullscreenPID(@{},@[@{(id)kCGWindowOwnerPID:@4321}]) isEqual:@4321]
       || entryPID(@{@"pid":@65440})!=65440 || entryPID(@{})!=0)return 1;
    puts("Overview: Space identity, empty Desktop filtering, tile window fallback, grid and multi-monitor move geometry passed.");return 0;
}
