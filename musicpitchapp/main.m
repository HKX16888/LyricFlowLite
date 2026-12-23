// MusicPitch 0.2.0 —— 独立本地音乐播放器（参考 TimePitch 的用法）
// 用 AVAudioEngine + AVAudioUnitTimePitch 实时升降调（pitch，音分）/变速（rate），
// 只播放用户导入到 App 沙盒里的本地音频文件（mp3/m4a/wav/flac 等），
// 不注入系统 Music App / 音频守护进程，不联网，不需要任何特殊权限。

#import <UIKit/UIKit.h>
#import <AVFoundation/AVFoundation.h>
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#import <math.h>

static NSString *MPTimeString(double sec) {
    if (!(sec >= 0.0) || !isfinite(sec)) sec = 0.0;
    long s = (long)lround(sec);
    return [NSString stringWithFormat:@"%ld:%02ld", s / 60, s % 60];
}

static NSArray<NSString *> *MPAudioExtensions(void) {
    return @[ @"mp3", @"m4a", @"wav", @"aiff", @"aif", @"flac", @"aac", @"caf" ];
}

static void MPLog(NSString *fmt, ...) NS_FORMAT_FUNCTION(1, 2);
static void MPLog(NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *msg = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSLog(@"[MusicPitch] %@", msg);
    static NSString *logPath = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSArray<NSString *> *dirs = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
        NSString *dir = dirs.firstObject ?: NSTemporaryDirectory();
        logPath = [dir stringByAppendingPathComponent:@"MusicPitch.log"];
    });
    @try {
        NSFileManager *fm = [NSFileManager defaultManager];
        if (![fm fileExistsAtPath:logPath]) [fm createFileAtPath:logPath contents:nil attributes:nil];
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:logPath];
        if (fh) {
            [fh seekToEndOfFile];
            NSData *d = [[msg stringByAppendingString:@"\n"] dataUsingEncoding:NSUTF8StringEncoding];
            [fh writeData:d];
            [fh closeFile];
        }
    } @catch (NSException *e) {
        (void)e;
    }
}

#pragma mark - View Controller

@interface MPViewController : UIViewController <UITableViewDataSource, UITableViewDelegate,
                                                UIDocumentPickerDelegate>
@property (nonatomic, strong) AVAudioEngine *engine;
@property (nonatomic, strong) AVAudioPlayerNode *player;
@property (nonatomic, strong) AVAudioUnitTimePitch *timePitch;
@property (nonatomic, strong) AVAudioFile *audioFile;
@property (nonatomic, copy) NSString *currentPath;

@property (nonatomic, strong) NSArray<NSURL *> *files;
@property (nonatomic, assign) NSUInteger playToken;
@property (nonatomic, assign) int semitones;      // -12 ... +12
@property (nonatomic, assign) double tempo;       // 0.5 ... 2.0
@property (nonatomic, assign) double lastSeconds;
@property (nonatomic, assign) BOOL seeking;
@property (nonatomic, assign) BOOL finished;

@property (nonatomic, strong) UITableView *tableView;
@property (nonatomic, strong) UILabel *emptyLabel;
@property (nonatomic, strong) UILabel *nowLabel;
@property (nonatomic, strong) UILabel *timeLabel;
@property (nonatomic, strong) UILabel *pitchLabel;
@property (nonatomic, strong) UILabel *tempoLabel;
@property (nonatomic, strong) UISlider *progressSlider;
@property (nonatomic, strong) UISlider *pitchSlider;
@property (nonatomic, strong) UISlider *tempoSlider;
@property (nonatomic, strong) UIButton *playButton;
@property (nonatomic, strong) NSTimer *timer;
@end

@implementation MPViewController

- (void)viewDidLoad {
    [super viewDidLoad];
    self.semitones = 0;
    self.tempo = 1.0;
    self.files = @[];

    self.view.backgroundColor = [UIColor colorWithRed:0.07 green:0.07 blue:0.08 alpha:1.0];
    [self setupAudio];
    [self setupUI];
    [self refreshFiles];
    [self refreshControlTexts];

    self.timer = [NSTimer scheduledTimerWithTimeInterval:0.25
                                                  target:self
                                                selector:@selector(tick)
                                                userInfo:nil
                                                 repeats:YES];
}

- (void)dealloc {
    [_timer invalidate];
}

#pragma mark Audio engine

- (void)setupAudio {
    AVAudioSession *session = [AVAudioSession sharedInstance];
    NSError *err = nil;
    if (![session setCategory:AVAudioSessionCategoryPlayback error:&err]) {
        MPLog(@"audio session category failed: %@", err.localizedDescription);
    }
    if (![session setActive:YES error:&err]) {
        MPLog(@"audio session active failed: %@", err.localizedDescription);
    }
    self.engine = [[AVAudioEngine alloc] init];
    self.player = [[AVAudioPlayerNode alloc] init];
    self.timePitch = [[AVAudioUnitTimePitch alloc] init];
    [self.engine attachNode:self.player];
    [self.engine attachNode:self.timePitch];
    MPLog(@"engine prepared");
}

- (double)durationSeconds {
    AVAudioFile *f = self.audioFile;
    if (!f) return 0.0;
    double sr = f.processingFormat.sampleRate;
    if (sr <= 0.0) return 0.0;
    return (double)f.length / sr;
}

- (void)applyPitchAndTempo {
    self.timePitch.pitch = (float)self.semitones * 100.0f;
    self.timePitch.rate = (float)self.tempo;
}

- (void)stopPlaybackClearFile:(BOOL)clearFile {
    self.playToken += 1;
    [self.player stop];
    self.finished = NO;
    self.lastSeconds = 0.0;
    if (clearFile) {
        self.audioFile = nil;
        self.currentPath = nil;
        self.nowLabel.text = @"未选择歌曲";
        self.progressSlider.value = 0.0f;
        self.timeLabel.text = @"0:00 / 0:00";
    }
    [self refreshPlayButton];
}

- (void)playURL:(NSURL *)url {
    if (!url) return;
    MPLog(@"play: %@", url.lastPathComponent);
    @try {
        [self stopPlaybackClearFile:YES];
        NSError *err = nil;
        AVAudioFile *file = [[AVAudioFile alloc] initForReading:url error:&err];
        if (!file) {
            MPLog(@"open failed: %@", err.localizedDescription);
            self.nowLabel.text = [NSString stringWithFormat:@"打不开：%@", url.lastPathComponent];
            return;
        }
        [self.engine stop];
        [self.engine disconnectNodeOutput:self.player];
        [self.engine disconnectNodeOutput:self.timePitch];

        AVAudioFormat *fmt = file.processingFormat;
        [self.engine connect:self.player to:self.timePitch format:fmt];
        [self.engine connect:self.timePitch to:self.engine.mainMixerNode format:fmt];
        [self.engine prepare];

        NSError *e2 = nil;
        if (![self.engine startAndReturnError:&e2]) {
            MPLog(@"engine start failed: %@", e2.localizedDescription);
            self.nowLabel.text = @"音频引擎启动失败";
            return;
        }
        self.audioFile = file;
        self.currentPath = url.path;
        self.nowLabel.text = url.lastPathComponent;
        self.finished = NO;
        self.lastSeconds = 0.0;
        [self applyPitchAndTempo];
        [self scheduleFromFrame:0 autoplay:YES];
    } @catch (NSException *e) {
        MPLog(@"play exception: %@ - %@", e.name, e.reason);
        self.nowLabel.text = @"播放出错";
        [self stopPlaybackClearFile:NO];
    }
}

- (void)scheduleFromFrame:(AVAudioFramePosition)frame autoplay:(BOOL)autoplay {
    AVAudioFile *file = self.audioFile;
    if (!file) return;
    AVAudioFramePosition len = file.length;
    if (frame < 0) frame = 0;
    if (frame >= len) {
        self.finished = YES;
        self.lastSeconds = [self durationSeconds];
        [self refreshPlayButton];
        return;
    }
    AVAudioFrameCount remain = (AVAudioFrameCount)(len - frame);
    self.playToken += 1;
    NSUInteger token = self.playToken;
    self.finished = NO;
    self.lastSeconds = (double)frame / file.processingFormat.sampleRate;
    __weak typeof(self) weakSelf = self;
    [self.player scheduleSegment:file
                   startingFrame:frame
                      frameCount:remain
                          atTime:nil
               completionHandler:^{
        dispatch_async(dispatch_get_main_queue(), ^{
            MPViewController *ss = weakSelf;
            if (!ss) return;
            if (token != ss.playToken) return;
            ss.playToken += 1;
            ss.finished = YES;
            ss.lastSeconds = [ss durationSeconds];
            ss.progressSlider.value = 1.0f;
            [ss tick];
            [ss refreshPlayButton];
            MPLog(@"finished: %@", ss.nowLabel.text);
        });
    }];
    if (autoplay) [self.player play];
    [self refreshPlayButton];
    [self tick];
}

- (void)playPauseTapped {
    if (!self.audioFile) {
        if (self.files.count > 0) [self playURL:self.files.firstObject];
        return;
    }
    if (self.player.isPlaying) {
        [self.player pause];
    } else if (self.finished) {
        [self scheduleFromFrame:0 autoplay:YES];
    } else {
        [self.player play];
    }
    [self refreshPlayButton];
}

- (void)progressChanged:(UISlider *)slider {
    // 拖动过程中只预览时间
    self.seeking = YES;
    double dur = [self durationSeconds];
    self.timeLabel.text = [NSString stringWithFormat:@"%@ / %@",
                           MPTimeString((double)slider.value * dur), MPTimeString(dur)];
}

- (void)progressTouchEnded:(UISlider *)slider {
    self.seeking = NO;
    if (!self.audioFile) return;
    BOOL wasPlaying = self.player.isPlaying;
    AVAudioFramePosition len = self.audioFile.length;
    AVAudioFramePosition frame = (AVAudioFramePosition)((double)slider.value * (double)len);
    if (frame < 0) frame = 0;
    if (frame >= len) frame = len > 0 ? len - 1 : 0;
    self.playToken += 1;
    [self.player stop];
    [self scheduleFromFrame:frame autoplay:wasPlaying];
}

- (void)tick {
    if (self.audioFile && !self.seeking) {
        double dur = [self durationSeconds];
        double cur = self.lastSeconds;
        if (self.player.isPlaying) {
            AVAudioTime *nt = self.player.lastRenderTime;
            if (nt) {
                AVAudioTime *pt = [self.player playerTimeForNodeTime:nt];
                if (pt) {
                    double sr = self.audioFile.processingFormat.sampleRate;
                    if (sr > 0.0) cur = (double)pt.sampleTime / sr;
                }
            }
        }
        if (cur < 0.0) cur = 0.0;
        if (dur > 0.0 && cur > dur) cur = dur;
        self.lastSeconds = cur;
        self.progressSlider.value = dur > 0.0 ? (float)(cur / dur) : 0.0f;
        self.timeLabel.text = [NSString stringWithFormat:@"%@ / %@", MPTimeString(cur), MPTimeString(dur)];
    }
}

#pragma mark Pitch & tempo

- (void)pitchChanged:(UISlider *)slider {
    int semi = (int)lroundf(slider.value);
    if (semi < -12) semi = -12;
    if (semi > 12) semi = 12;
    slider.value = (float)semi;
    self.semitones = semi;
    [self applyPitchAndTempo];
    [self refreshControlTexts];
}

- (void)tempoChanged:(UISlider *)slider {
    double t = round((double)slider.value * 20.0) / 20.0; // 0.05 步进
    if (t < 0.5) t = 0.5;
    if (t > 2.0) t = 2.0;
    slider.value = (float)t;
    self.tempo = t;
    [self applyPitchAndTempo];
    [self refreshControlTexts];
}

- (void)resetTapped {
    self.semitones = 0;
    self.tempo = 1.0;
    self.pitchSlider.value = 0.0f;
    self.tempoSlider.value = 1.0f;
    [self applyPitchAndTempo];
    [self refreshControlTexts];
}

- (void)refreshControlTexts {
    int s = self.semitones;
    if (s == 0) {
        self.pitchLabel.text = @"音调：原调（0 半音）";
    } else {
        self.pitchLabel.text = [NSString stringWithFormat:@"音调：%+d 半音（%@）", s, s > 0 ? @"升调" : @"降调"];
    }
    self.tempoLabel.text = [NSString stringWithFormat:@"速度：%.2fx", self.tempo];
}

- (void)refreshPlayButton {
    NSString *title = nil;
    if (!self.audioFile) title = @"▶ 播放选中歌曲";
    else if (self.player.isPlaying) title = @"❚❚ 暂停";
    else if (self.finished) title = @"↺ 重新播放";
    else title = @"▶ 播放";
    [self.playButton setTitle:title forState:UIControlStateNormal];
}

#pragma mark File list / import

- (NSString *)documentsPath {
    return NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject ?: NSTemporaryDirectory();
}

- (void)refreshFiles {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *docs = [self documentsPath];
    NSMutableArray<NSURL *> *list = [NSMutableArray array];
    NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:docs error:NULL];
    for (NSString *name in items) {
        NSString *ext = name.pathExtension.lowercaseString;
        if (![MPAudioExtensions() containsObject:ext]) continue;
        NSURL *u = [NSURL fileURLWithPath:[docs stringByAppendingPathComponent:name]];
        [list addObject:u];
    }
    [list sortUsingComparator:^NSComparisonResult(NSURL *a, NSURL *b) {
        return [a.lastPathComponent localizedCaseInsensitiveCompare:b.lastPathComponent];
    }];
    self.files = list;
    [self.tableView reloadData];
    self.emptyLabel.hidden = list.count > 0;
    if (!self.audioFile && list.count > 0) {
        self.nowLabel.text = [NSString stringWithFormat:@"已找到 %lu 首，点列表播放", (unsigned long)list.count];
    }
    MPLog(@"files refreshed: %lu", (unsigned long)list.count);
}

- (void)importTapped {
    UIDocumentPickerViewController *picker = nil;
    @try {
        picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[ UTTypeAudio ]
                                                                            asCopy:NO];
    } @catch (NSException *e) {
        MPLog(@"picker exception: %@", e.reason);
        picker = nil;
    }
    if (!picker) return;
    picker.delegate = self;
    picker.allowsMultipleSelection = YES;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *docs = [self documentsPath];
    NSMutableArray<NSURL *> *added = [NSMutableArray array];
    for (NSURL *u in urls) {
        BOOL scoped = [u startAccessingSecurityScopedResource];
        NSString *name = u.lastPathComponent;
        if (name.length == 0) {
            if (scoped) [u stopAccessingSecurityScopedResource];
            continue;
        }
        NSURL *dst = [NSURL fileURLWithPath:[docs stringByAppendingPathComponent:name]];
        NSString *base = name.stringByDeletingPathExtension;
        NSString *ext = name.pathExtension;
        int n = 1;
        while ([fm fileExistsAtPath:dst.path]) {
            NSString *alt = ext.length > 0 ? [NSString stringWithFormat:@"%@ (%d).%@", base, n, ext]
                                           : [NSString stringWithFormat:@"%@ (%d)", base, n];
            dst = [NSURL fileURLWithPath:[docs stringByAppendingPathComponent:alt]];
            n++;
        }
        NSError *err = nil;
        if (![fm copyItemAtURL:u toURL:dst error:&err]) {
            MPLog(@"import failed %@: %@", name, err.localizedDescription);
        } else {
            [added addObject:dst];
            MPLog(@"imported: %@", dst.lastPathComponent);
        }
        if (scoped) [u stopAccessingSecurityScopedResource];
    }
    [self refreshFiles];
    if (added.count > 0) [self playURL:added.firstObject];
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller {
    MPLog(@"picker cancelled");
}

#pragma mark Table

- (NSInteger)tableView:(UITableView *)tableView numberOfRowsInSection:(NSInteger)section {
    return (NSInteger)self.files.count;
}

- (UITableViewCell *)tableView:(UITableView *)tableView cellForRowAtIndexPath:(NSIndexPath *)indexPath {
    static NSString *cellID = @"MPFileCell";
    UITableViewCell *cell = [tableView dequeueReusableCellWithIdentifier:cellID];
    if (!cell) {
        cell = [[UITableViewCell alloc] initWithStyle:UITableViewCellStyleSubtitle reuseIdentifier:cellID];
    }
    NSURL *u = self.files[(NSUInteger)indexPath.row];
    BOOL playing = (self.currentPath != nil && [u.path isEqualToString:self.currentPath]);
    cell.textLabel.text = u.lastPathComponent;
    cell.textLabel.textColor = playing ? [UIColor colorWithRed:1.0 green:0.84 blue:0.0 alpha:1.0] : UIColor.whiteColor;
    cell.detailTextLabel.text = playing ? @"正在播放" : @"";
    cell.detailTextLabel.textColor = [UIColor colorWithWhite:1.0 alpha:0.55];
    cell.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.05];
    cell.selectionStyle = UITableViewCellSelectionStyleDefault;
    UIView *sel = [[UIView alloc] init];
    sel.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.12];
    cell.selectedBackgroundView = sel;
    return cell;
}

- (void)tableView:(UITableView *)tableView didSelectRowAtIndexPath:(NSIndexPath *)indexPath {
    if (indexPath.row >= (NSInteger)self.files.count) return;
    NSURL *u = self.files[(NSUInteger)indexPath.row];
    [tableView deselectRowAtIndexPath:indexPath animated:YES];
    [self playURL:u];
    [self.tableView reloadData];
}

#pragma mark UI

- (void)setupUI {
    UILabel *title = [[UILabel alloc] init];
    title.translatesAutoresizingMaskIntoConstraints = NO;
    title.text = @"音乐升降调";
    title.textColor = UIColor.whiteColor;
    title.font = [UIFont systemFontOfSize:24 weight:UIFontWeightBold];
    [self.view addSubview:title];

    UIButton *import = [UIButton buttonWithType:UIButtonTypeSystem];
    import.translatesAutoresizingMaskIntoConstraints = NO;
    [import setTitle:@"导入音频" forState:UIControlStateNormal];
    [import setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
    import.titleLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    import.backgroundColor = [UIColor colorWithRed:1.0 green:0.7 blue:0.0 alpha:1.0];
    import.layer.cornerRadius = 17;
    import.contentEdgeInsets = UIEdgeInsetsMake(7, 16, 7, 16);
    [import addTarget:self action:@selector(importTapped) forControlEvents:UIControlEventTouchUpInside];
    [self.view addSubview:import];

    UILabel *hint = [[UILabel alloc] init];
    hint.translatesAutoresizingMaskIntoConstraints = NO;
    hint.text = @"本地 mp3 / m4a / wav / flac · 点「导入音频」从文件选歌，也可用「文件」App 把歌放进 我的 iPhone › MusicPitch";
    hint.numberOfLines = 0;
    hint.textColor = [UIColor colorWithWhite:1.0 alpha:0.5];
    hint.font = [UIFont systemFontOfSize:12 weight:UIFontWeightRegular];
    [self.view addSubview:hint];

    UITableView *table = [[UITableView alloc] initWithFrame:CGRectZero style:UITableViewStylePlain];
    table.translatesAutoresizingMaskIntoConstraints = NO;
    table.dataSource = self;
    table.delegate = self;
    table.rowHeight = 56.0;
    table.backgroundColor = UIColor.clearColor;
    table.separatorColor = [UIColor colorWithWhite:1.0 alpha:0.08];
    table.tableFooterView = [[UIView alloc] init];
    self.tableView = table;
    [self.view addSubview:table];

    UILabel *empty = [[UILabel alloc] init];
    empty.translatesAutoresizingMaskIntoConstraints = NO;
    empty.text = @"还有没有歌？\n点右上角「导入音频」选择本地 mp3 文件";
    empty.numberOfLines = 0;
    empty.textAlignment = NSTextAlignmentCenter;
    empty.textColor = [UIColor colorWithWhite:1.0 alpha:0.38];
    empty.font = [UIFont systemFontOfSize:14 weight:UIFontWeightRegular];
    self.emptyLabel = empty;
    [self.view addSubview:empty];

    UIView *panel = [[UIView alloc] init];
    panel.translatesAutoresizingMaskIntoConstraints = NO;
    panel.backgroundColor = [UIColor colorWithRed:0.12 green:0.12 blue:0.14 alpha:1.0];
    panel.layer.cornerRadius = 20;
    panel.layer.maskedCorners = kCALayerMinXMinYCorner | kCALayerMaxXMinYCorner;
    [self.view addSubview:panel];

    UILabel *now = [[UILabel alloc] init];
    now.text = @"未选择歌曲";
    now.textColor = UIColor.whiteColor;
    now.font = [UIFont systemFontOfSize:15 weight:UIFontWeightSemibold];
    now.lineBreakMode = NSLineBreakByTruncatingMiddle;
    self.nowLabel = now;

    UISlider *progress = [[UISlider alloc] init];
    progress.minimumValue = 0.0f;
    progress.maximumValue = 1.0f;
    progress.minimumTrackTintColor = [UIColor colorWithRed:1.0 green:0.84 blue:0.0 alpha:1.0];
    progress.maximumTrackTintColor = [UIColor colorWithWhite:1.0 alpha:0.2];
    [progress addTarget:self action:@selector(progressChanged:) forControlEvents:UIControlEventValueChanged];
    [progress addTarget:self action:@selector(progressTouchEnded:) forControlEvents:UIControlEventTouchUpInside | UIControlEventTouchUpOutside | UIControlEventTouchCancel];
    self.progressSlider = progress;

    UILabel *time = [[UILabel alloc] init];
    time.text = @"0:00 / 0:00";
    time.textColor = [UIColor colorWithWhite:1.0 alpha:0.6];
    time.font = [UIFont monospacedDigitSystemFontOfSize:12 weight:UIFontWeightMedium];
    self.timeLabel = time;

    UIButton *play = [UIButton buttonWithType:UIButtonTypeCustom];
    play.backgroundColor = [UIColor colorWithRed:1.0 green:0.84 blue:0.0 alpha:1.0];
    [play setTitle:@"▶ 播放选中歌曲" forState:UIControlStateNormal];
    [play setTitleColor:UIColor.blackColor forState:UIControlStateNormal];
    play.titleLabel.font = [UIFont systemFontOfSize:17 weight:UIFontWeightBold];
    play.layer.cornerRadius = 14;
    play.contentEdgeInsets = UIEdgeInsetsMake(10, 16, 10, 16);
    [play addTarget:self action:@selector(playPauseTapped) forControlEvents:UIControlEventTouchUpInside];
    self.playButton = play;

    UILabel *pitch = [[UILabel alloc] init];
    pitch.textColor = UIColor.whiteColor;
    pitch.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    self.pitchLabel = pitch;

    UIButton *reset = [UIButton buttonWithType:UIButtonTypeSystem];
    [reset setTitle:@"还原" forState:UIControlStateNormal];
    [reset setTitleColor:[UIColor colorWithWhite:1.0 alpha:0.9] forState:UIControlStateNormal];
    reset.titleLabel.font = [UIFont systemFontOfSize:12 weight:UIFontWeightSemibold];
    reset.backgroundColor = [UIColor colorWithWhite:1.0 alpha:0.14];
    reset.layer.cornerRadius = 13;
    reset.contentEdgeInsets = UIEdgeInsetsMake(5, 14, 5, 14);
    [reset addTarget:self action:@selector(resetTapped) forControlEvents:UIControlEventTouchUpInside];
    reset.translatesAutoresizingMaskIntoConstraints = NO;
    [reset setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    UISlider *pitchSlider = [[UISlider alloc] init];
    pitchSlider.minimumValue = -12.0f;
    pitchSlider.maximumValue = 12.0f;
    pitchSlider.value = 0.0f;
    pitchSlider.minimumTrackTintColor = [UIColor colorWithRed:1.0 green:0.84 blue:0.0 alpha:1.0];
    pitchSlider.maximumTrackTintColor = [UIColor colorWithWhite:1.0 alpha:0.2];
    [pitchSlider addTarget:self action:@selector(pitchChanged:) forControlEvents:UIControlEventValueChanged];
    self.pitchSlider = pitchSlider;

    UILabel *tempo = [[UILabel alloc] init];
    tempo.textColor = UIColor.whiteColor;
    tempo.font = [UIFont systemFontOfSize:14 weight:UIFontWeightSemibold];
    self.tempoLabel = tempo;

    UISlider *tempoSlider = [[UISlider alloc] init];
    tempoSlider.minimumValue = 0.5f;
    tempoSlider.maximumValue = 2.0f;
    tempoSlider.value = 1.0f;
    tempoSlider.minimumTrackTintColor = [UIColor colorWithRed:0.35 green:0.78 blue:1.0 alpha:1.0];
    tempoSlider.maximumTrackTintColor = [UIColor colorWithWhite:1.0 alpha:0.2];
    [tempoSlider addTarget:self action:@selector(tempoChanged:) forControlEvents:UIControlEventValueChanged];
    self.tempoSlider = tempoSlider;

    // 面板内部用垂直 stack
    UIStackView *topRow = [[UIStackView alloc] initWithArrangedSubviews:@[ now, reset ]];
    topRow.axis = UILayoutConstraintAxisHorizontal;
    topRow.alignment = UIStackViewAlignmentCenter;
    topRow.spacing = 8;

    UIStackView *stack = [[UIStackView alloc] initWithArrangedSubviews:@[ topRow, progress, time, play, pitch, pitchSlider, tempo, tempoSlider ]];
    stack.translatesAutoresizingMaskIntoConstraints = NO;
    stack.axis = UILayoutConstraintAxisVertical;
    stack.spacing = 8;
    stack.alignment = UIStackViewAlignmentFill;
    [panel addSubview:stack];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [title.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:20],
        [title.topAnchor constraintEqualToAnchor:safe.topAnchor constant:10],
        [import.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-20],
        [import.centerYAnchor constraintEqualToAnchor:title.centerYAnchor],
        [import.heightAnchor constraintEqualToConstant:34],
        [import.leadingAnchor constraintGreaterThanOrEqualToAnchor:title.trailingAnchor constant:8],

        [hint.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:20],
        [hint.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-20],
        [hint.topAnchor constraintEqualToAnchor:title.bottomAnchor constant:6],

        [table.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [table.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [table.topAnchor constraintEqualToAnchor:hint.bottomAnchor constant:8],
        [table.bottomAnchor constraintEqualToAnchor:panel.topAnchor],

        [empty.centerXAnchor constraintEqualToAnchor:table.centerXAnchor],
        [empty.centerYAnchor constraintEqualToAnchor:table.centerYAnchor],
        [empty.leadingAnchor constraintGreaterThanOrEqualToAnchor:safe.leadingAnchor constant:30],
        [empty.trailingAnchor constraintLessThanOrEqualToAnchor:safe.trailingAnchor constant:-30],

        [panel.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [panel.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [panel.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],
        [panel.topAnchor constraintGreaterThanOrEqualToAnchor:table.bottomAnchor],

        [stack.leadingAnchor constraintEqualToAnchor:panel.leadingAnchor constant:18],
        [stack.trailingAnchor constraintEqualToAnchor:panel.trailingAnchor constant:-18],
        [stack.topAnchor constraintEqualToAnchor:panel.topAnchor constant:14],
        [stack.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-10]
    ]];

    [self refreshPlayButton];
}

@end

#pragma mark - App / Scene delegate

@interface MPAppDelegate : UIResponder <UIApplicationDelegate>
@end
@implementation MPAppDelegate
- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions {
    (void)application; (void)launchOptions;
    return YES;
}
@end

@interface MPSceneDelegate : UIResponder <UIWindowSceneDelegate>
@property (nonatomic, strong) UIWindow *window;
@end
@implementation MPSceneDelegate
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session options:(UISceneConnectionOptions *)connectionOptions {
    (void)session; (void)connectionOptions;
    if (![scene isKindOfClass:[UIWindowScene class]]) return;
    UIWindowScene *ws = (UIWindowScene *)scene;
    self.window = [[UIWindow alloc] initWithWindowScene:ws];
    self.window.rootViewController = [[MPViewController alloc] init];
    [self.window makeKeyAndVisible];
}
@end

int main(int argc, char *argv[]) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([MPAppDelegate class]));
    }
}
