#import "Panel.h"

// Match makeSwiftContent() below. No drawing shortcuts or cached controls.
NSView *NewObjCPanelContent(void) {
    NSGlassEffectContainerView *container = [[NSGlassEffectContainerView alloc] initWithFrame:NSMakeRect(0, 0, 410, 62)];
    container.spacing = 6;
    NSView *content = [[NSView alloc] initWithFrame:container.bounds];
    NSGlassEffectView *glass = [[NSGlassEffectView alloc] initWithFrame:NSMakeRect(8, 8, 394, 46)];
    glass.style = NSGlassEffectViewStyleRegular;
    glass.cornerRadius = 23;
    glass.effectIsInteractive = YES;
    NSView *row = [[NSView alloc] initWithFrame:glass.bounds];
    NSTextField *label = [NSTextField labelWithString:@"Open a new note in Notes"];
    label.font = [NSFont systemFontOfSize:14 weight:NSFontWeightMedium];
    label.frame = NSMakeRect(18, 12, 268, 22);
    [row addSubview:label];
    NSArray<NSString *> *icons = @[@"keyboard", @"mic", @"stop.fill"];
    for (NSInteger i = 0; i < icons.count; i++) {
        NSImage *image = [NSImage imageWithSystemSymbolName:icons[i] accessibilityDescription:icons[i]];
        NSButton *button = [NSButton buttonWithImage:image target:nil action:nil];
        button.bordered = NO;
        button.frame = NSMakeRect(286 + i * 32, 8, 30, 30);
        [row addSubview:button];
    }
    glass.contentView = row;
    [content addSubview:glass];
    container.contentView = content;
    return container;
}
