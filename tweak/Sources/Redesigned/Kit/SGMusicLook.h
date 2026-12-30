#import <UIKit/UIKit.h>
#define SGMusicThemeKey @"qiwi.music.theme"
#define SGMusicLibraryKey @"qiwi.music.library"
#define SGMusicDockKey @"qiwi.music.dock"
#define SGHideLaunchLogoKey @"qiwi.launch.hideLogo"
BOOL SGMusicTheme(void);
BOOL SGMusicLibrary(void);
BOOL SGMusicDock(void);
UIColor *SGMusicTabTint(void);
void SGMusicAvatar(UIView *photo);
void SGMusicWatchLibrary(UIView *page,UIView *header,UILabel *title,NSArray<UIView *> *actions);
void SGMusicWatchScroll(UIView *page,UIView *header,void (^update)(UIScrollView *));
void SGClearLaunchSnapshots(void);
