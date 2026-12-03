//
//  FudaiEngine.m
//  V2 状态机引擎
//
//  需求映射:
//   1/12 非直播间 → Idle,只跑 3s 心跳(看 looksLikeLiveRoom),不做任何视图扫描/注入
//   2    进房 → RoomScan,重置全部房间状态
//   3    无福袋 → 直接划走 + 房间指纹校验,失败重试
//   4    有福袋 → 时间参数(maxDrawWaitSec)过滤 + 结构化条件解析
//   5    口令 → 直发评论 + H5 参与
//   6    关注/分享/粉丝团 → 各自开关;粉丝团钻石花费受 allowDiamondSpend/maxDiamondCost 双重控制
//   7    条件不满足 → 立即划走 + 校验
//   8    开奖 → H5 点「知道了」关弹窗 → drawWaitSec 等待新福袋,超时划走
//   9    所有动作有开关,所有等待有参数,日志沿用 FuLog/FuLogKey/FuSetQuietLog
//   10   钻石红包 → 免费才抢;付费需开关+上限都允许
//   11   秒抢 → 240ms 快速通道,免费钻石红包/福袋优先
//

#import "FudaiEngine.h"
#import "FudaiProbe.h"
#import "FudaiScan.h"
#import "FudaiScan+V2.h"
#import "FudaiUI.h"
#import <stdlib.h>

typedef NS_ENUM(NSInteger, FuV2Stage) {
    FuV2StageIdle = 0,          // 非直播间(静默)
    FuV2StageRoomScan,          // 房间内:找福袋/钻石红包
    FuV2StageAnalyze,           // 条件解析中(等待数据就绪)
    FuV2StageParticipate,       // 执行参与动作
    FuV2StageDrawWait,          // 开奖后等待新福袋
    FuV2StageSwipe,             // 划走 + 校验
};

static NSString *FuV2StageName(FuV2Stage stage) {
    switch (stage) {
        case FuV2StageIdle:        return @"静默监控";
        case FuV2StageRoomScan:    return @"扫描房间";
        case FuV2StageAnalyze:     return @"解析条件";
        case FuV2StageParticipate: return @"参与中";
        case FuV2StageDrawWait:    return @"开奖等待";
        case FuV2StageSwipe:       return @"划走校验";
    }
    return @"?";
}

static NSArray *FuV2BagKeys(void) { return @[@"福袋", @"金福袋", @"超级福袋"]; }
static NSArray *FuV2WinKeys(void) { return @[@"恭喜中奖", @"你已中奖", @"已中奖", @"中奖啦", @"恭喜你抽中"]; }
// 直播间已结束(下播)的可见文本特征:等待/参与都没意义,立即划走
static NSArray *FuV2LiveEndedKeys(void) { return @[@"直播已结束", @"下场直播更精彩", @"开播通知我"]; }

@interface FudaiEngine ()
@property (assign, nonatomic) BOOL running;
@property (assign, nonatomic) FuV2Stage stage;
@property (strong, nonatomic) NSTimer *heartbeat;
@property (assign, nonatomic) BOOL ticking;            // 防重入
@property (assign, nonatomic) NSInteger tickCount;

@property (copy, nonatomic) NSString *roomIdentity;    // 进房指纹
@property (strong, nonatomic) NSDate *roomEnteredAt;
@property (assign, nonatomic) NSInteger bagRound;
@property (assign, nonatomic) BOOL bagSeen;
@property (strong, nonatomic) NSDate *bagGoneSince;
@property (assign, nonatomic) BOOL roundHandled;       // 本轮已经做过参与/跳过决策
@property (assign, nonatomic) BOOL roundJoined;        // 本轮确实参与过(开奖监控的前提)
@property (copy, nonatomic) NSString *roundSigLid;     // 本轮福袋身份三分量(分量级比对,抗读数抖动)
@property (copy, nonatomic) NSString *roundSigCond;
@property (copy, nonatomic) NSString *roundSigCode;
@property (copy, nonatomic) NSString *sentCode;        // 本轮已发口令
@property (assign, nonatomic) NSInteger actionStep;    // 参与动作分步推进
@property (strong, nonatomic) NSDate *lastActionAt;
@property (strong, nonatomic) NSDate *participateSince; // 本轮参与阶段起点(超时熔断用)
@property (strong, nonatomic) NSDate *dataReadySince;  // 福袋数据首次就绪时刻(等 remain/条件填齐)
@property (assign, nonatomic) BOOL codeJoinTriggered;   // 本轮口令成功后是否已直触参与
@property (assign, nonatomic) BOOL commentPending;      // 口令评论链路进行中(点入口→输入→发送→验证→收起),未回调前禁止推进
@property (strong, nonatomic) NSDate *panelDelayUntil;  // 评论输入面板收起前禁止打开福袋面板(防「取消」/toggle 互相误关)
@property (assign, nonatomic) BOOL clearedWakeDone;     // 本房是否已做过清屏唤醒(避免反复点画面)

@property (strong, nonatomic) NSDate *drawWaitUntil;   // 开奖后等待截止(阶段B) / 等开奖安全网(阶段A)
@property (assign, nonatomic) BOOL awaitingDraw;       // YES=阶段A等开奖(倒计时读官方实时) NO=阶段B开奖后等待
@property (strong, nonatomic) NSDate *notLiveSince;    // 连续"非直播间"起点(leaveRoom 防抖)
@property (copy, nonatomic) NSString *lastJoinLid;     // 最近参与福袋身份三分量(跨房间保留,防误判换房后重复发口令)
@property (copy, nonatomic) NSString *lastJoinCond;
@property (copy, nonatomic) NSString *lastJoinCode;
@property (strong, nonatomic) NSDate *lastJoinAt;      // 最近参与时刻
@property (strong, nonatomic) NSDate *joinedAt;        // 本轮参与成功时刻(防参与后立刻误判新福袋)
@property (assign, nonatomic) BOOL popupDismissed;     // 开奖结果弹窗是否已确认关闭(成功打标记,不再每拍烧线程)
@property (assign, nonatomic) BOOL drawReported;
@property (assign, nonatomic) BOOL wonThisRoom;
@property (strong, nonatomic) NSDate *lastCountdownLogAt; // 倒计时类日志 10s 节流(等开奖/开奖后等待)
@property (assign, nonatomic) NSInteger lastWaitRemain;   // 阶段A上一拍剩余秒数(检测倒计时回跳=新福袋兜底)

@property (assign, nonatomic) NSInteger swipeRetry;
@property (strong, nonatomic) NSDate *swipeStartedAt;
@property (copy, nonatomic) NSString *swipeReason;
@property (assign, nonatomic) NSInteger swipeBagRemain;  // 切台时福袋剩余秒数,用于识破「假切台」(滚动但福袋没变)
@property (assign, nonatomic) BOOL diamondHandledInRoom; // (保留字段,红包逻辑已 tick 级化)
@property (assign, nonatomic) NSInteger redpackTries;      // 本房红包动作计数(上限12,防死循环)
@property (assign, nonatomic) NSDate *redpackGrabbedAt;    // 最近一次点「抢」成功(4s 内不重开弹窗)
@property (assign, nonatomic) NSDate *redpackSkipUntil;    // 条件红包跳过期(8s 内不再开弹窗)
@property (assign, nonatomic) NSInteger redpackConfirmTries; // 条件红包确认框补点次数
@property (assign, nonatomic) NSInteger redpackGrabCount;    // 本房点「抢」次数(诊断用)
@property (assign, nonatomic) NSDate *redpackPendantWaitUntil; // 点挂件后等 Lynx 弹窗渲染(5s 内不重按)
@property (assign, nonatomic) NSInteger redpackPendantTries;   // 点挂件开弹窗次数(3 次没起就放弃本房)
@property (assign, nonatomic) BOOL redpackGiveUpLogged;        // 放弃诊断只打一次
@property (assign, nonatomic) NSDate *redpackFirstSeenAt;      // 本房红包首次发现(划走避让 15s 预算起点)
@property (assign, nonatomic) BOOL redpackPopupWasShowing;     // 上一拍红包弹窗在屏(收起瞬间报一次抢完总结)
@property (assign, nonatomic) NSInteger redpackGrabNoResp;     // 连续点「抢」无响应计数(4 次=假弹窗/空弹窗,熔断转挂件)
@property (assign, nonatomic) NSInteger redpackPendantIndex;   // 当前轮换的红包挂件(0 起,16:23 实测一房多红包)
@property (assign, nonatomic) BOOL redpackExhausted;           // 本房红包挂件全部为条件红包(轮换完毕,放行划走)
@property (assign, nonatomic) NSDate *redpackRotateAt;         // 上次条件红包轮换时刻(2.5s 防抖,防每拍 index++)
@property (assign, nonatomic) NSInteger redpackModelDumpTries; // 红包模型 dump 尝试次数(每房 ≤4,拿到即停)

@property (copy, nonatomic) NSString *lastLogSig;
@property (copy, nonatomic) NSString *roomClassChain;
@property (assign, nonatomic) NSInteger joinedInRoom;
@end

@implementation FudaiEngine

+ (instancetype)shared {
    static FudaiEngine *e;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ e = [[FudaiEngine alloc] init]; });
    return e;
}

#pragma mark - 生命周期

- (void)start {
    if (self.running) return;
    self.running = YES;
    self.stage = FuV2StageIdle;
    FudaiConfig *cfg = [FudaiConfig shared];
    [cfg reload];
    [cfg refreshDayIfNeeded];
    FuSetQuietLog(cfg.quietLog);
    [FudaiScan setDanmakuInferAllowed:cfg.danmakuInfer];
    [[FudaiProbe shared] runAsync];

    // 静默监控 3s 一拍;进直播间后由 reschedule 切到 0.5s / 0.24s
    [self reschedule:3.0];
    FuLog(@"V2 引擎启动(状态机版) · 当前:%@", FuV2StageName(self.stage));
    FuLog(@"开关:关注=%d 分享=%d 粉丝团=%d 花钻=%d(上限%ld) 钻石红包=%d 秒抢=%d 静默=%d",
          cfg.autoFollow, cfg.autoShare, cfg.autoJoinFansClub, cfg.allowDiamondSpend,
          (long)cfg.maxDiamondCost, cfg.diamondRedpackAuto, cfg.instantGrab, cfg.quietLog);
    [self fireStateChange];
}

- (NSString *)stageName { return FuV2StageName(self.stage); }

- (void)reschedule:(NSTimeInterval)interval {
    [self.heartbeat invalidate];
    self.heartbeat = nil;
    __weak typeof(self) weak = self;
    self.heartbeat = [NSTimer scheduledTimerWithTimeInterval:interval repeats:YES block:^(NSTimer *t) {
        [weak tick];
    }];
    [[NSRunLoop mainRunLoop] addTimer:self.heartbeat forMode:NSRunLoopCommonModes];
}

- (void)setStage:(FuV2Stage)stage {
    if (_stage == stage) return;
    _stage = stage;
    NSTimeInterval interval = 3.0;
    if (stage == FuV2StageRoomScan || stage == FuV2StageAnalyze) interval = 0.5;
    else if (stage == FuV2StageParticipate) {
        interval = [FudaiConfig shared].instantGrab ? 0.24 : 0.5;
    } else if (stage == FuV2StageDrawWait) {
        interval = 2.0;   // 已参与→静默等待开奖:2s 一拍即可,大幅减少视图扫描/JS 注入开销
    } else if (stage == FuV2StageSwipe) interval = 0.5;
    [self reschedule:interval];
    FuLog(@"状态 → %@", FuV2StageName(stage));
    [self fireStateChange];
}

- (void)fireStateChange { if (self.onStateChange) self.onStateChange(); }

- (void)notifyConfigChanged {
    FudaiConfig *cfg = [FudaiConfig shared];
    [cfg reload];
    FuSetQuietLog(cfg.quietLog);
    [FudaiScan setDanmakuInferAllowed:cfg.danmakuInfer];
    self.roomEnteredAt = [NSDate date];   // 改参数后不给旧计时坑到
    self.lastLogSig = nil;
    if (self.stage == FuV2StageParticipate) {
        [self reschedule:cfg.instantGrab ? 0.24 : 0.5];
    }
    [self fireStateChange];
}

- (void)probeNow { [[FudaiProbe shared] runAsync]; FuLog(@"手动触发类名探测"); }
- (void)resetToday { [[FudaiConfig shared] resetToday]; FuLog(@"今日统计已清零"); [self fireStateChange]; }

#pragma mark - 心跳

- (void)tick {
    if (self.ticking) return;
    self.ticking = YES;
    @autoreleasepool {
        [self tickInner];
    }
    self.ticking = NO;
}

- (void)tickInner {
    FudaiConfig *cfg = [FudaiConfig shared];
    [cfg refreshDayIfNeeded];
    self.tickCount += 1;
    if (self.tickCount % 8 == 0) [self fireStateChange];

    // 1/12:总开关关 或 非直播间 → 静默(不扫描、不注入、不点按)。
    // 12-03 用户要求:非直播间最小线程——静默期每 ~1s 才探测一次直播态,
    // 其余拍直接返回,不做任何视图遍历(looksLikeLiveRoom 全树 walk 开销大)。
    if (self.stage == FuV2StageIdle) {
        static NSDate *lastLiveProbe = nil;
        NSDate *probeNow = [NSDate date];
        if (lastLiveProbe && [probeNow timeIntervalSinceDate:lastLiveProbe] < 1.0) return;
        lastLiveProbe = probeNow;
    }
    BOOL live = cfg.master && [FudaiScan looksLikeLiveRoom];
    if (!live) {
        // 防抖:福袋 H5 面板全屏打开/房间转场瞬间,VC 链和视图关键词可能短暂落空,
        // 16:30 实测参与成功 2s 后被误判「非直播间」→ 离开房间 → 开奖等待作废,
        // 还把同一福袋当新房重新发口令。连续 3s(约6拍)仍非直播间才真离开。
        if (!self.notLiveSince) self.notLiveSince = [NSDate date];
        if ([[NSDate date] timeIntervalSinceDate:self.notLiveSince] < 3.0) return;
        if (self.stage != FuV2StageIdle) [self leaveRoom];
        self.notLiveSince = nil;
        return;
    }
    self.notLiveSince = nil;
    if (self.stage == FuV2StageIdle) [self enterRoom];

    // 误入搜索信息流守卫(10:19:56 日志实锤:切台偶发滑进搜索页
    // AWESearchViewController/test_search_transfer_feed,旧版当直播间白等 4s)。
    // 11:10:23 日志二次实锤(误报):搜索转发流承载的直播间,房间文本带
    // 「搜索|test_search_transfer_feed」、转场瞬间 VC 链短暂含 AWESearch,
    // 守卫点「返回」会把正在抢红包的直播间直接退掉。补闸门:可见文本有
    // 直播特征(退出直播/直播广场/本场点赞)或有强直播证据时,绝不点返回,
    // 交给正常直播间流程(这个"搜索页"其实是搜索转发进来的直播间)。
    {
        NSString *chain = [FudaiScan topViewControllerClassChain] ?: @"";
        if ([chain rangeOfString:@"AWESearch"].location != NSNotFound) {
            NSString *texts = [FudaiScan joinedTextsLimit:40] ?: @"";
            BOOL liveText = ([texts rangeOfString:@"退出直播"].location != NSNotFound ||
                             [texts rangeOfString:@"直播广场"].location != NSNotFound ||
                             [texts rangeOfString:@"本场点赞"].location != NSNotFound);
            if (!liveText && ![FudaiScan strongLiveEvidence]) {
                FuLog(@"误入搜索页,点返回并继续划走");
                [FudaiScan tapFirstMatching:@[@"返回"]];
                [self swipeAway:@"误入搜索页"];
                return;
            }
        }
    }

    // 仅检测模式:只观测不点按、不划走(面板开关与巡逻模式都认)
    if (cfg.detectOnly || cfg.patrolMode == FuPatrolModeDetectOnly) {
        NSDictionary *snap = [FudaiScan v2LotterySnapshot];
        BOOL hasBag = [snap[@"hasModel"] boolValue] || [FudaiScan hasVisibleViewMatching:FuV2BagKeys()];
        if (hasBag) {
            // 去重签名必须稳定:不含剩余秒数/条件对象内存地址,否则每 0.5s 刷一条。
            // 只用条件类型+口令摘要,一个福袋只报一次。
            NSMutableArray *kinds = [NSMutableArray array];
            if ([snap[@"code"] boolValue])     [kinds addObject:@"口令"];
            if ([snap[@"follow"] boolValue])   [kinds addObject:@"关注"];
            if ([snap[@"share"] boolValue])    [kinds addObject:@"分享"];
            if ([snap[@"fansClub"] boolValue]) [kinds addObject:@"粉丝团"];
            NSInteger dc = [snap[@"diamondCost"] integerValue];
            if (dc > 0) [kinds addObject:[NSString stringWithFormat:@"花钻%ld", (long)dc]];
            if (!kinds.count) [kinds addObject:@"未知条件"];
            NSString *code = snap[@"codeText"];
            NSString *sig = [NSString stringWithFormat:@"仅检测:发现福袋[%@]%@(不参与,要抢请把巡逻模式切到自动参与/全自动巡逻)",
                             [kinds componentsJoinedByString:@"+"],
                             code.length ? [NSString stringWithFormat:@" 口令:%@", code] : @""];
            [self logOnce:sig];
        } else {
            // 福袋消失:清签名,便于同房间下一个福袋再报一次
            self.lastLogSig = nil;
        }
        return;
    }

    // 钻石/人气红包:tick 级轮询,全阶段执行(除静默/划走)。
    // 08:45 日志实锤:旧版只挂在扫描阶段,而房间普遍 5s「数据未就绪」就被划走,
    // 红包整个房间周期一条动作都没有;提到 tick 级才能在等待数据/等开奖期间也抢。
    if (self.stage != FuV2StageIdle && self.stage != FuV2StageSwipe) {
        [self pollDiamondRedpack];
    }

    switch (self.stage) {
        case FuV2StageIdle:        break;
        case FuV2StageRoomScan:    [self stepRoomScan];   break;
        case FuV2StageAnalyze:     [self stepAnalyze];    break;
        case FuV2StageParticipate: [self stepParticipate];break;
        case FuV2StageDrawWait:    [self stepDrawWait];   break;
        case FuV2StageSwipe:       [self stepSwipe];      break;
    }
}

#pragma mark - 房间生命周期

- (void)enterRoom {
    self.roomClassChain = [FudaiScan topViewControllerClassChain];
    self.roomIdentity = [FudaiScan v2RoomIdentity];
    self.roomEnteredAt = [NSDate date];
    self.bagRound = 0;
    self.bagSeen = NO;
    self.bagGoneSince = nil;
    self.roundHandled = NO;
    self.roundJoined = NO;
    self.roundSigLid = nil;
    self.roundSigCond = nil;
    self.roundSigCode = nil;
    self.sentCode = nil;
    self.actionStep = 0;
    self.dataReadySince = nil;
    self.participateSince = nil;
    self.codeJoinTriggered = NO;
    self.commentPending = NO;
    self.panelDelayUntil = nil;
    self.clearedWakeDone = NO;
    [FudaiScan resetJoinClicked];        // 新房间清掉上一房的 H5 参与点击标记
    [FudaiScan resetFreeRedPacketAttempts];   // 新房间清免费红包直调计数
    [FudaiScan resetLotteryOpenAttempts]; // 清掉上一房的面板直调计数(防 toggle 死循环带进新房)
    self.joinedAt = nil;
    self.popupDismissed = NO;
    self.drawWaitUntil = nil;
    self.awaitingDraw = NO;
    self.drawReported = NO;
    self.wonThisRoom = NO;
    self.diamondHandledInRoom = NO;
    self.redpackTries = 0;
    self.redpackGrabbedAt = nil;
    self.redpackSkipUntil = nil;
    self.redpackConfirmTries = 0;
    self.redpackGrabCount = 0;
    self.redpackPendantWaitUntil = nil;
    self.redpackPendantTries = 0;
    self.redpackGiveUpLogged = NO;
    self.redpackFirstSeenAt = nil;
    self.redpackPopupWasShowing = NO;
    self.redpackGrabNoResp = 0;
    self.redpackPendantIndex = 0;
    self.redpackExhausted = NO;
    self.redpackRotateAt = nil;
    self.redpackModelDumpTries = 0;
    self.swipeRetry = 0;
    self.joinedInRoom = 0;
    self.lastLogSig = nil;
    FuLogKey(@"进入直播间,V2 开始检测(%@)", self.roomClassChain ?: @"?");
    self.stage = FuV2StageRoomScan;
}

- (void)leaveRoom {
    FuLogKey(@"离开直播间,V2 转入静默监控(本房参与 %ld 次)", (long)self.joinedInRoom);
    self.stage = FuV2StageIdle;
    self.roomIdentity = nil;
    self.roomClassChain = nil;
    self.bagSeen = NO;
    self.roundHandled = NO;
    self.drawWaitUntil = nil;
    self.awaitingDraw = NO;
    self.swipeRetry = 0;
}

#pragma mark - 划走 + 成功校验(需求 3/7/8)

- (void)swipeAway:(NSString *)reason {
    if (self.stage == FuV2StageSwipe) return;
    // 非直播间划走闸门(12-03 用户实测:普通视频流被自动下滑)。Fragment 残留会
    // 让 looksLikeLiveRoom 误报 live,但划走必须有强直播证据(VC 链/视图层特征,
    // 或可见文本的「退出直播/直播广场/本场点赞」),否则静默回 Idle,绝不滑动。
    if ([reason rangeOfString:@"下播"].location == NSNotFound) {
        NSString *texts = [FudaiScan joinedTextsLimit:40] ?: @"";
        BOOL textMarked = ([texts rangeOfString:@"退出直播"].location != NSNotFound ||
                           [texts rangeOfString:@"直播广场"].location != NSNotFound ||
                           [texts rangeOfString:@"本场点赞"].location != NSNotFound);
        if (!textMarked && ![FudaiScan strongLiveEvidence]) {
            [self logThrottled:@"非直播间,静默退出(不划走)" every:5.0];
            [self leaveRoom];
            return;
        }
    }
    // 红包避让:弹窗在屏/刚点过抢/挂件等待期内不划走(09:09 实测:抢到一半被
    // 「数据未就绪」划走,弹窗悬在半空)。下播房间不避让,立刻走。
    if ([reason rangeOfString:@"下播"].location == NSNotFound && [self redpackHoldSwipe]) {
        [self logThrottled:@"红包处理中,暂缓划走" every:3.0];
        return;
    }
    self.swipeReason = reason;
    self.swipeRetry = 0;
    self.swipeStartedAt = [NSDate date];
    NSDictionary *snap = [FudaiScan v2LotterySnapshot];
    self.swipeBagRemain = [snap[@"hasModel"] boolValue] ? [snap[@"remain"] integerValue] : -1;
    FuLogKey(@"划走下一间:%@", reason);
    self.stage = FuV2StageSwipe;
    // 15:02 实测:参与阶段对福袋面板做了一串开/关 toggle,划走时面板若还开着,
    // 全屏浮层会盖住下一间——看起来像"清屏"(点一下屏幕才恢复,其实是在关浮层)。
    // 划走前补关一次面板,关了就等 1s 让关闭动画走完再切台。
    if ([FudaiScan closeLotteryPanelIfOpen]) {
        __weak typeof(self) weak = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ [weak doSwipe]; });
        return;
    }
    [self doSwipe];
}

- (void)doSwipe {
    BOOL ok = [FudaiScan switchToNextRoom];
    if (!ok) {
        FuLog(@"切台调用失败(%@),第 %ld 次重试", self.swipeReason, (long)(self.swipeRetry + 1));
    }
    // 指纹基线用进房时的;每次重试重新取当前,防止「已经切了一页但没识别」
    if (!self.roomIdentity.length) self.roomIdentity = [FudaiScan v2RoomIdentity];
}

- (void)stepSwipe {
    NSString *now = [FudaiScan v2RoomIdentity];
    BOOL textChanged = now.length && self.roomIdentity.length && ![now isEqualToString:self.roomIdentity];
    NSDictionary *snap = [FudaiScan v2LotterySnapshot];
    BOOL bagGone = ![snap[@"hasModel"] boolValue];
    NSInteger newRemain = bagGone ? -1 : [snap[@"remain"] integerValue];
    BOOL bagChanged = bagGone || (self.swipeBagRemain >= 0 && newRemain > self.swipeBagRemain + 5);

    // 14:12 实测回归:清屏房福袋剩余一直递减(522→499),文本指纹(主播名+页号 p0→p20)
    // 明明每次都在变,却被 bagChanged 判据挡住「假切台」,连续滑 20 屏卡死。
    // v2RoomIdentity 现在含页号(round(offset/屏高)),真换房必然跨页、文本必变,
    // 亚像素抖动不会误判——textChanged 本身已足够可靠,不再用福袋剩余二次否决。
    // 福袋剩余递减只作为日志信息,不再阻断换房。
    if (textChanged) {
        [[FudaiConfig shared] bumpRoom];
        FuLogKey(@"切台成功(房间已变):%@ → %@ · 福袋%@", self.roomIdentity, now,
                 bagGone ? @"已消失" : [NSString stringWithFormat:@"剩余 %lds(不阻塞换房)",
                                        (long)newRemain]);
        [self enterRoom];
        return;
    }
    if (!textChanged && bagChanged) {
        // 文本没变但福袋变了:可能是同一直播间的福袋切换,也算有效变化,进分析态
        FuLog(@"房间文本未变但福袋已变(剩余 %lds),重新检测", (long)newRemain);
        [self enterRoom];
        return;
    }
    // 等一帧让滚动动画落地
    NSTimeInterval elapsed = [[NSDate date] timeIntervalSinceDate:self.swipeStartedAt];
    if (elapsed < 0.6) return;
    self.swipeRetry += 1;
    NSInteger maxRetry = [FudaiConfig shared].switchVerifyMax;
    if (self.swipeRetry > maxRetry) {
        FuLogKey(@"切台失败:重试 %ld 次房间指纹未变(%@),暂停本房动作", (long)maxRetry, self.swipeReason);
        // 不再狂点:回到扫描态但本轮不参与,等用户手动划或新福袋出现
        self.roundHandled = YES;
        self.stage = FuV2StageRoomScan;
        return;
    }
    FuLog(@"切台校验未通过(第 %ld 次),重划", (long)self.swipeRetry);
    self.swipeStartedAt = [NSDate date];
    [self doSwipe];
}

#pragma mark - 房间扫描(需求 3/10/11)

// 钻石/人气红包轮换抢(tick 级,每拍执行)。
// 两类红包(12-03 截图实锤):
//   免费红包「【xx】的红包」大「抢」按钮 → 无条件直抢;
//   人气红包「的人气红包」按钮下方「需N钻」+ 底部「送人气票 可抢红包」→ 花钻开关控制。
// 多红包轮换:挂件会轮换多个红包,抢完一个 4s 后若挂件还在就再开下一个,上限 12 次/房。
// IDA 实锤:HTSLiveRedpackActivityInfo 是 0 方法运行时模型,无原生领取 API,
// 只能 UI 通道:挂件开弹窗 → 弹窗内精确点「抢」。
- (void)pollDiamondRedpack {
    FudaiConfig *cfg = [FudaiConfig shared];
    if (!cfg.diamondRedpackAuto) return;
    if (self.redpackTries >= 12) return;
    // 红包原生链路运行时 hook(HTS framework 晚于 %ctor 加载,每拍 ensure 直到成功)
    [FudaiScan ensureRedEnvelopeRuntimeHooks];
    // 自学习观察到位时报一次(手动抢拿到 reqType 后,原生直抢随即可用)
    static BOOL sObservedLogged = NO;
    if (!sObservedLogged) {
        NSString *obs = [FudaiScan redEnvObservedSummary];
        if (obs) {
            sObservedLogged = YES;
            FuLog(@"原生直抢就绪(%@)", obs);
        }
    }

    NSDictionary *snap = [FudaiScan v2DiamondRedpackSnapshot];
    NSDate *now = [NSDate date];
    if ([snap[@"hasItem"] boolValue] && !self.redpackFirstSeenAt) {
        self.redpackFirstSeenAt = now;   // 划走避让 15s 预算起点
    }
    // 红包模型 dump(每房 ≤4 拍,拿到即停):Store.currentShowingSmallRedEnvelope
    // 直读 boxId 等字段——确认字段后即可绕 UI 直调领取 API(原生直抢)。
    if ([snap[@"hasItem"] boolValue] && self.redpackModelDumpTries < 4) {
        self.redpackModelDumpTries++;
        NSString *dump = [FudaiScan v2RedEnvelopeModelDump];
        if (dump) FuLog(@"红包模型dump:\n%@", dump);
        else if (self.redpackModelDumpTries == 1) {
            // 16:40 实测:首房 componentMount 早于 hook 挂载 → Store 未登记,dump 查空。
            // 打印登记数定位;hook 就位后进下一个房间即会正常登记。
            FuLog(@"红包模型dump:空(Store 登记数=%ld,componentMount 可能早于 hook)",
                  (long)[FudaiScan registeredRedEnvelopeStores].count);
        }
    }

    // 弹窗在屏:文本探测为准,标题是图片时用精确「抢」视图兜底
    BOOL popupText = [snap[@"popupShowing"] boolValue];
    BOOL popupView = popupText ? NO : [FudaiScan diamondGrabExactViewPresent];
    BOOL popupVisible = popupText || popupView;
    // 抢完总结(11:12 实测 3 个红包点了 5 次「抢」,没有收尾反馈无从判断战果):
    // 弹窗从在屏到消失且近期点过「抢」→ 报一次本房点抢次数。
    if (self.redpackPopupWasShowing && !popupVisible && self.redpackGrabCount > 0 &&
        self.redpackGrabbedAt && [now timeIntervalSinceDate:self.redpackGrabbedAt] < 6.0) {
        // 16:40 实测:点「抢」1s 后弹窗自动收起但无任何领取 hook 命中——带 Store
        // 状态收尾,用模型 boxStatus 变化判断是真抢中还是空放
        NSString *d = [FudaiScan v2RedEnvelopeModelDump];
        FuLogKey(@"红包弹窗已收起(本房点「抢」%ld 次,store=%ld)%@",
                 (long)self.redpackGrabCount,
                 (long)[FudaiScan registeredRedEnvelopeStores].count,
                 d ? [NSString stringWithFormat:@"\n%@", d] : @"");
    }
    if (popupVisible && !self.redpackPopupWasShowing) {
        self.redpackGrabNoResp = 0;   // 新弹窗出现,重置无响应计数
    }
    self.redpackPopupWasShowing = popupVisible;
    if (popupVisible) {
        NSDictionary *pop = [FudaiScan v2DiamondPopupSnapshot];
        // 条件判定已改为弹窗卡片区域锚定(20:04 实测整屏文本被弹幕「送人气票」
        // 污染,把免费弹窗当条件红包关掉)。卡片判定可信,不再要求 popupText 门。
        BOOL conditional = [pop[@"conditional"] boolValue];
        NSInteger need = [pop[@"needCost"] integerValue];
        if (conditional && !(cfg.allowDiamondSpend && need <= cfg.maxDiamondCost)) {
            // 条件红包未放行:关弹窗,轮换下一个挂件(16:23 实测一房 3 个红包,
            // 旧逻辑只认定第一个是条件红包就整房放弃,2/3 号免费红包永远轮不到)。
            [FudaiScan closeDiamondGrabPopup];
            // 2.5s 防抖:弹窗在屏期间每拍都会进这里,不能每拍 index++
            if (!self.redpackRotateAt ||
                [now timeIntervalSinceDate:self.redpackRotateAt] >= 2.5) {
                self.redpackRotateAt = now;
                NSInteger total = [FudaiScan v2RedEnvelopePendantCount];
                self.redpackPendantIndex++;
                if (total > 0 && self.redpackPendantIndex >= total) {
                    if (!self.redpackExhausted) {
                        self.redpackExhausted = YES;
                        FuLogKey(@"本房 %ld 个红包全为条件红包(需 %ld 钻),轮换完毕,不再暂缓划走",
                                 (long)total, (long)need);
                    }
                    self.redpackSkipUntil = now;   // 8s 内不再开挂件
                }
                self.redpackPendantWaitUntil = nil;   // 清等待窗,轮换的下一个挂件可尽快开
                self.redpackTries++;
            }
            return;
        }
        // 抢完结果判定:结果页关键词一旦出现就停手关窗(11:12 实测 3 个红包点了 5 次,
        // 已抢完的卡片继续点是无用功)。关键词选强特征,防弹幕「手气不错」误触发。
        if (popupText) {
            NSString *t = pop[@"text"] ?: @"";
            for (NSString *k in @[@"已抢到", @"已领取", @"已抢完", @"已抢光", @"抢到了"]) {
                if ([t rangeOfString:k].location != NSNotFound) {
                    [self logThrottled:[NSString stringWithFormat:@"红包结果页(%@),停手关窗", k] every:8.0];
                    [FudaiScan closeDiamondGrabPopup];
                    self.redpackGrabbedAt = now;   // 维持 4s 收尾窗口,期间只关窗不重开
                    self.redpackPendantIndex++;    // 这个已抢完,下轮换下一个挂件
                    return;
                }
            }
        }
        // 刚点过「抢」2s 内:条件红包可能弹确认框,补点确认(≤3 次)
        if (conditional && self.redpackGrabbedAt &&
            [now timeIntervalSinceDate:self.redpackGrabbedAt] < 2.0 &&
            self.redpackConfirmTries < 3) {
            if ([FudaiScan tapDiamondGrabConfirm]) self.redpackConfirmTries++;
            return;
        }
        // 点过「抢」2.5s 内不重复点(09:32 实测 1s 内连点两次);等结果页/轮换
        if (self.redpackGrabbedAt &&
            [now timeIntervalSinceDate:self.redpackGrabbedAt] < 2.5) return;
        // 19:49 实测熔断:点「抢」派发了但弹窗始终无反应(假弹窗=屏上恒在的
        // 91×91「抢」Lynx 视图,让引擎一直以为弹窗开着、从不走开挂件分支——
        // 这就是「红包为什么不像福袋那样点开」的根因)。连续 4 次无响应 →
        // 关窗并放行到挂件开启路径。
        if (self.redpackGrabNoResp >= 4) {
            FuLog(@"点「抢」%ld 次弹窗无响应,疑似假弹窗/空弹窗,关闭转挂件路径",
                  (long)self.redpackGrabNoResp);
            [FudaiScan closeDiamondGrabPopup];
            self.redpackGrabNoResp = 0;
            self.redpackGrabbedAt = now;          // 2.5s 冷却,防下拍立刻重开
            self.redpackPendantWaitUntil = nil;   // 清等待窗,允许开挂件
            self.redpackTries++;
            return;
        }
        // 原生直抢优先(自学习:手动抢一次拿到 reqType 后启用;boxId 直读
        // Store.currentShowingSmallRedEnvelope / 挂件 _redEnvelope 模型)。
        // 失败或不可用时回落 UI 通道点「抢」。
        NSString *boxId = [FudaiScan v2CurrentRedEnvelopeBoxId];
        if (boxId && [FudaiScan v2NativeGrabRedpack:boxId]) {
            self.redpackGrabbedAt = now;
            self.redpackGrabCount++;
            self.redpackTries++;
            [cfg bumpRedpack];
            FuLog(@"红包原生直抢已发起(boxId=%@)", boxId);
            return;
        }
        if ([FudaiScan tapDiamondGrabButton]) {
            self.redpackGrabbedAt = now;
            self.redpackGrabCount++;
            self.redpackGrabNoResp++;   // 弹窗仍在屏才会走到这里,派发一次计一次
            self.redpackTries++;
            [cfg bumpRedpack];   // 每次真实点「抢」计一次(多红包轮换各计各的)
            // 10:44 诊断:连点 3 次弹窗仍在 → 打弹窗文本快照,定位是「抢」没命中
            // 热区还是已抢到但结果页文本探测不到
            if (self.redpackGrabCount % 3 == 0) {
                FuLog(@"红包点「抢」%ld 次弹窗仍在,文本快照:%@",
                      (long)self.redpackGrabCount, pop[@"text"] ?: @"(空)");
            }
        }
        return;
    }

    // 挂件刚点过:给 Lynx 弹窗 5s 渲染时间,期间绝不重按挂件——09:09 实测:
    // 1.2s 连点 5 次,弹窗(渲染慢)每次都被下一次点按 toggle 掉,始终起不来。
    // 11:12 实测弹窗渲染最慢 6s(点挂件 6s 后「抢」才出现),3.5s 窗口不够,
    // 第二次点按正好把正在起的弹窗 toggle 掉 → 放宽到 5s。
    // 期间直接试精确「抢」(弹窗其实已开但标题是图片、文本探测不到的场景)。
    if (self.redpackPendantWaitUntil &&
        [now timeIntervalSinceDate:self.redpackPendantWaitUntil] < 5.0) {
        if ([FudaiScan tapDiamondGrabButton]) {
            self.redpackGrabbedAt = now;
            self.redpackTries++;
            [cfg bumpRedpack];
        }
        return;
    }

    // 弹窗不在屏:刚抢完等结果动画/轮换(4s),2s 后顺手关结果弹窗防挡屏;
    // 条件红包跳过期(8s)内不重开
    if (self.redpackGrabbedAt && [now timeIntervalSinceDate:self.redpackGrabbedAt] < 4.0) {
        if ([now timeIntervalSinceDate:self.redpackGrabbedAt] > 2.0) {
            [FudaiScan closeDiamondGrabPopup];
        }
        return;
    }
    if (self.redpackSkipUntil && [now timeIntervalSinceDate:self.redpackSkipUntil] < 8.0) return;
    if (![snap[@"hasItem"] boolValue]) return;
    if (self.redpackPendantTries >= 6) {
        // 09:32 实测:部分房间点多次挂件弹窗都起不来(可能已领完/Lynx 事件丢失)。
        // 首次放弃时打一行诊断(挂件类链+位置),供下一轮分析;之后静默。
        // 上限 3→6:多红包轮换需要更多开挂件预算(16:23 实测一房 3 个红包)。
        if (!self.redpackGiveUpLogged) {
            self.redpackGiveUpLogged = YES;
            UIView *p = [FudaiScan diamondPendantView];
            if (p) {
                CGRect f = [p convertRect:p.bounds toView:nil];
                NSMutableString *chain = [NSMutableString stringWithFormat:@"%@", p.class];
                for (NSInteger i = 0; i < 3 && p.superview; i++) {
                    p = p.superview;
                    [chain appendFormat:@" < %@", p.class];
                }
                FuLog(@"红包弹窗 6 次未出现,本房放弃(挂件 %@ @ %@)",
                      chain, NSStringFromCGRect(f));
            } else {
                FuLog(@"红包弹窗 6 次未出现,本房放弃(挂件已消失,可能已领完)");
            }
        }
        return;
    }
    NSInteger cost = [snap[@"cost"] integerValue];
    if (self.redpackTries == 0 && cost > 0) {
        FuLogKey(@"发现红包(奖池 %ld 钻,免费直抢)", (long)cost);
    }
    BOOL opened = NO;
    if ([FudaiScan v2RedEnvelopePendantCount] > 0) {
        // 多红包轮换:按索引点指定挂件
        opened = [FudaiScan v2OpenRedpackPendant:self.redpackPendantIndex];
        if (!opened && self.redpackPendantIndex > 0) {
            self.redpackPendantIndex = 0;   // 索引失效(挂件消失/被划走),下拍从 0 号重来
            return;                          // 不在同拍双开,防节流叠加 toggle
        }
    } else {
        opened = [FudaiScan v2OpenDiamondRedpack];   // 枚举落空走旧全链兜底
    }
    if (opened) {
        self.redpackPendantTries++;
        self.redpackTries++;
        self.redpackPendantWaitUntil = now;
    }
}

// 划走避让:红包弹窗在屏/刚点过抢/挂件等待期内不划走,预算 30s(自本房红包
// 首次发现起),超时放行防卡死在没红包的房间。
// 21:03 实测反馈:能抢的红包被划走——15s 预算不够(点抢+弹窗轮换+结果确认链
// 全程无反馈),且挂件仍在屏时不应放行。改:挂件存在即避让,预算 30s。
- (BOOL)redpackHoldSwipe {
    if (![FudaiConfig shared].diamondRedpackAuto) return NO;
    if (self.redpackExhausted && ![FudaiScan diamondGrabPanelShowing]) return NO;
    // 全部挂件都是条件红包时放行划走;但之后新弹窗再出现(红包刷新)恢复避让
    NSDate *now = [NSDate date];
    if (self.redpackFirstSeenAt &&
        [now timeIntervalSinceDate:self.redpackFirstSeenAt] > 30.0) return NO;
    if ([FudaiScan diamondGrabPanelShowing]) return YES;
    if ([FudaiScan diamondGrabExactViewPresent]) return YES;
    // 挂件仍在屏(红包还没处理完/轮换未结束)持续避让
    if ([FudaiScan v2RedEnvelopePendantCount] > 0) return YES;
    if (self.redpackGrabbedAt && [now timeIntervalSinceDate:self.redpackGrabbedAt] < 4.0) return YES;
    if (self.redpackPendantWaitUntil &&
        [now timeIntervalSinceDate:self.redpackPendantWaitUntil] < 5.0) return YES;
    return NO;
}

- (void)stepRoomScan {
    // 8:开奖弹窗每拍尝试关(H5 内部 3s 节流)
    [FudaiScan dismissLotteryResultPopupViaJS];

    FudaiConfig *cfg = [FudaiConfig shared];

    // 10b:免费红包(粉丝团/口令红包挂件)。IDA 实锤 LeftFansRedpacketElement.openRedpacket
    // 直调即完成领取(回调自动刷已领取状态),无需点任何弹窗。挂件不领口令、不花钻石,
    // 只要 redPacketAuto 开着就抢。
    if (cfg.redPacketAuto) {
        NSDictionary *frp = [FudaiScan v2FreeRedPacketSnapshot];
        if ([frp[@"hasElement"] boolValue] && ![frp[@"opened"] boolValue]) {
            if ([FudaiScan v2GrabFreeRedPacket]) {
                FuLogKey(@"发现免费红包(挂件「%@」),直调 openRedpacket 领取",
                         frp[@"buttonText"] ?: @"?");
                [cfg bumpRedpack];
            } else {
                [self logOnce:@"免费红包直调冷却中或达本房上限"];
            }
        }
    }

    // bug1 清屏画面优先检测:抖音清屏后所有 UI(含福袋浮标/评论入口)隐藏,
    // 但 Fragment 可能已登记(hasModel=YES)。必须在福袋判定之前先识别清屏,
    // 否则会带着「有福袋但数据没渲染」直接进 Analyze/划走,用户看到的就是
    // 「一直滑屏,根本没检测福袋」。
    NSTimeInterval stayed = [[NSDate date] timeIntervalSinceDate:self.roomEnteredAt];
    NSTimeInterval grace = cfg.bagDetectDelaySec + cfg.bagWaitSec;
    NSString *joinedText = [FudaiScan joinedTextsLimit:12] ?: @"";
    BOOL looksCleared = joinedText.length == 0;
    // 清屏唤醒:文本为空且进房过了初始等待,点画面中上部唤出 UI。
    // 不要求「未发现福袋」——清屏时 Fragment 已登记也要先唤醒,让浮标/数据渲染。
    // 14:52 实测唤醒可能无效(触摸发给了窗口容器,手势收不到),改为反复尝试:
    // wakeClearedLiveUI 内部有 6s 节流,文本一直为空就每 6s 再点一次,直到恢复或宽限到期划走。
    // 只有「首次」唤醒才重置进房计时,防止一直唤醒导致清屏房永不划走。
    if (looksCleared && stayed >= cfg.bagDetectDelaySec) {
        if ([FudaiScan wakeClearedLiveUI]) {
            if (!self.clearedWakeDone) {
                self.clearedWakeDone = YES;
                self.roomEnteredAt = [NSDate date];   // 给唤醒后的 UI 渲染留完整宽限
                FuLog(@"清屏画面:尝试唤醒后重新计时检测");
            }
            return;
        }
    }

    // 3:福袋检测(数据模型优先,UI 文本兜底)
    NSDictionary *snap = [FudaiScan v2LotterySnapshot];
    BOOL hasBag = [snap[@"hasModel"] boolValue] ||
                  [snap[@"remain"] integerValue] >= 0 ||
                  [FudaiScan hasVisibleViewMatching:FuV2BagKeys()];
    if (hasBag) {
        self.bagGoneSince = nil;
        self.bagSeen = YES;
        if (!self.roundHandled || ![self roundIsSameBag:snap]) {
            self.bagRound += 1;
            self.roundHandled = NO;
            self.roundJoined = NO;
            [self storeRoundIdentity:snap];
            self.actionStep = 0;
            self.sentCode = nil;
            self.dataReadySince = nil;
            self.participateSince = nil;
            self.codeJoinTriggered = NO;
            self.commentPending = NO;
            self.panelDelayUntil = nil;
            self.joinedAt = nil;
            self.drawWaitUntil = nil;
            self.awaitingDraw = NO;
            self.drawReported = NO;
            [FudaiScan resetLotteryOpenAttempts];   // 新一轮清面板直调计数
            FuLogKey(@"发现福袋(第 %ld 轮)", (long)self.bagRound);
        }
        self.stage = FuV2StageAnalyze;
        return;
    }

    // 本轮福袋消失 → 若参与过则进开奖等待;否则判定无福袋直接划走
    if (self.bagSeen) {
        if (!self.bagGoneSince) self.bagGoneSince = [NSDate date];
        NSTimeInterval gone = [[NSDate date] timeIntervalSinceDate:self.bagGoneSince];
        if (gone < 10.0) return;    // 面板切换期的短暂消失不算结束
        self.bagSeen = NO;
        if (self.roundJoined) {
            [self beginDrawWait];
            return;
        }
        [self swipeAway:@"本房福袋已结束且未参与"];
        return;
    }

    // 无福袋且非清屏(或已唤醒过):宽限到期就划走
    if (stayed >= grace) {
        [self swipeAway:[NSString stringWithFormat:@"进房等 %lds+宽限 %lds 内未发现福袋",
                         (long)cfg.bagDetectDelaySec, (long)cfg.bagWaitSec]];
    }
}

#pragma mark - 条件解析(需求 4/6/7)

- (void)stepAnalyze {
    NSDictionary *snap = [FudaiScan v2LotterySnapshot];
    if (![snap[@"hasModel"] boolValue] && ![FudaiScan hasVisibleViewMatching:FuV2BagKeys()]) {
        self.stage = FuV2StageRoomScan;
        return;
    }
    FudaiConfig *cfg = [FudaiConfig shared];

    // 数据就绪闸门(本次实测根因):Fragment 已登记但 store 还在异步加载,
    // 快照会是 剩余=-1/口令=0/条件全空。旧逻辑把它误判成「无条件福袋」直接进参与,
    // 于是一路盲点参与按钮;几秒后数据才到(日志里 11:20:47 才读出「单四质量局」口令),
    // 但引擎已不会回头发口令。这里等数据填齐再判,超时仍未就绪则划走,绝不盲点。
    // 13:10:55 实测二轮根因:剩余=-1(房里根本没有进行中的福袋)时,可见文本里
    // 「弹幕」标签与相邻评论会被「弹幕xxx」正则误提为口令(如「压压惊」),
    // codeText 非空把旧闸门骗过 → 真实发出观众随口说的评论 + 打开「发起福袋」
    // 创建面板。规则收紧:codeText/code 不再参与就绪判定(它可能是公屏噪音),
    // 剩余秒没填齐且模型条件也为空 → 一律视为未就绪。真实福袋的剩余秒实测
    // 秒级填齐(181/399/170),填不齐说明没有可参与的福袋,等到超时划走。
    BOOL noData = [snap[@"remain"] integerValue] < 0 &&
                  ![snap[@"conditionText"] length] &&
                  ![snap[@"follow"] boolValue] &&
                  ![snap[@"share"] boolValue] && ![snap[@"fansClub"] boolValue] &&
                  ![snap[@"unknown"] boolValue];
    if (noData) {   // hasModel 与「仅浮标可见」两种进 Analyze 的路径都要等数据
        if (!self.dataReadySince) self.dataReadySince = [NSDate date];
        NSTimeInterval waited = [[NSDate date] timeIntervalSinceDate:self.dataReadySince];
        NSTimeInterval maxWait = MAX(cfg.bagDetectDelaySec, 5);
        if (waited < maxWait) {
            [self logOnce:@"福袋数据未就绪(剩余/条件未填齐),等待渲染…"];
            return;
        }
        // 超时仍未就绪:若疑似清屏(文本为空、浮标未上屏),先点一次画面唤醒 UI,
        // 给一轮完整等待;否则才划走。覆盖「Fragment 已登记但被清屏挡住数据渲染」的场景。
        if (!self.clearedWakeDone) {
            NSString *joinedText = [FudaiScan joinedTextsLimit:12] ?: @"";
            if (joinedText.length == 0 && [FudaiScan wakeClearedLiveUI]) {
                self.clearedWakeDone = YES;
                self.dataReadySince = [NSDate date];
                FuLog(@"清屏画面:数据未就绪,唤醒 UI 后再等一轮");
                return;
            }
        }
        [self logThrottled:@"福袋数据等待超时仍未就绪,跳过本房" every:2.0];
        [self swipeAway:@"福袋数据长时间未就绪"];
        return;
    }
    self.dataReadySince = nil;

    // 条件解析未完成的等待(17:05 实测):剩余已读出但 conditionsArray 还没解析完
    // (未知=1 且口令=0 的半就绪态),直接判条件会被「500s 过滤/未知条件」提前划走,
    // 用户看到的就是「没等福袋反应过来就切走了」。给足 进房等数据 参数的窗口。
    if ([snap[@"hasModel"] boolValue] &&
        [snap[@"unknown"] boolValue] && ![snap[@"code"] boolValue]) {
        if (!self.dataReadySince) self.dataReadySince = [NSDate date];
        NSTimeInterval waited = [[NSDate date] timeIntervalSinceDate:self.dataReadySince];
        if (waited < MAX(cfg.bagDetectDelaySec, 5)) {
            [self logOnce:@"福袋条件解析中(存在未知条件),等待数据…"];
            return;
        }
        // 超时仍未解析完:按现有快照继续判(保底,不无限等)
    }
    self.dataReadySince = nil;

    // 条件行节流(10:18 日志实锤:划走被红包暂缓时解析条件每拍重跑,该行每秒刷屏)。
    // 签名不含剩余秒数(它每秒必变);条件组合没变时 10s 才重打一条。
    {
        NSString *condSig = [NSString stringWithFormat:@"%@|%@|%@|%@|%@|%@|%@",
                             snap[@"code"], snap[@"follow"], snap[@"share"],
                             snap[@"fansClub"], snap[@"fansLevel"],
                             snap[@"diamondCost"], snap[@"unknown"]];
        static NSString *lastCondSig = nil;
        static NSDate *lastCondLogAt = nil;
        NSDate *nowC = [NSDate date];
        BOOL changed = ![condSig isEqualToString:lastCondSig ?: @""];
        if (changed || !lastCondLogAt ||
            [nowC timeIntervalSinceDate:lastCondLogAt] >= 10.0) {
            FuLog(@"第 %ld 轮条件:剩余=%@ 口令=%@ 关注=%@ 分享=%@ 粉丝团=%@(等级%@ 需钻%@) 未知=%@",
                  (long)self.bagRound, snap[@"remain"], snap[@"code"], snap[@"follow"],
                  snap[@"share"], snap[@"fansClub"], snap[@"fansLevel"],
                  snap[@"diamondCost"], snap[@"unknown"]);
            lastCondSig = condSig;
            lastCondLogAt = nowC;
        }
    }

    // 4:时间参数过滤
    NSInteger remain = [snap[@"remain"] integerValue];
    if (cfg.maxDrawWaitSec > 0 && remain > cfg.maxDrawWaitSec) {
        [self swipeAway:[NSString stringWithFormat:@"剩余 %lds 超过只抢 %lds 设置",
                         (long)remain, (long)cfg.maxDrawWaitSec]];
        return;
    }
    if ([snap[@"drawn"] boolValue]) {
        FuLog(@"福袋已开奖(realDrawTime),等待下一轮");
        self.roundHandled = YES;
        [self beginDrawWait];
        return;
    }
    if ([snap[@"ordered"] integerValue] == 1) {
        FuLog(@"数据模型显示已参与(userHasOrdered=1),不重复点");
        self.roundHandled = YES;
        self.roundJoined = YES;
        [self beginDrawWait];
        return;
    }
    // 16:30 实测:误判换房(误离开又进房)后,同一福袋 ordered 尚未刷成 1,
    // 又发了一遍口令(评论重复刷屏)。记住最近参与的签名,3 分钟内命中同一福袋
    // → 不再发口令,直接等开奖。签名跨房间保留(enterRoom 不清)。
    {
        if (self.lastJoinAt &&
            [[NSDate date] timeIntervalSinceDate:self.lastJoinAt] < 180.0 &&
            [self snapshotSameAs:snap lid:self.lastJoinLid cond:self.lastJoinCond code:self.lastJoinCode]) {
            FuLog(@"本福袋近期已参与过(签名命中,防口令重复),直接等开奖");
            self.roundHandled = YES;
            self.roundJoined = YES;
            [self beginDrawWait];
            return;
        }
    }

    // 6/7:逐条件按开关判定,任一不满足立刻划走
    if ([snap[@"unknown"] boolValue]) {
        [self swipeAway:@"存在无法识别的福袋条件"]; return;
    }
    if ([snap[@"follow"] boolValue] && !cfg.autoFollow) {
        [self swipeAway:@"需关注但「关注自动点」未开"]; return;
    }
    if ([snap[@"share"] boolValue] && !cfg.autoShare) {
        [self swipeAway:@"需分享但「分享自动」未开"]; return;
    }
    if ([snap[@"fansClub"] boolValue]) {
        NSInteger cost = [snap[@"diamondCost"] integerValue];
        if (!cfg.autoJoinFansClub) { [self swipeAway:@"需粉丝团但「粉丝团自动加」未开"]; return; }
        if (cost > 0 && (!cfg.allowDiamondSpend || cost > cfg.maxDiamondCost)) {
            [self swipeAway:[NSString stringWithFormat:@"粉丝团需 %ld 钻,开关/上限不允许", (long)cost]];
            return;
        }
    }
    if (![snap[@"code"] boolValue] && !cfg.codeCommentAuto) {
        [self swipeAway:@"非口令福袋且口令评论未开"]; return;
    }

    FuLog(@"条件全部满足,开始参与(第 %ld 轮)", (long)self.bagRound);
    self.actionStep = 0;
    self.lastActionAt = nil;
    self.participateSince = nil;
    [FudaiScan resetLotteryOpenAttempts];   // 参与开始,面板直调计数从头计
    self.stage = FuV2StageParticipate;
}

#pragma mark - 参与(需求 5/6/11)

- (void)stepParticipate {
    FudaiConfig *cfg = [FudaiConfig shared];
    NSDictionary *snap = [FudaiScan v2LotterySnapshot];
    if (![snap[@"hasModel"] boolValue] && ![FudaiScan hasVisibleViewMatching:FuV2BagKeys()]) {
        self.stage = FuV2StageRoomScan;
        return;
    }
    if (self.actionStep == 0) {
        // 关注 → 分享 → 粉丝团,各自开关受控,失败不阻断(下一步继续)
        if ([snap[@"follow"] boolValue] && cfg.autoFollow) {
            if ([FudaiScan v2FollowAnchor]) FuLogKey(@"已自动点关注");
            else FuLog(@"关注按钮未命中,继续后续步骤");
        }
        self.actionStep = 1;
        return;
    }
    if (self.actionStep == 1) {
        if ([snap[@"share"] boolValue] && cfg.autoShare) {
            if ([FudaiScan v2ShareRoom]) FuLogKey(@"已打开分享面板(需确认分享目标)");
            else FuLog(@"分享入口未命中,继续后续步骤");
        }
        self.actionStep = 2;
        return;
    }
    if (self.actionStep == 2) {
        if ([snap[@"fansClub"] boolValue] && cfg.autoJoinFansClub) {
            if ([FudaiScan v2JoinFansClub]) FuLogKey(@"已点加入粉丝团");
            else FuLog(@"粉丝团入口未命中,继续后续步骤");
        }
        self.actionStep = 3;
        return;
    }
    if (self.actionStep == 3) {
        // 15:02 实测根因:评论链路(点入口→输入→发送→验证→收起)是异步的,回调没来时
        // 下一拍 tick 重入,因 sentCode 已设置 fall-through 到 step4,趁输入面板还开着
        // 就直调 lotteryItemClick 开福袋面板(日志:1/6 直调早于「评论已真实发送」),
        // 随后收起输入面板的「取消」/后续 toggle 互相打架,参与按钮永远点不中。
        // commentPending 门禁:回调没来,一步都不往下走。
        if (self.commentPending) return;
        // 口令必须点在"参与"之前(面板打开后口令文案会消失)
        if ([snap[@"code"] boolValue] && cfg.codeCommentAuto) {
            NSString *code = snap[@"codeText"];
            if (code.length && ![code isEqualToString:self.sentCode]) {
                self.sentCode = code;
                self.commentPending = YES;
                FuLogKey(@"发送口令:%@", code);
                __weak typeof(self) weak = self;
                [FudaiScan injectComment:code completion:^(BOOL ok) {
                    weak.commentPending = NO;
                    if (ok) {
                        // 评论发送成功:step4 每拍先查 userHasOrdered(口令评论发出即参与,
                        // 数据模型异步刷成 1),确认前面板打开动作由 panelDelayUntil 延迟 1.5s,
                        // 等输入面板收起完再开福袋面板,避免两个面板互相误关。
                        weak.codeJoinTriggered = YES;
                        weak.actionStep = 4;
                        weak.participateSince = [NSDate date];
                        weak.panelDelayUntil = [[NSDate date] dateByAddingTimeInterval:1.5];
                    } else {
                        FuLog(@"评论发送未确认(可能输入框未就绪),下拍重试参与");
                    }
                    [weak fireStateChange];
                }];
                return;   // 等口令回调再走参与,避免口令没发出去就盲点
            }
        }
        self.actionStep = 4;
        return;
    }
    if (self.actionStep == 4) {
        // 数据模型确认短路:口令评论发出/面板点中参与后 userHasOrdered 异步刷成 1,
        // 一旦读到 1 就是「已参与」,立即进开奖等待,不再 toggle 面板空转
        // (15:02 实测:6 次 toggle 全打空,而 ordered 早已=1 却没人看)。
        if ([snap[@"ordered"] integerValue] == 1) {
            FuLogKey(@"参与福袋(第 %ld 轮)已确认(userHasOrdered=1)%@", (long)self.bagRound,
                     self.codeJoinTriggered ? @"(口令评论后异步刷新)" : @"");
            [self confirmJoined];
            return;
        }
        // 参与超时熔断(14:13 死循环兜底):面板反复 toggle、JS 一直 nf 时,
        // 最多给 20s,超时就划走换房,不在一个福袋上无限空转。
        // participateSince 在口令发送回调时已记起点;无口令路径首次进入时记。
        if (!self.participateSince) self.participateSince = [NSDate date];
        NSTimeInterval spent = [[NSDate date] timeIntervalSinceDate:self.participateSince];
        if (spent > 20.0) {
            FuLogKey(@"参与超时 %.0fs,放弃本房换下一间", spent);
            [self swipeAway:@"参与超时(面板/按钮长时间点不中)"];
            return;
        }
        // 等评论输入面板收起后再开福袋面板:面板 toggle 与「取消」收起互相误关
        BOOL panelAllowed = !self.panelDelayUntil ||
                            [[NSDate date] timeIntervalSinceDate:self.panelDelayUntil] >= 0;
        if (panelAllowed) [FudaiScan v2OpenLotteryPanel];
        if ([FudaiScan v2JoinLottery]) {
            [self confirmJoined];
        } else {
            [self logOnce:@"参与按钮未命中,继续快速通道重试"];
        }
        self.lastActionAt = [NSDate date];
    }
}

// 参与成功统一收口:打标、计数、进开奖等待
- (void)confirmJoined {
    FuLogKey(@"参与福袋(第 %ld 轮)%@", (long)self.bagRound,
             self.codeJoinTriggered ? @"(口令完成后直触)" : @"");
    self.roundJoined = YES;
    self.roundHandled = YES;
    self.joinedAt = [NSDate date];   // 参与成功后短时间内不认「新福袋」(数据模型 ordered 滞后)
    NSDictionary *joinSnap = [FudaiScan v2LotterySnapshot];
    self.lastJoinLid = joinSnap[@"lotteryId"] ?: @"";
    self.lastJoinCond = joinSnap[@"conditionText"] ?: @"";
    self.lastJoinCode = joinSnap[@"codeText"] ?: @"";   // 跨房间保留:防误判换房后对同一福袋重复发口令
    self.lastJoinAt = self.joinedAt;
    [[FudaiConfig shared] bumpJoin];
    self.joinedInRoom += 1;
    [self beginDrawWait];
}

#pragma mark - 开奖监控(需求 8)

- (void)beginDrawWait {
    // 16:10 IDA+需求重定义:「开奖后等待(秒)」是开奖结果出来后找第二个福袋的时间窗,
    // 不再拿来当"等开奖"时长。阶段A(等开奖)倒计时读官方实时剩余(getCurrentLotteryRemainTime),
    // 以数据模型 realDrawTime/福袋消失为开奖信号;drawWaitUntil 此时只作安全网。
    self.drawWaitUntil = [[NSDate date] dateByAddingTimeInterval:620.0]; // 比只抢500s上限多2分钟的兜底
    self.awaitingDraw = YES;
    self.drawReported = NO;
    self.lastWaitRemain = 0;    // 清倒计时回跳检测基准
    self.stage = FuV2StageDrawWait;
}

- (void)stepDrawWait {
    NSDictionary *snap = [FudaiScan v2LotterySnapshot];
    BOOL drawn = [snap[@"drawn"] boolValue] || ![snap[@"hasModel"] boolValue];

    // 下播检测:直播间已结束时任何等待都没有意义,立即划走。
    // 16:46 实测下播后诊断面板仍停在「开奖等待」倒计时,一直占着当前房间。
    if ([FudaiScan hasVisibleViewMatching:FuV2LiveEndedKeys()]) {
        FuLogKey(@"直播间已下播,结束等待换下一间");
        self.awaitingDraw = NO;
        self.drawWaitUntil = nil;
        [self swipeAway:@"直播间已下播"];
        return;
    }

    // 静默等待期:弹窗往往比数据模型的开奖状态晚到几秒~十几秒。
    // 旧逻辑 drawReported 一置位就不再关窗,弹窗从此无人处理、一直挡着(实测 bug)。
    // 新版:持续强制关窗(0 节流)直到 JS 确认点中「知道了/❌」,打标记后停;2s 一拍开销可忽略。
    if (!self.popupDismissed) {
        __weak typeof(self) weak = self;
        [FudaiScan dismissLotteryResultPopupForce:^(BOOL clicked) {
            if (clicked) {
                weak.popupDismissed = YES;
                [weak fireStateChange];
            }
        }];
    }

    // ===== 阶段A:等开奖(倒计时读官方实时剩余,不再用 60s 参数硬等) =====
    if (self.awaitingDraw) {
        // 主播开奖后常立刻开第二波:数据模型直接切到新福袋,realDrawTime 可能永不置位
        // (16:46 实测在阶段A空等 2.7 分钟,第二波福袋只倒计时不参与)。
        // 签名/期号变了就立即切去参与(切前会补报上一轮结果+补关弹窗)。
        if ([self checkDrawWaitNewRound]) return;

        NSInteger remainNow = [snap[@"remain"] integerValue];
        // 兜底:期号/签名识别不到时(字段名不匹配),倒计时「大幅回跳」是新福袋的铁证——
        // 同一福袋的官方实时倒计时只减不增,回跳 30s 以上必然是换了个福袋。
        if (remainNow > 0 && self.lastWaitRemain > 0 && remainNow > self.lastWaitRemain + 30) {
            FuLogKey(@"等开奖:倒计时 %lds → %lds 大幅回跳,判定为第二波福袋",
                     (long)self.lastWaitRemain, (long)remainNow);
            self.roundSigLid = @"FORCE_NEW";   // 哨兵:强制 roundIsSameBag 返回 NO,走「签名变了」分支
            self.roundSigCond = @"FORCE_NEW";
            self.roundSigCode = @"FORCE_NEW";
            self.lastWaitRemain = 0;
            if ([self checkDrawWaitNewRound]) return;
        }
        if (remainNow > 0) self.lastWaitRemain = remainNow;

        // 开奖信号:快照 drawn,或 8s 内出现过 JSB 开奖事件(get_result_extra_info)。
        // 事件必须叠加「倒计时已归零/读不到」门槛:用户手动翻开奖面板也会拉一次结果,
        // 单靠事件会把没开完奖的房间提前送进阶段B划走。
        BOOL drawFired = drawn || ([FudaiScan drawEventRecently:8.0] && remainNow <= 3);
        if (!drawFired) {
            if (remainNow > 0) {
                [self logCountdown:[NSString stringWithFormat:@"等开奖(官方倒计时 %lds)", (long)remainNow]
                            remain:remainNow];
            } else {
                [self logCountdown:@"等开奖(倒计时暂未读到,继续等待)" remain:999];
            }
            // 安全网:等开奖最多 620s,超时强制划走(数据模型卡死兜底)
            if (self.drawWaitUntil && [[NSDate date] timeIntervalSinceDate:self.drawWaitUntil] >= 0) {
                FuLog(@"等开奖超过 620s 仍未开奖,放弃本房");
                self.awaitingDraw = NO;
                self.drawWaitUntil = nil;
                [self swipeAway:@"等开奖超时"];
            }
            return;
        }
        // 开奖信号到了 → 报结果,进入阶段B:开奖后等待 drawWaitSec 找第二个福袋
        self.awaitingDraw = NO;
        self.drawWaitUntil = nil;
        if (self.roundJoined && !self.drawReported) {
            self.drawReported = YES;
            if (!self.wonThisRoom && [FudaiScan hasVisibleViewMatching:FuV2WinKeys()]) {
                self.wonThisRoom = YES;
                [[FudaiConfig shared] bumpWin];
                FuLogKey(@"中奖!");
            }
            FuLogKey(@"开奖结果:%@", self.wonThisRoom ? @"中奖" : @"未中奖");
        }
        self.roundJoined = NO;
        // 开奖后立刻允许下一轮(同房间新福袋)
        self.roundHandled = NO;
        self.bagSeen = NO;
        self.bagGoneSince = nil;
        NSInteger wait = [FudaiConfig shared].drawWaitSec;
        if (wait < 10) wait = 10;
        self.drawWaitUntil = [[NSDate date] dateByAddingTimeInterval:wait];
        // 弹窗可能比数据模型晚到:再强制补关一次(成功则打标记停)
        __weak typeof(self) weak = self;
        [FudaiScan dismissLotteryResultPopupForce:^(BOOL clicked) {
            if (clicked) weak.popupDismissed = YES;
        }];
        FuLogKey(@"开奖后等待 %lds,找下一个福袋", (long)wait);
        [self checkDrawWaitNewRound];
        return;
    }

    // ===== 阶段B:开奖后等待期(原逻辑) =====
    // 开奖结果判定补报(从阶段B才进来的边界情况)
    if (drawn && !self.drawReported && self.roundJoined) {
        self.drawReported = YES;
        if (!self.wonThisRoom && [FudaiScan hasVisibleViewMatching:FuV2WinKeys()]) {
            self.wonThisRoom = YES;
            [[FudaiConfig shared] bumpWin];
            FuLogKey(@"中奖!");
        }
        FuLogKey(@"开奖结果:%@", self.wonThisRoom ? @"中奖" : @"未中奖");
        self.roundJoined = NO;
        self.roundHandled = NO;
        self.bagSeen = NO;
        self.bagGoneSince = nil;
    }

    // 等待期内发现新福袋 → 回到扫描/分析。切了阶段就必须 return,
    // 否则下面 drawWaitUntil 已被清空,会被当成「等待结束」立刻划走(实测 bug3)。
    if ([self checkDrawWaitNewRound]) return;

    if (!self.drawWaitUntil) {
        // 没设等待(参数 0)或已结束 → 划走
        [self swipeAway:@"开奖后未发现新福袋"];
        return;
    }
    if ([[NSDate date] timeIntervalSinceDate:self.drawWaitUntil] >= 0) {
        self.drawWaitUntil = nil;
        [self swipeAway:[NSString stringWithFormat:@"开奖后等待 %lds 到期,无新福袋",
                         (long)[FudaiConfig shared].drawWaitSec]];
    } else {
        NSInteger remainB = (NSInteger)[self.drawWaitUntil timeIntervalSinceDate:[NSDate date]];
        [self logCountdown:[NSString stringWithFormat:@"开奖后等待(剩 %lds)", (long)remainB]
                    remain:remainB];
    }
}

// 新一轮判定:复用到参与的切换,弹窗关闭后立即调用而非等心跳
// 返回 YES 表示已切到新福袋阶段,调用方必须立即 return,不能再执行开奖等待的划走逻辑。
- (BOOL)checkDrawWaitNewRound {
    if (self.stage != FuV2StageDrawWait) return NO;
    // 参与成功后 10s 内不认新福袋:刚参与完数据模型的 ordered/drawn 还在异步刷新,
    // 旧逻辑靠 ordered 判断,一旦快照滞后就把「当前这个福袋」误判成新福袋,
    // 导致重复发口令、重复参与(12:58 日志 13:02:27→13:02:31 参与了 3 次)。
    // 同房间第二个福袋不可能 10s 内就开完并出现,用时间锁挡住这段混乱期。
    if (self.joinedAt && [[NSDate date] timeIntervalSinceDate:self.joinedAt] < 10.0) return NO;
    NSDictionary *snap = [FudaiScan v2LotterySnapshot];
    if ([snap[@"hasModel"] boolValue] && ![snap[@"drawn"] boolValue]) {
        // 分量级比对(见 snapshotSameAs 注释):整串签名会被 refresh=1 重建模型时的
        // 读数抖动误判成「新福袋」,对已参与福袋重复发口令。
        BOOL sameBag = [self roundIsSameBag:snap];
        // 本轮刚参与、数据模型仍是「已参与且未开奖」→ 就是当前这个福袋在等开奖,
        // 不是新福袋。必须满足「签名变了」且「不是本轮已参与态」才认新轮。
        BOOL thisRoundOrdered = [snap[@"ordered"] integerValue] == 1;
        if (!sameBag && !thisRoundOrdered) {
            // 上一轮若参与过还没报结果,先补报再切(16:46 实测切走后弹窗无人关、结果丢失)
            if (self.roundJoined && !self.drawReported) {
                self.drawReported = YES;
                if (!self.wonThisRoom && [FudaiScan hasVisibleViewMatching:FuV2WinKeys()]) {
                    self.wonThisRoom = YES;
                    [[FudaiConfig shared] bumpWin];
                    FuLogKey(@"中奖!");
                }
                FuLogKey(@"开奖结果:%@", self.wonThisRoom ? @"中奖" : @"未中奖");
            }
            FuLogKey(@"开奖等待期发现新福袋,立即参与");
            // 结果弹窗若还开着会挡住新福袋参与,立即补关一次
            __weak typeof(self) weak = self;
            [FudaiScan dismissLotteryResultPopupForce:^(BOOL clicked) {
                if (clicked) weak.popupDismissed = YES;
            }];
            self.drawWaitUntil = nil;
            self.awaitingDraw = NO;
            self.roundHandled = NO;
            self.roundJoined = NO;
            self.joinedAt = nil;
            [self storeRoundIdentity:snap];
            self.actionStep = 0;
            self.sentCode = nil;
            self.codeJoinTriggered = NO;
            self.commentPending = NO;
            self.panelDelayUntil = nil;
            self.dataReadySince = nil;
            self.stage = FuV2StageAnalyze;
            return YES;
        }
    }
    return NO;
}

// 分量级福袋身份比对。整串签名容易抖动:store.currentLottery 会被
// real_time_refresh(refresh=1) 整个重建,lotteryId/口令等 KVC 读数时有时无,
// 17:05 实测参与成功 12s 后 lotteryId 分量抖动 → 签名变了 → 误判「新福袋」→
// 对已参与福袋重复发口令,H5 按钮已是「已参与」态点不中 → 20s 超时划走。
// 规则:任一分量两侧都非空且不同 → 不同福袋;空分量跳过;全空视为相同(等数据)。
- (BOOL)snapshotSameAs:(NSDictionary *)snap lid:(NSString *)lid cond:(NSString *)cond code:(NSString *)code {
    NSArray *cur   = @[lid  ?: @"", cond  ?: @"", code  ?: @""];
    NSArray *later = @[snap[@"lotteryId"] ?: @"", snap[@"conditionText"] ?: @"", snap[@"codeText"] ?: @""];
    for (NSUInteger i = 0; i < 3; i++) {
        NSString *x = cur[i], *y = later[i];
        if (x.length && y.length && ![x isEqualToString:y]) return NO;
    }
    return YES;
}

- (BOOL)roundIsSameBag:(NSDictionary *)snap {
    return [self snapshotSameAs:snap lid:self.roundSigLid cond:self.roundSigCond code:self.roundSigCode];
}

- (void)storeRoundIdentity:(NSDictionary *)snap {
    self.roundSigLid = snap[@"lotteryId"] ?: @"";
    self.roundSigCond = snap[@"conditionText"] ?: @"";
    self.roundSigCode = snap[@"codeText"] ?: @"";
}

#pragma mark - 日志与对外文本

- (void)logOnce:(NSString *)text {
    if (!text.length || [text isEqualToString:self.lastLogSig]) return;
    self.lastLogSig = text;
    FuLog(@"%@", text);
}

// 按文本+时间节流。logOnce 只对相邻消息去重,09:32 实测「福袋数据等待超时」与
// 「红包处理中,暂缓划走」两条交替出现,每拍都打、一房间刷 20+ 行——用时间节流根治。
- (void)logThrottled:(NSString *)text every:(NSTimeInterval)sec {
    if (!text.length) return;
    static NSMutableDictionary<NSString *, NSDate *> *lastAt = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ lastAt = [NSMutableDictionary dictionary]; });
    NSDate *now = [NSDate date];
    NSDate *prev = lastAt[text];
    if (prev && [now timeIntervalSinceDate:prev] < sec) return;
    lastAt[text] = now;
    FuLog(@"%@", text);
}

// 倒计时类日志节流:等开奖/开奖后等待每 2s 一拍都输出会刷屏(16:46 实测 50+ 行),
// 按 10s 间隔输出,开奖临界(剩 <=10s)恢复逐拍输出便于观察。
- (void)logCountdown:(NSString *)text remain:(NSInteger)remain {
    NSDate *now = [NSDate date];
    if (remain > 10 && self.lastCountdownLogAt &&
        [now timeIntervalSinceDate:self.lastCountdownLogAt] < 10.0) return;
    self.lastCountdownLogAt = now;
    FuLog(@"%@", text);
}

- (NSString *)engineLine {
    return [NSString stringWithFormat:@"V2 状态机 · %@ · v%@", FuV2StageName(self.stage), FUDAI_VER];
}

- (NSString *)stateSummary {
    FudaiConfig *cfg = [FudaiConfig shared];
    if (!cfg.master) return @"已停止";
    if (self.stage == FuV2StageIdle) return @"静默监控(非直播间)";
    return [NSString stringWithFormat:@"运行中 · %@ · %@", FuPatrolModeName(cfg.patrolMode), FuV2StageName(self.stage)];
}

- (NSString *)diagnosticText {
    FudaiConfig *cfg = [FudaiConfig shared];
    NSMutableArray *lines = [NSMutableArray array];
    [lines addObject:@"===== 抖音福袋助手 V2 诊断 ====="];
    [lines addObject:[NSString stringWithFormat:@"版本: %@ (build %@)", FUDAI_VER, FUDAI_BUILD]];
    [lines addObject:[NSString stringWithFormat:@"当前:%@  阶段:%@", [self stateSummary], FuV2StageName(self.stage)]];
    [lines addObject:[NSString stringWithFormat:@"巡逻模式:%@  仅检测开关:%d  ← 两者任一为「仅检测」都只观测不参与",
                      FuPatrolModeName(cfg.patrolMode), cfg.detectOnly]];
    NSInteger diagRemain = [FudaiScan v2LotterySnapshot][@"remain"] ? [[FudaiScan v2LotterySnapshot][@"remain"] integerValue] : -1;
    NSString *waitDesc = @"无";
    if (self.awaitingDraw && self.stage == FuV2StageDrawWait) {
        waitDesc = diagRemain > 0 ? [NSString stringWithFormat:@"等开奖 %lds", (long)diagRemain] : @"等开奖(倒计时未知)";
    } else if (self.drawWaitUntil) {
        waitDesc = [NSString stringWithFormat:@"%.0fs", [self.drawWaitUntil timeIntervalSinceDate:[NSDate date]]];
    }
    [lines addObject:[NSString stringWithFormat:@"房间:第 %ld 轮 · 本房参与 %ld 次 · 开奖等待 %@",
                      (long)self.bagRound, (long)self.joinedInRoom, waitDesc]];
    [lines addObject:@"-- 开关 --"];
    [lines addObject:[NSString stringWithFormat:@"主开关:%d 仅检测开关:%d 口令:%d 关注:%d 分享:%d 粉丝团:%d 花钻:%d 钻石红包:%d 秒抢:%d 静默:%d",
                      cfg.master, cfg.detectOnly, cfg.codeCommentAuto, cfg.autoFollow, cfg.autoShare,
                      cfg.autoJoinFansClub, cfg.allowDiamondSpend, cfg.diamondRedpackAuto,
                      cfg.instantGrab, cfg.quietLog]];
    [lines addObject:@"-- 参数 --"];
    [lines addObject:[NSString stringWithFormat:@"只抢 %lds 内开奖 · 开奖后等 %lds · 进房等数据 %lds+宽限 %lds · 切台校验重试 %ld · 花钻上限 %ld",
                      (long)cfg.maxDrawWaitSec, (long)cfg.drawWaitSec, (long)cfg.bagDetectDelaySec,
                      (long)cfg.bagWaitSec, (long)cfg.switchVerifyMax, (long)cfg.maxDiamondCost]];
    [lines addObject:[NSString stringWithFormat:@"今日参与 %ld · 中奖 %ld · 巡逻房间 %ld · 红包 %ld",
                      (long)cfg.todayJoin, (long)cfg.todayWin, (long)cfg.patrolRooms, (long)cfg.todayRedpack]];
    [lines addObject:@"-- 类名探测 --"];
    [lines addObject:[[FudaiProbe shared].result reportText] ?: @"(尚未完成)"];
    [lines addObject:@"-- 可见文本 --"];
    [lines addObject:[FudaiScan joinedTextsLimit:30]];
    [lines addObject:@"-- 日志 --"];
    [lines addObject:FuLogSnapshot()];
    return [lines componentsJoinedByString:@"\n"];
}

@end
