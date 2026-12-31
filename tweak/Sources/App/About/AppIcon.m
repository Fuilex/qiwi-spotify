#import "Core/SGCore.h"
#import "Settings/SGPageStyle.h"
#import "About.h"
#import <arpa/inet.h>
#import <netinet/in.h>
#import <string.h>
#import <sys/socket.h>
#import <sys/time.h>
#import <unistd.h>

NSNotificationName const SGCustomAppIconDidChangeNotification = @"SGCustomAppIconDidChangeNotification";

static NSString *const kCustomIconLabelKey = @"spotifyglass.customIcon.label";

static NSString *customIconPath(void) {
    NSString *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
    return docs ? [docs stringByAppendingPathComponent:@"QiwiCustomIcon.png"] : nil;
}

static NSString *customIconLabel(void) {
    NSString *label = [NSUserDefaults.standardUserDefaults stringForKey:kCustomIconLabelKey];
    return label.length ? label : @"Spotify";
}

UIImage *SGCustomAppIconImage(void) {
    NSString *path = customIconPath();
    if (!path || ![NSFileManager.defaultManager fileExistsAtPath:path]) return nil;
    return [UIImage imageWithContentsOfFile:path];
}

static NSArray<NSString *> *iconFiles(void) {
    return @[@"Qiwi", @"MusicRed", @"MusicWhite", @"MusicBlack", @"Spotify", @"Glass", @"Green", @"White", @"Pink", @"Blue", @"Purple", @"Orange", @"Lime"];
}

static NSArray<NSString *> *iconTitles(void) {
    return @[@"Qiwi", @"Apple Music Red", @"Apple Music White", @"Apple Music Black", @"Spotify", @"Liquid Glass", @"Green", @"White", @"Pink", @"Blue", @"Purple", @"Orange", @"Lime"];
}

static NSString *alternateName(NSString *file) {
    return [file isEqualToString:@"Spotify"] ? nil : [@"SGAppIcon" stringByAppendingString:file];
}

// The icons this build has: one built without Xcode 26 has none but Spotify's.
static NSArray<NSString *> *availableFiles(void) {
    NSDictionary *alternates = NSBundle.mainBundle.infoDictionary[@"CFBundleIcons"][@"CFBundleAlternateIcons"];
    NSMutableArray<NSString *> *files = [NSMutableArray array];
    for (NSString *file in iconFiles())
        if (!alternateName(file) || alternates[alternateName(file)]) [files addObject:file];
    return files;
}

static NSString *currentFile(void) {
    NSString *name = UIApplication.sharedApplication.alternateIconName;
    for (NSString *file in iconFiles())
        if ((!name && !alternateName(file)) || [alternateName(file) isEqualToString:name]) return file;
    return iconFiles().firstObject;
}

static NSString *titleOf(NSString *file) {
    NSUInteger index = [iconFiles() indexOfObject:file];
    return index == NSNotFound ? file : iconTitles()[index];
}

// app-icons.sh draws each at 60 pt @3x with ictool.
static UIImage *preview(NSString *file) {
    NSString *path = [NSBundle.mainBundle pathForResource:file ofType:@"png" inDirectory:@"SGAppIconPreviews"];
    UIImage *image = path ? [UIImage imageWithContentsOfFile:path] : nil;
    return image ? [UIImage imageWithCGImage:image.CGImage scale:3 orientation:UIImageOrientationUp] : nil;
}

static UIImage *roundedPreview(UIImage *image, CGFloat side) {
    if (!image) return nil;
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.opaque = NO;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(side, side) format:fmt];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        CGRect rect = CGRectMake(0, 0, side, side);
        [[UIBezierPath bezierPathWithRoundedRect:rect cornerRadius:side * 0.225] addClip];
        [image drawInRect:rect];
    }];
}

static UIImage *normalizeOrientation(UIImage *image) {
    if (!image) return nil;
    if (image.imageOrientation == UIImageOrientationUp) return image;
    CGSize size = image.size;
    // Cap huge camera images to 2400px max edge for fast smooth zooming in the cropper.
    CGFloat maxEdge = MAX(size.width, size.height);
    if (maxEdge > 2400.0) {
        CGFloat scale = 2400.0 / maxEdge;
        size = CGSizeMake(round(size.width * scale), round(size.height * scale));
    }
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = 1.0;
    fmt.opaque = YES;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:size format:fmt];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [image drawInRect:(CGRect){CGPointZero, size}];
    }];
}

static UIImage *resizeSquare(UIImage *image, CGFloat px) {
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = 1.0;
    fmt.opaque = YES;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(px, px) format:fmt];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [image drawInRect:CGRectMake(0, 0, px, px)];
    }];
}

#pragma mark - WebClip (.mobileconfig) Home Screen installer

static NSString *xmlEscape(NSString *text) {
    NSMutableString *s = [text mutableCopy];
    [s replaceOccurrencesOfString:@"&" withString:@"&amp;" options:0 range:NSMakeRange(0, s.length)];
    [s replaceOccurrencesOfString:@"<" withString:@"&lt;" options:0 range:NSMakeRange(0, s.length)];
    [s replaceOccurrencesOfString:@">" withString:@"&gt;" options:0 range:NSMakeRange(0, s.length)];
    [s replaceOccurrencesOfString:@"\"" withString:@"&quot;" options:0 range:NSMakeRange(0, s.length)];
    [s replaceOccurrencesOfString:@"'" withString:@"&apos;" options:0 range:NSMakeRange(0, s.length)];
    return s;
}

static NSData *buildWebClipProfile(UIImage *icon, NSString *label) {
    UIImage *sized = resizeSquare(icon, 512);
    NSData *png = UIImagePNGRepresentation(sized);
    if (!png.length) return nil;
    NSString *b64 = [png base64EncodedStringWithOptions:0];
    NSString *safeLabel = xmlEscape(label.length ? label : @"Spotify");
    NSString *rootUUID = NSUUID.UUID.UUIDString;
    NSString *clipUUID = NSUUID.UUID.UUIDString;
    NSString *bundleID = xmlEscape(NSBundle.mainBundle.bundleIdentifier ?: @"com.spotify.client");
    // Data URL launches spotify:// immediately when tapped from the Home Screen.
    NSString *launchURL = @"data:text/html;charset=utf-8,%3C!DOCTYPE%20html%3E%3Chtml%3E%3Chead%3E"
                          @"%3Cmeta%20name%3D%22viewport%22%20content%3D%22width%3Ddevice-width%22%3E"
                          @"%3Cstyle%3Ebody%7Bbackground%3A%23000%3Bmargin%3A0%7D%3C%2Fstyle%3E%3C%2Fhead%3E"
                          @"%3Cbody%3E%3Cscript%3Ewindow.location.replace(%22spotify%3A%2F%2F%22)%3B%3C%2Fscript%3E%3C%2Fbody%3E%3C%2Fhtml%3E";
    NSString *xml = [NSString stringWithFormat:
        @"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
        @"<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
        @"<plist version=\"1.0\">\n"
        @"<dict>\n"
        @"  <key>PayloadContent</key>\n"
        @"  <array>\n"
        @"    <dict>\n"
        @"      <key>FullScreen</key><true/>\n"
        @"      <key>IgnoreManifestScope</key><true/>\n"
        @"      <key>IsRemovable</key><true/>\n"
        @"      <key>Precomposed</key><true/>\n"
        @"      <key>Label</key><string>%@</string>\n"
        @"      <key>URL</key><string>%@</string>\n"
        @"      <key>TargetApplicationBundleIdentifier</key><string>%@</string>\n"
        @"      <key>Icon</key><data>%@</data>\n"
        @"      <key>PayloadDescription</key><string>Custom Home Screen icon for Qiwi Spotify</string>\n"
        @"      <key>PayloadDisplayName</key><string>%@</string>\n"
        @"      <key>PayloadIdentifier</key><string>com.qiwi.webclip.%@</string>\n"
        @"      <key>PayloadType</key><string>com.apple.webClip.managed</string>\n"
        @"      <key>PayloadUUID</key><string>%@</string>\n"
        @"      <key>PayloadVersion</key><integer>1</integer>\n"
        @"    </dict>\n"
        @"  </array>\n"
        @"  <key>PayloadDescription</key><string>Adds your custom cropped icon for %@ to the Home Screen.</string>\n"
        @"  <key>PayloadDisplayName</key><string>Qiwi Icon (%@)</string>\n"
        @"  <key>PayloadIdentifier</key><string>com.qiwi.iconprofile.%@</string>\n"
        @"  <key>PayloadOrganization</key><string>Qiwi</string>\n"
        @"  <key>PayloadType</key><string>Configuration</string>\n"
        @"  <key>PayloadUUID</key><string>%@</string>\n"
        @"  <key>PayloadVersion</key><integer>1</integer>\n"
        @"</dict>\n"
        @"</plist>\n",
        safeLabel, launchURL, bundleID, b64, safeLabel, clipUUID, clipUUID, safeLabel, safeLabel, rootUUID, rootUUID];
    return [xml dataUsingEncoding:NSUTF8StringEncoding];
}

static void installWebClipProfile(UIImage *icon, NSString *label, void (^onError)(NSString *message)) {
    NSData *payload = buildWebClipProfile(icon, label);
    if (!payload.length) {
        if (onError) onError(@"Could not encode the icon.");
        return;
    }
    int serverFD = socket(AF_INET, SOCK_STREAM, 0);
    if (serverFD < 0) {
        if (onError) onError(@"Could not open local profile server.");
        return;
    }
    int yes = 1;
    setsockopt(serverFD, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes));
    setsockopt(serverFD, SOL_SOCKET, SO_NOSIGPIPE, &yes, sizeof(yes));
    struct sockaddr_in addr;
    memset(&addr, 0, sizeof(addr));
    addr.sin_family = AF_INET;
    addr.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
    addr.sin_port = 0;
    if (bind(serverFD, (struct sockaddr *)&addr, sizeof(addr)) != 0 || listen(serverFD, 4) != 0) {
        close(serverFD);
        if (onError) onError(@"Could not bind local profile server.");
        return;
    }
    socklen_t len = sizeof(addr);
    if (getsockname(serverFD, (struct sockaddr *)&addr, &len) != 0) {
        close(serverFD);
        if (onError) onError(@"Could not read local port.");
        return;
    }
    uint16_t port = ntohs(addr.sin_port);

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        struct timeval tv = {.tv_sec = 30, .tv_usec = 0};
        setsockopt(serverFD, SOL_SOCKET, SO_RCVTIMEO, &tv, sizeof(tv));
        NSString *header = [NSString stringWithFormat:
            @"HTTP/1.1 200 OK\r\n"
            @"Content-Type: application/x-apple-aspen-config\r\n"
            @"Content-Disposition: attachment; filename=\"QiwiIcon.mobileconfig\"\r\n"
            @"Content-Length: %lu\r\n"
            @"Connection: close\r\n\r\n", (unsigned long)payload.length];
        NSData *headerData = [header dataUsingEncoding:NSUTF8StringEncoding];

        // Safari may issue a probe + GET; serve up to 4 requests within the 30s timeout.
        for (int served = 0; served < 4; served++) {
            int clientFD = accept(serverFD, NULL, NULL);
            if (clientFD < 0) break;
            int noSig = 1;
            setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSig, sizeof(noSig));
            struct timeval ctv = {.tv_sec = 5, .tv_usec = 0};
            setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &ctv, sizeof(ctv));
            setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, &ctv, sizeof(ctv));
            char req[1024];
            ssize_t r = recv(clientFD, req, sizeof(req) - 1, 0);
            if (r <= 0) { close(clientFD); continue; }
            BOOL isHead = (r >= 4 && strncmp(req, "HEAD", 4) == 0);
            const uint8_t *hBytes = headerData.bytes;
            size_t hRem = headerData.length;
            while (hRem > 0) {
                ssize_t w = send(clientFD, hBytes, hRem, 0);
                if (w <= 0) break;
                hBytes += w;
                hRem -= (size_t)w;
            }
            if (!isHead) {
                const uint8_t *pBytes = payload.bytes;
                size_t pRem = payload.length;
                while (pRem > 0) {
                    ssize_t w = send(clientFD, pBytes, pRem, 0);
                    if (w <= 0) break;
                    pBytes += w;
                    pRem -= (size_t)w;
                }
            }
            close(clientFD);
        }
        close(serverFD);
    });

    NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"http://127.0.0.1:%u/QiwiIcon.mobileconfig", port]];
    dispatch_async(dispatch_get_main_queue(), ^{
        [UIApplication.sharedApplication openURL:url options:@{} completionHandler:nil];
    });
}

#pragma mark - Interactive Squircle Icon Cropper

@interface SGIconCropController : UIViewController <UIScrollViewDelegate>
@property (nonatomic, copy) void (^onCrop)(UIImage *cropped);
- (instancetype)initWithImage:(UIImage *)image;
@end

@implementation SGIconCropController {
    UIImage *_image;
    UIScrollView *_scroll;
    UIImageView *_imageView;
    UIView *_shadeView;
    CAShapeLayer *_shadeMask;
    CAShapeLayer *_borderLayer;
    UILabel *_titleLabel;
    UILabel *_hintLabel;
    UIButton *_cancelBtn;
    UIButton *_doneBtn;
    CGRect _cropBox;
    BOOL _positioned;
}

- (instancetype)initWithImage:(UIImage *)image {
    if (!(self = [super initWithNibName:nil bundle:nil])) return nil;
    _image = normalizeOrientation(image);
    self.modalPresentationStyle = UIModalPresentationFullScreen;
    return self;
}

- (UIStatusBarStyle)preferredStatusBarStyle {
    return UIStatusBarStyleLightContent;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.view.backgroundColor = UIColor.blackColor;
    self.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;

    _scroll = [UIScrollView new];
    _scroll.delegate = self;
    _scroll.showsHorizontalScrollIndicator = NO;
    _scroll.showsVerticalScrollIndicator = NO;
    _scroll.bouncesZoom = YES;
    _scroll.alwaysBounceHorizontal = YES;
    _scroll.alwaysBounceVertical = YES;
    _scroll.decelerationRate = UIScrollViewDecelerationRateFast;
    _scroll.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    [self.view addSubview:_scroll];

    _imageView = [[UIImageView alloc] initWithImage:_image];
    _imageView.contentMode = UIViewContentModeScaleAspectFill;
    [_scroll addSubview:_imageView];

    _shadeView = [UIView new];
    _shadeView.backgroundColor = [UIColor colorWithWhite:0 alpha:0.68];
    _shadeView.userInteractionEnabled = NO;
    _shadeMask = [CAShapeLayer layer];
    _shadeMask.fillRule = kCAFillRuleEvenOdd;
    _shadeView.layer.mask = _shadeMask;
    [self.view addSubview:_shadeView];

    _borderLayer = [CAShapeLayer layer];
    _borderLayer.fillColor = UIColor.clearColor.CGColor;
    _borderLayer.strokeColor = [UIColor colorWithWhite:1 alpha:0.85].CGColor;
    _borderLayer.lineWidth = 1.5;
    [self.view.layer addSublayer:_borderLayer];

    _titleLabel = [UILabel new];
    _titleLabel.text = @"Crop Icon";
    _titleLabel.font = [UIFont systemFontOfSize:18 weight:UIFontWeightSemibold];
    _titleLabel.textColor = UIColor.whiteColor;
    _titleLabel.textAlignment = NSTextAlignmentCenter;
    [self.view addSubview:_titleLabel];

    _hintLabel = [UILabel new];
    _hintLabel.text = @"Pinch to zoom  ·  Drag to position";
    _hintLabel.font = [UIFont systemFontOfSize:13 weight:UIFontWeightMedium];
    _hintLabel.textColor = [UIColor colorWithWhite:1 alpha:0.65];
    _hintLabel.textAlignment = NSTextAlignmentCenter;
    [self.view addSubview:_hintLabel];

    _cancelBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [_cancelBtn setTitle:@"Cancel" forState:UIControlStateNormal];
    _cancelBtn.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightMedium];
    [_cancelBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    _cancelBtn.backgroundColor = [UIColor colorWithWhite:1 alpha:0.14];
    _cancelBtn.layer.cornerRadius = 24;
    _cancelBtn.layer.cornerCurve = kCACornerCurveContinuous;
    [_cancelBtn addTarget:self action:@selector(cancelTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_cancelBtn];

    _doneBtn = [UIButton buttonWithType:UIButtonTypeSystem];
    [_doneBtn setTitle:@"Use Icon" forState:UIControlStateNormal];
    _doneBtn.titleLabel.font = [UIFont systemFontOfSize:16 weight:UIFontWeightSemibold];
    [_doneBtn setTitleColor:UIColor.blackColor forState:UIControlStateNormal];
    _doneBtn.backgroundColor = SGGreen();
    _doneBtn.layer.cornerRadius = 24;
    _doneBtn.layer.cornerCurve = kCACornerCurveContinuous;
    [_doneBtn addTarget:self action:@selector(doneTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:_doneBtn];
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    CGRect bounds = self.view.bounds;
    UIEdgeInsets safe = self.view.safeAreaInsets;
    CGFloat side = floor(MIN(bounds.size.width - 48, MIN(bounds.size.height - safe.top - safe.bottom - 200, 320)));
    _cropBox = CGRectMake(round((bounds.size.width - side) / 2),
                          round((bounds.size.height - side) / 2) - 10,
                          side, side);

    _scroll.frame = bounds;
    _shadeView.frame = bounds;

    // Squircle cutout matching iOS App Icon continuous corners (~22.5% radius).
    UIBezierPath *outer = [UIBezierPath bezierPathWithRect:bounds];
    UIBezierPath *hole = [UIBezierPath bezierPathWithRoundedRect:_cropBox cornerRadius:side * 0.225];
    [outer appendPath:hole];
    _shadeMask.path = outer.CGPath;
    _borderLayer.path = hole.CGPath;

    _titleLabel.frame = CGRectMake(20, safe.top + 16, bounds.size.width - 40, 26);
    _hintLabel.frame = CGRectMake(20, CGRectGetMaxY(_cropBox) + 20, bounds.size.width - 40, 20);

    CGFloat btnW = MIN(156, floor((bounds.size.width - 52) / 2));
    CGFloat btnY = bounds.size.height - safe.bottom - 66;
    _cancelBtn.frame = CGRectMake(20, btnY, btnW, 48);
    _doneBtn.frame = CGRectMake(bounds.size.width - 20 - btnW, btnY, btnW, 48);

    // Content insets allow every pixel of the photo to be dragged right up to the crop box edge.
    UIEdgeInsets inset = UIEdgeInsetsMake(CGRectGetMinY(_cropBox),
                                          CGRectGetMinX(_cropBox),
                                          bounds.size.height - CGRectGetMaxY(_cropBox),
                                          bounds.size.width - CGRectGetMaxX(_cropBox));
    _scroll.contentInset = inset;

    if (!_positioned && _image.size.width > 0 && _image.size.height > 0 && side > 0) {
        _positioned = YES;
        CGFloat scaleToFill = MAX(side / _image.size.width, side / _image.size.height);
        CGSize fitSize = CGSizeMake(_image.size.width * scaleToFill, _image.size.height * scaleToFill);
        _imageView.frame = (CGRect){CGPointZero, fitSize};
        _scroll.contentSize = fitSize;
        _scroll.minimumZoomScale = 1.0;
        _scroll.maximumZoomScale = 6.0;
        _scroll.zoomScale = 1.0;
        CGPoint centered = CGPointMake((fitSize.width - side) / 2.0 - inset.left,
                                       (fitSize.height - side) / 2.0 - inset.top);
        _scroll.contentOffset = centered;
    }
}

- (UIView *)viewForZoomingInScrollView:(UIScrollView *)scrollView {
    return _imageView;
}

- (void)cancelTapped {
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (void)doneTapped {
    if (!_image || _imageView.bounds.size.width <= 0 || _imageView.bounds.size.height <= 0) {
        [self dismissViewControllerAnimated:YES completion:nil];
        return;
    }
    // Convert on-screen crop box into imageView's local unzoomed coordinate space.
    CGRect cropInView = [_imageView convertRect:_cropBox fromView:self.view];
    CGFloat sx = _image.size.width / _imageView.bounds.size.width;
    CGFloat sy = _image.size.height / _imageView.bounds.size.height;
    CGRect cropInImage = CGRectMake(cropInView.origin.x * sx, cropInView.origin.y * sy,
                                    cropInView.size.width * sx, cropInView.size.height * sy);

    const CGFloat outSize = 1024.0;
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = 1.0;
    fmt.opaque = YES;
    UIGraphicsImageRenderer *renderer = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(outSize, outSize) format:fmt];
    UIImage *cropped = [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [UIColor.blackColor setFill];
        UIRectFill(CGRectMake(0, 0, outSize, outSize));
        CGFloat drawScale = outSize / MAX(1.0, cropInImage.size.width);
        CGRect drawRect = CGRectMake(-cropInImage.origin.x * drawScale,
                                     -cropInImage.origin.y * drawScale,
                                     _image.size.width * drawScale,
                                     _image.size.height * drawScale);
        [_image drawInRect:drawRect];
    }];

    void (^cb)(UIImage *) = self.onCrop;
    [self dismissViewControllerAnimated:YES completion:^{
        if (cb) cb(cropped);
    }];
}

@end

#pragma mark - App Icon Settings Page

@interface SGAppIconPage : SGPage <UIImagePickerControllerDelegate, UINavigationControllerDelegate>
@end

@implementation SGAppIconPage {
    NSArray<NSString *> *_files;
    UIView *_footer;
}

- (instancetype)init {
    if (!(self = [super initWithStyle:UITableViewStyleInsetGrouped])) return nil;
    self.title = @"App icon";
    _files = availableFiles();
    _footer = SGNote(@"Choose any photo from your gallery, zoom and crop it into an iOS squircle, then install it on your Home Screen via a configuration profile or export the 1024px PNG for Feather / ESign / Sideloadly. Built-in icons switch directly via iOS.");
    return self;
}

- (void)viewDidLoad {
    [super viewDidLoad];
    self.tableView.tableFooterView = _footer;
}

- (void)viewWillLayoutSubviews {
    [super viewWillLayoutSubviews];
    SGFitNote(self.tableView, _footer, 16, 24);
}

- (void)viewDidLayoutSubviews {
    [super viewDidLayoutSubviews];
    SGInsetForBars(self.tableView);
}

- (BOOL)hasBuiltInSection {
    if (@available(iOS 26.0, *)) return _files.count >= 2;
    return NO;
}

- (NSInteger)numberOfSectionsInTableView:(UITableView *)tableView {
    return [self hasBuiltInSection] ? 2 : 1;
}

- (NSString *)tableView:(UITableView *)tableView titleForHeaderInSection:(NSInteger)section {
    if (section == 0) return @"Custom icon (Gallery)";
    return @"Built-in Liquid Glass icons";
}

- (NSInteger)tableView:(UITableView *)table numberOfRowsInSection:(NSInteger)section {
    if (section == 0) return SGCustomAppIconImage() ? 4 : 1;
    return (NSInteger)_files.count;
}

- (UITableViewCell *)tableView:(UITableView *)table cellForRowAtIndexPath:(NSIndexPath *)path {
    if (path.section == 0) {
        UIImage *custom = SGCustomAppIconImage();
        UITableViewCell *cell = SGDequeueCell(table, @"customicon");
        cell.accessoryView = nil;
        cell.accessoryType = UITableViewCellAccessoryNone;
        cell.selectionStyle = UITableViewCellSelectionStyleDefault;

        if (path.row == 0) {
            NSString *title = custom ? @"Change & Crop from Gallery" : @"Choose from Gallery & Crop";
            NSString *sub = custom ? [NSString stringWithFormat:@"Custom 1024×1024  ·  %@", customIconLabel()] : @"Pick any photo and frame it as an app icon";
            SGFillCell(cell, title, sub, nil, nil);
            UIListContentConfiguration *content = [(UIListContentConfiguration *)cell.contentConfiguration copy];
            if (custom) {
                content.image = roundedPreview(custom, 44);
                content.imageProperties.maximumSize = CGSizeMake(44, 44);
                content.imageProperties.reservedLayoutSize = CGSizeMake(44, 44);
                content.imageToTextPadding = 14;
            } else {
                content.image = [UIImage systemImageNamed:@"photo.badge.plus"];
                content.imageProperties.tintColor = SGGreen();
            }
            cell.contentConfiguration = content;
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        } else if (path.row == 1) {
            SGFillCell(cell, @"Add to Home Screen", @"Installs a profile with your custom icon & name", nil, nil);
            UIListContentConfiguration *content = [(UIListContentConfiguration *)cell.contentConfiguration copy];
            content.image = [UIImage systemImageNamed:@"plus.app.fill"];
            content.imageProperties.tintColor = SGGreen();
            cell.contentConfiguration = content;
            cell.accessoryType = UITableViewCellAccessoryDisclosureIndicator;
        } else if (path.row == 2) {
            SGFillCell(cell, @"Export 1024px PNG", @"Save to Photos / Files for Feather or ESign", nil, nil);
            UIListContentConfiguration *content = [(UIListContentConfiguration *)cell.contentConfiguration copy];
            content.image = [UIImage systemImageNamed:@"square.and.arrow.up"];
            content.imageProperties.tintColor = UIColor.whiteColor;
            cell.contentConfiguration = content;
        } else {
            SGFillCell(cell, @"Remove Custom Icon", nil, nil, nil);
            UIListContentConfiguration *content = [(UIListContentConfiguration *)cell.contentConfiguration copy];
            content.textProperties.color = UIColor.systemRedColor;
            content.image = [UIImage systemImageNamed:@"trash"];
            content.imageProperties.tintColor = UIColor.systemRedColor;
            cell.contentConfiguration = content;
        }
        return cell;
    }

    UITableViewCell *cell = SGDequeueCell(table, @"appicon");
    cell.accessoryType = UITableViewCellAccessoryNone;
    cell.accessoryView = nil;
    NSString *file = _files[(NSUInteger)path.row];
    SGFillCell(cell, titleOf(file), nil, nil, nil);
    UIListContentConfiguration *content = [(UIListContentConfiguration *)cell.contentConfiguration copy];
    UIImage *img = preview(file);
    content.image = [file isEqualToString:@"Qiwi"] && img ? roundedPreview(img, 44) : img;
    content.imageProperties.maximumSize = CGSizeMake(44, 44);
    content.imageProperties.reservedLayoutSize = CGSizeMake(44, 44);
    content.imageToTextPadding = 14;
    cell.contentConfiguration = content;
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    if ([file isEqualToString:currentFile()]) {
        UIImageView *tick = SGSymbolView(@"checkmark", 13, UIImageSymbolWeightSemibold, 16);
        tick.tintColor = SGGreen();
        cell.accessoryView = tick;
    }
    return cell;
}

- (void)openGalleryPicker {
    if (![UIImagePickerController isSourceTypeAvailable:UIImagePickerControllerSourceTypePhotoLibrary]) {
        [self showAlert:@"Photo Library unavailable" message:@"Cannot access Photos on this device."];
        return;
    }
    UIImagePickerController *picker = [UIImagePickerController new];
    picker.sourceType = UIImagePickerControllerSourceTypePhotoLibrary;
    picker.allowsEditing = NO;
    picker.delegate = self;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)imagePickerControllerDidCancel:(UIImagePickerController *)picker {
    [picker dismissViewControllerAnimated:YES completion:nil];
}

- (void)imagePickerController:(UIImagePickerController *)picker didFinishPickingMediaWithInfo:(NSDictionary<UIImagePickerControllerInfoKey, id> *)info {
    UIImage *picked = info[UIImagePickerControllerOriginalImage];
    __weak typeof(self) weakSelf = self;
    [picker dismissViewControllerAnimated:YES completion:^{
        if (!picked) return;
        SGIconCropController *cropper = [[SGIconCropController alloc] initWithImage:picked];
        cropper.onCrop = ^(UIImage *cropped) {
            NSString *path = customIconPath();
            NSData *png = UIImagePNGRepresentation(cropped);
            if (path && png.length) {
                [png writeToFile:path atomically:YES];
                [NSNotificationCenter.defaultCenter postNotificationName:SGCustomAppIconDidChangeNotification object:nil];
                [weakSelf.tableView reloadData];
            }
        };
        [weakSelf presentViewController:cropper animated:YES completion:nil];
    }];
}

- (void)promptHomeScreenInstall {
    UIImage *custom = SGCustomAppIconImage();
    if (!custom) return;
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"Add to Home Screen"
                                                                   message:@"Enter the app name shown under your icon. Safari will download a configuration profile — open Settings > Profile Downloaded to install it."
                                                            preferredStyle:UIAlertControllerStyleAlert];
    [alert addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.text = customIconLabel();
        tf.placeholder = @"Spotify";
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    [alert addAction:[UIAlertAction actionWithTitle:@"Cancel" style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [alert addAction:[UIAlertAction actionWithTitle:@"Install Profile" style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSString *name = alert.textFields.firstObject.text;
        name = [name stringByTrimmingCharactersInSet:NSCharacterSet.whitespaceAndNewlineCharacterSet];
        if (!name.length) name = @"Spotify";
        [NSUserDefaults.standardUserDefaults setObject:name forKey:kCustomIconLabelKey];
        [weakSelf.tableView reloadData];
        installWebClipProfile(custom, name, ^(NSString *msg) {
            [weakSelf showAlert:@"Could not create profile" message:msg];
        });
    }]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)exportCustomPNGFromCell:(UITableViewCell *)cell {
    NSString *path = customIconPath();
    if (!path || ![NSFileManager.defaultManager fileExistsAtPath:path]) return;
    NSURL *fileURL = [NSURL fileURLWithPath:path];
    UIActivityViewController *sheet = [[UIActivityViewController alloc] initWithActivityItems:@[fileURL] applicationActivities:nil];
    if (sheet.popoverPresentationController && cell) {
        sheet.popoverPresentationController.sourceView = cell;
        sheet.popoverPresentationController.sourceRect = cell.bounds;
    }
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)showAlert:(NSString *)title message:(NSString *)message {
    UIAlertController *alert = [UIAlertController alertControllerWithTitle:title message:message preferredStyle:UIAlertControllerStyleAlert];
    [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleCancel handler:nil]];
    [self presentViewController:alert animated:YES completion:nil];
}

- (void)tableView:(UITableView *)table didSelectRowAtIndexPath:(NSIndexPath *)path {
    [table deselectRowAtIndexPath:path animated:YES];
    if (path.section == 0) {
        if (path.row == 0) {
            [self openGalleryPicker];
        } else if (path.row == 1) {
            [self promptHomeScreenInstall];
        } else if (path.row == 2) {
            [self exportCustomPNGFromCell:[table cellForRowAtIndexPath:path]];
        } else if (path.row == 3) {
            NSString *p = customIconPath();
            if (p) [NSFileManager.defaultManager removeItemAtPath:p error:nil];
            [NSNotificationCenter.defaultCenter postNotificationName:SGCustomAppIconDidChangeNotification object:nil];
            [table reloadData];
        }
        return;
    }

    NSString *file = _files[(NSUInteger)path.row];
    if ([file isEqualToString:currentFile()]) return;
    __weak UITableView *weakTable = table;
    [UIApplication.sharedApplication setAlternateIconName:alternateName(file) completionHandler:^(NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            SGLog(@"app icon: %@ -> %@", file, error ?: @"set");
            [weakTable reloadData];
            if (!error) return;
            UIAlertController *alert = [UIAlertController alertControllerWithTitle:@"The icon did not change"
                                                                          message:error.localizedDescription
                                                                   preferredStyle:UIAlertControllerStyleAlert];
            [alert addAction:[UIAlertAction actionWithTitle:@"OK" style:UIAlertActionStyleCancel handler:nil]];
            [SGTopController() presentViewController:alert animated:YES completion:nil];
        });
    }];
}

@end

SGModRow *SGAppIconRow(void) {
    SGModRow *row = SGPageRow(@"App icon", ^UIViewController *{ return [SGAppIconPage new]; });
    row.value = ^NSString *{
        if (SGCustomAppIconImage()) return @"Custom";
        if (@available(iOS 26.0, *)) {
            if (availableFiles().count >= 2) return titleOf(currentFile());
        }
        return @"Default";
    };
    return row;
}
