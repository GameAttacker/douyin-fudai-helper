//
//  FudaiScan+V2.m
//  结构化条件解析 / 房间指纹 / 秒抢动作
//
//  设计原则:只读数据模型 + 点 UI,绝不阻塞主线程;任何一步失败返回 NO,由引擎继续巡逻。
//

#import "FudaiConfig.h"
#import "FudaiScan.h"
#import "FudaiScan+V2.h"
#import <objc/message.h>

// FudaiScan 私有通道(实现在 FudaiScan.m 主 @implementation),按屏幕坐标合成点按
@interface FudaiScan (FuPrivateTap)
+ (BOOL)tapScreenPoint:(CGPoint)screenPoint;
/// 红包 Fragment 登记表当前实例(FudaiScan.m 主实现)
+ (id)currentRedEnvelopeFragment;
/// 红包 Fragment 挂件视图 + 动作类型(1=onTapped 2=envelopeBtn 3=合成触摸)
+ (UIView *)redEnvelopeFragmentPendantView:(NSInteger *)outAction;
@end

static NSArray *FuV2JoinKeys(void) {
    return @[@"参与福袋", @"立即参与", @"我要参与", @"去参与", @"立即参加", @"抢福袋",
             @"参与抽奖", @"马上参与", @"一键参与", @"参与领奖", @"点击参与",
             @"立即抢", @"马上抢", @"一键抢"];
}

/// 条件文本:官方 description_p / content,兼容少量候选键
static NSString *FuV2CondText(id cond) {
    if (![cond isKindOfClass:[NSObject class]]) return @"";
    NSString *text = @"";
    for (NSString *key in @[@"description_p", @"description", @"content", @"title", @"desc"]) {
        @try {
            id v = [cond valueForKey:key];
            if ([v isKindOfClass:[NSString class]] && [(NSString *)v length] > text.length) {
                text = (NSString *)v;
            }
        } @catch (NSException *e) { }
    }
    return text;
}

/// 从「口令条件」直接提取纯口令文本(content 优先;desc 取冒号后)。
/// 清屏/面板态下浮动视图 IESLiveLotteryFloatingView 可能没渲染,
/// extractCodeFromLotteryModel 会返回 nil,但 Fragment.store 的条件数组仍在,
/// 直接从条件模型提取才可靠(实测 14:13:53 条件模型有口令,codeText 却为空)。
static NSString *FuV2CodeTextOfCond(id cond) {
    if (![cond isKindOfClass:[NSObject class]]) return @"";
    NSString *content = nil;
    @try { content = [cond valueForKey:@"content"]; } @catch (NSException *e) { }
    if ([content isKindOfClass:[NSString class]] && content.length >= 2 && content.length <= 30) {
        return content;
    }
    NSString *desc = nil;
    @try { desc = [cond valueForKey:@"description_p"]; } @catch (NSException *e) { }
    if ([desc isKindOfClass:[NSString class]]) {
        NSRange colon = [desc rangeOfString:@":"];
        if (colon.location == NSNotFound) colon = [desc rangeOfString:@"："];
        if (colon.location != NSNotFound && colon.location + 1 < desc.length) {
            NSString *code = [[desc substringFromIndex:colon.location + 1]
                stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (code.length >= 2 && code.length <= 30) return code;
        }
    }
    return @"";
}

static NSInteger FuV2DiamondCostOf(id cond) {
    if (![cond isKindOfClass:[NSObject class]]) return 0;
    NSInteger cost = 0;
    for (NSString *key in @[@"needDiamondCount", @"diamondCount", @"needDiamond",
                            @"costDiamond", @"diamond", @"price"]) {
        @try {
            id v = [cond valueForKey:key];
            if ([v respondsToSelector:@selector(integerValue)]) {
                NSInteger n = [v integerValue];
                if (n > cost && n < 100000) cost = n;
            }
        } @catch (NSException *e) { }
    }
    return cost;
}

/// 从可见文本里找「N钻石/N钻」——钻石红包付费判断用
static NSInteger FuV2VisibleDiamondCost(void) {
    NSString *joined = [FudaiScan joinedTextsLimit:60] ?: @"";
    NSRegularExpression *re = [NSRegularExpression
        regularExpressionWithPattern:@"([0-9]{1,5})\\s*(?:钻石|钻)"
        options:0 error:nil];
    NSInteger maxCost = 0;
    NSArray *matches = [re matchesInString:joined options:0 range:NSMakeRange(0, joined.length)];
    for (NSTextCheckingResult *m in matches) {
        if ([m numberOfRanges] < 2) continue;
        NSInteger n = [[joined substringWithRange:[m rangeAtIndex:1]] integerValue];
        if (n > maxCost) maxCost = n;
    }
    return maxCost;
}

@implementation FudaiScan (V2)

// 红包原生元素(弱引用,最多 3 个,进新房会换实例)
static NSHashTable *sRedpackElements = nil;
+ (void)noteRedPacketElement:(id)element {
    if (!element) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ sRedpackElements = [NSHashTable weakObjectsHashTable]; });
    @synchronized (sRedpackElements) {
        [sRedpackElements addObject:element];
    }
}

/// 安全调用返回 NSInteger 的私有方法(找不到返回 -1,不抛异常)
static NSInteger FuV2IntCall1(id obj, SEL sel, id arg) {
    if (!obj || ![obj respondsToSelector:sel]) return -1;
    return ((NSInteger (*)(id, SEL, id))objc_msgSend)(obj, sel, arg);
}

+ (NSDictionary *)v2RedpackNativeSnapshot {
    id element = nil;
    @synchronized (sRedpackElements ?: [NSNull null]) {
        for (id e in sRedpackElements) {
            @try {
                UIView *btn = [e valueForKey:@"redPacketButton"];
                if ([btn isKindOfClass:[UIView class]] && !btn.hidden && btn.window) {
                    element = e; break;
                }
            } @catch (NSException *ex) { }
        }
    }
    if (!element) return @{@"hasElement": @NO, @"status": @(-1), @"subType": @(-1), @"buttonText": @""};

    NSInteger status = -1, subType = -1;
    NSString *buttonText = @"";
    @try {
        id mgr = [element valueForKey:@"socialRedPacketManager"];
        id model = [element valueForKey:@"model"];
        if (mgr && model) {
            status = FuV2IntCall1(mgr, @selector(redPacketStatusOnAweme:), model);
            subType = FuV2IntCall1(mgr, @selector(redPacketSubTypeWithAweme:), model);
        }
        UIView *btn = [element valueForKey:@"redPacketButton"];
        if ([btn isKindOfClass:[UIButton class]]) buttonText = [(UIButton *)btn currentTitle] ?: @"";
    } @catch (NSException *e) { }
    return @{@"hasElement": @YES, @"status": @(status), @"subType": @(subType),
             @"buttonText": buttonText};
}

+ (NSString *)v2RoomIdentity {
    // VC链 + 可见文本特征(主播名/标题区) + 信息流页号兜底。
    // 11:43 实测:no-text 房间文本抓不到、VC链又同类,连续几间指纹全一样,
    // 导致切台校验永远不过(日志刷「切台校验未通过,重划」,offset 一路涨)。
    // 页号用 round(offset/pageHeight):动画中跨页才变,亚像素抖动不会误判。
    // 假切台不会因此误判——引擎 stepSwipe 还有 bagChanged(福袋消失/剩余回升)二次校验。
    NSString *vc = [FudaiScan topViewControllerClassChain] ?: @"?";
    NSString *text = [FudaiScan joinedTextsLimit:120] ?: @"";
    // 抓主播名:多个直播间共有「本场点赞/退出直播/直播广场」等噪音,去掉后取前 40 字
    NSMutableString *feat = [NSMutableString string];
    NSArray *noise = @[@"本场点赞", @"退出直播", @"直播广场", @"小时榜", @"挑战榜", @"观众，",
                       @"来了", @"荣誉等级", @"勋章", @"福袋", @"红包", @"钻石",
                       @"说点什么", @"表情", @"小心心", @"送礼物", @"更多", @"横屏", @"竖屏"];
    [[text componentsSeparatedByString:@"|"] enumerateObjectsUsingBlock:^(NSString *seg, NSUInteger idx, BOOL *stop) {
        NSString *s = [seg stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (s.length < 2) return;
        for (NSString *n in noise) if ([s rangeOfString:n].location != NSNotFound) return;
        if ([s rangeOfString:@"："].location != NSNotFound || [s rangeOfString:@":"].location != NSNotFound) return;
        [feat appendFormat:@"%@|", s];
        if (feat.length > 60) *stop = YES;
    }];
    if (!feat.length) [feat appendString:@"no-text"];

    // 信息流页号兜底(仅纵向大容器,和 switchToNextRoom 同一筛选条件)
    NSString *page = @"";
    UIWindow *win = [FudaiScan keyWindow];
    if (win) {
        __block UIScrollView *feed = nil;
        __block CGFloat bestArea = 0;
        [FudaiScan walkFrom:win block:^(UIView *view, NSInteger depth, BOOL *stop) {
            if (![view isKindOfClass:[UIScrollView class]]) return;
            UIScrollView *sv = (UIScrollView *)view;
            CGSize s = sv.bounds.size;
            if (s.width < 200 || s.height < 200) return;
            if (sv.contentSize.height <= s.height * 1.2) return;
            if (sv.contentSize.width > s.width * 1.05) return;
            CGFloat area = s.width * s.height;
            if (area > bestArea) { bestArea = area; feed = sv; }
        }];
        if (feed && feed.bounds.size.height > 1) {
            NSInteger pageIdx = (NSInteger)round(feed.contentOffset.y / feed.bounds.size.height);
            page = [NSString stringWithFormat:@"|p%ld", (long)pageIdx];
        }
    }
    return [NSString stringWithFormat:@"%@|%@%@", vc, feat, page];
}

+ (NSDictionary *)v2LotterySnapshot {
    NSMutableDictionary *snap = [NSMutableDictionary dictionary];
    id frag = [FudaiScan currentLotteryFragment];
    BOOL hasModel = frag != nil;
    snap[@"hasModel"] = @(hasModel);

    NSNumber *remain = hasModel ? [FudaiScan lotteryRemainSeconds] : nil;
    snap[@"remain"] = remain ?: @(-1);
    snap[@"drawn"] = @(hasModel && [FudaiScan lotteryHasDrawn]);
    NSNumber *ordered = hasModel ? [FudaiScan lotteryUserHasOrdered] : nil;
    snap[@"ordered"] = ordered ?: @(-1);

    // 福袋期号(lotteryId):同房间的第二波福袋常与第一波口令/条件完全相同,
    // 签名只含文本会把新一期误判成「同一个福袋」而不参与。期号是唯一区分依据。
    // 16:46 实测 JSB param 里就有 lotteryId(7714622950435261193),数据模型同名字段可读。
    NSString *lid = @"";
    if (hasModel) {
        @try {
            id lottery = [frag valueForKeyPath:@"store.currentLottery"];
            if (lottery) {
                for (NSString *k in @[@"lotteryId", @"lottery_id", @"chestId", @"itemId"]) {
                    id v = nil;
                    @try { v = [lottery valueForKey:k]; } @catch (NSException *e) { }
                    if ([v isKindOfClass:[NSNumber class]] && [v longLongValue] > 0) {
                        lid = [(NSNumber *)v stringValue]; break;
                    }
                    if ([v isKindOfClass:[NSString class]] && [(NSString *)v length]) {
                        lid = (NSString *)v; break;
                    }
                }
            }
        } @catch (NSException *e) { }
    }
    snap[@"lotteryId"] = lid;

    NSString *codeText = hasModel ? [FudaiScan extractCodeFromLotteryModel] : nil;
    if (!codeText.length) codeText = [FudaiScan extractCodeQuiet:YES];

    NSArray *conds = hasModel ? [FudaiScan currentLotteryConditions] : nil;
    BOOL code = NO, follow = NO, share = NO, fans = NO, unknown = NO;
    NSInteger cost = 0, level = 0;
    NSMutableArray *texts = [NSMutableArray array];
    NSString *modelCode = nil;   // 从条件模型直接提取的口令(不依赖浮动视图渲染)
    for (id cond in conds ?: @[]) {
        NSString *text = FuV2CondText(cond);
        // 「手动参与」/type=6 是「点参与按钮」的动作提示,不是需要处理的条件,忽略。
        // 官方 conditionsArray 里常和真实口令条件并存,误判为 unknown 会导致整轮被划走。
        NSInteger ctype = -1;
        @try { id tv = [cond valueForKey:@"type"]; if ([tv respondsToSelector:@selector(integerValue)]) ctype = [tv integerValue]; } @catch (NSException *e) { }
        BOOL isManual = (ctype == 6) || [text rangeOfString:@"手动参与"].location != NSNotFound ||
                        [text rangeOfString:@"点击参与"].location != NSNotFound;
        if (isManual) continue;
        if (text.length) [texts addObject:text];
        NSInteger c = FuV2DiamondCostOf(cond);
        if (c > cost) cost = c;
        @try {
            id lv = [cond valueForKey:@"fansClubLevel"];
            if ([lv respondsToSelector:@selector(integerValue)] && [lv integerValue] > level) {
                level = [lv integerValue];
            }
        } @catch (NSException *e) { }
        if ([text rangeOfString:@"关注"].location != NSNotFound) follow = YES;
        else if ([text rangeOfString:@"粉丝团"].location != NSNotFound) fans = YES;
        else if ([text rangeOfString:@"分享"].location != NSNotFound) share = YES;
        else if ([text rangeOfString:@"口令"].location != NSNotFound ||
                 [text rangeOfString:@"评论"].location != NSNotFound ||
                 [text rangeOfString:@"发送"].location != NSNotFound) {
            code = YES;
            if (!modelCode.length) modelCode = FuV2CodeTextOfCond(cond);
        }
        else unknown = YES;
    }
    // 口令文本兜底:浮动视图/可见文本都没渲染时,直接用条件模型里的 content/desc。
    // 这是「口令=1 却不发口令」的根因——之前 codeText 空就被 actionStep3 跳过。
    if (!codeText.length) codeText = modelCode;
    snap[@"codeText"] = codeText ?: @"";
    // 口令常见形态:模型口令字段就绪 + 只有一条未识别条件,按口令处理
    if (codeText.length && conds.count == 1 && !follow && !share && !fans) code = YES;
    if (codeText.length && !code && !unknown && !follow && !share && !fans) code = YES;

    snap[@"code"] = @(code);
    snap[@"follow"] = @(follow);
    snap[@"share"] = @(share);
    snap[@"fansClub"] = @(fans);
    snap[@"fansLevel"] = @(level);
    snap[@"diamondCost"] = @(cost);
    snap[@"unknown"] = @(unknown);
    snap[@"conditionText"] = [texts componentsJoinedByString:@";"];
    return snap;
}

+ (NSDictionary *)v2DiamondRedpackSnapshot {
    NSString *joined = [FudaiScan joinedTextsLimit:80] ?: @"";
    NSDictionary *native = [self v2RedpackNativeSnapshot];
    // 原生状态:2=未开(可抢) 3=已开 4=耗尽 5=过期
    NSInteger nstatus = [native[@"status"] integerValue];
    BOOL nativeAlive = [native[@"hasElement"] boolValue] && nstatus == 2;
    BOOL nativeDead = [native[@"hasElement"] boolValue] && (nstatus == 3 || nstatus == 4 || nstatus == 5);

    BOOL popupShowing = [self diamondGrabPanelShowing];
    // 12-03 08:45 日志实锤:挂件文本是「红包」「价值」「1999钻」分立 label,
    // 旧关键词(钻石红包/钻石福袋/…)全部落空 → 整房零动作。检测改为:
    //   ① 原生挂件(hook 命中) ② 文本含「红包」且奖池「N钻」>0(挂件特征)
    //   ③ 弹窗在屏(「红包」+「随机开奖」)
    BOOL hasItem = nativeAlive || popupShowing;
    if (!hasItem) {
        hasItem = [joined rangeOfString:@"红包"].location != NSNotFound &&
                  FuV2VisibleDiamondCost() > 0;
    }
    NSInteger cost = hasItem ? FuV2VisibleDiamondCost() : 0;
    if (nativeDead) { hasItem = NO; cost = 0; }
    // 「价值N钻」是奖池奖励不是花费(用户实机确认);「需N钻」才是抢的代价(人气红包)。
    return @{@"hasItem": @(hasItem), @"cost": @(cost),
             @"nativeStatus": @(nstatus), @"nativeText": native[@"buttonText"] ?: @"",
             @"popupShowing": @(popupShowing)};
}

// 抢红包弹窗在屏(两张截图实锤:「【xx】的红包/的人气红包」+「N秒后随机开奖」)。
// 不再用「的红包」连续子串——人气红包标题是「的人气红包」,含不到「的红包」。
+ (BOOL)diamondGrabPanelShowing {
    NSString *joined = [FudaiScan joinedTextsLimit:80] ?: @"";
    if ([joined rangeOfString:@"随机开奖"].location == NSNotFound) return NO;
    return [joined rangeOfString:@"红包"].location != NSNotFound;
}

// 弹窗条件快照:人气红包(需送人气票+按钮下方「需N钻」)是条件红包,由花钻开关控制;
// 免费红包(【xx】的红包,大「抢」按钮)无条件直抢。
// 弹窗卡片区域文本(条件判定的可信来源)。20:04 实测教训:整屏文本包含弹幕
// 「川娃送人气票」,把免费红包弹窗误判成条件红包,引擎反而把用户手动开的弹窗
// 关掉了。锚定精确「抢」视图 → 向上找弹窗容器(宽 ≥50% 屏)→ 只收集容器内文本。
+ (NSString *)v2DiamondPopupCardText {
    UIWindow *win = [FudaiScan keyWindow];
    if (!win) return nil;
    CGFloat W = win.bounds.size.width;
    __block UIView *grab = nil;
    [FudaiScan walkFrom:win block:^(UIView *view, NSInteger depth, BOOL *stop) {
        CGFloat w = view.bounds.size.width, h = view.bounds.size.height;
        if (w < 30 || w > 340 || h < 30 || h > 340) return;
        NSString *t = [[FudaiScan textOfView:view]
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if ([t isEqualToString:@"抢"]) { grab = view; *stop = YES; }
    }];
    if (!grab) return nil;
    UIView *container = grab;
    for (NSInteger i = 0; i < 8 && container.superview; i++) {
        UIView *p = container.superview;
        CGFloat pw = p.bounds.size.width, ph = p.bounds.size.height;
        if (pw >= W * 0.5 && ph >= 150) { container = p; break; }
        container = p;
    }
    if (container.bounds.size.width < W * 0.5) return nil;   // 没找到大容器,放弃
    NSMutableSet *seen = [NSMutableSet set];
    NSMutableString *out = [NSMutableString string];
    [FudaiScan walkFrom:container block:^(UIView *view, NSInteger depth, BOOL *stop) {
        if (depth > 14) return;
        NSString *t = [FudaiScan textOfView:view];
        if (!t.length) return;
        // 父视图会带出子视图文本,去重后只保留增量
        NSArray *parts = [t componentsSeparatedByCharactersInSet:
                          [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        for (NSString *p in parts) {
            NSString *q = [p stringByTrimmingCharactersInSet:
                           [NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (q.length && ![seen containsObject:q] && seen.count < 40) {
                [seen addObject:q];
                [out appendFormat:@"%@ ", q];
            }
        }
        if (out.length > 600) *stop = YES;
    }];
    NSString *res = [out stringByTrimmingCharactersInSet:
                     [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return res.length ? res : nil;
}

+ (NSDictionary *)v2DiamondPopupSnapshot {
    NSString *joined = [FudaiScan joinedTextsLimit:80] ?: @"";
    // 13:11:04 实测:Lynx 文本渐进渲染,「红包+随机开奖」先上屏,人气红包标题/
    // 人气票晚 2s 才到 → 弹窗先被当免费红包点了一次「抢」。补特征:「需N钻」
    // 一出现即视为条件红包(免费红包只写「价值N钻」,绝不写「需N钻」)。
    NSRegularExpression *re = [NSRegularExpression
        regularExpressionWithPattern:@"需\\s*([0-9]{1,3})\\s*钻" options:0 error:nil];
    NSInteger need = 0;
    BOOL needSeen = NO;
    // 条件判定文本来源分级:① 弹窗卡片区域(精确「抢」锚定容器,最可信)
    // ② 整屏文本仅当「红包+随机开奖」已在屏(弹窗正文特征,弹幕不会凑齐)
    //    ——裸「人气票」子串不再参与判定(20:04 弹幕「川娃送人气票」误报根源)
    NSString *card = [self v2DiamondPopupCardText];
    NSString *basis = card ?: joined;
    for (NSTextCheckingResult *m in [re matchesInString:basis options:0
                                  range:NSMakeRange(0, basis.length)]) {
        if ([m numberOfRanges] >= 2) {
            need = [[basis substringWithRange:[m rangeAtIndex:1]] integerValue];
            needSeen = YES;
            break;
        }
    }
    BOOL conditional;
    if (card) {
        conditional = needSeen ||
                      [card rangeOfString:@"人气红包"].location != NSNotFound ||
                      [card rangeOfString:@"人气票"].location != NSNotFound;
    } else {
        BOOL popupBody = [self diamondGrabPanelShowing];
        conditional = popupBody && (needSeen ||
                      [joined rangeOfString:@"人气红包"].location != NSNotFound);
    }
    if (conditional && need <= 0) {
        need = 1;  // 解析不到也按最低 1 钻计,防 0 钻误放行
    }
    return @{@"showing": @(conditional ?: [self diamondGrabPanelShowing]),
             @"conditional": @(conditional), @"needCost": @(need),
             @"cardScoped": @(card != nil),
             @"text": ([basis length] > 150 ? [basis substringToIndex:150] : basis)};
}

// 红包挂件定位。IDA 实锤:HTSLiveRedpackActivityInfo 是 0 方法 0 ivar 的运行时
// JSON 模型,挂件/弹窗全 Lynx 渲染,hook 不到原生按钮,只能按文本+位置找。
// 挂件在屏幕上部(截图:主播栏下方),取最靠上的小尺寸候选,防点到弹窗大标题。
+ (UIView *)diamondPendantView {
    UIWindow *win = [FudaiScan keyWindow];
    if (!win) return nil;
    CGFloat H = win.bounds.size.height;
    __block UIView *best = nil;
    __block CGFloat bestY = CGFLOAT_MAX;
    [FudaiScan walkFrom:win block:^(UIView *view, NSInteger depth, BOOL *stop) {
        CGFloat w = view.bounds.size.width, h = view.bounds.size.height;
        if (w < 10 || w > 200 || h < 10 || h > 200) return;
        NSString *text = [[FudaiScan textOfView:view]
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (!text.length || text.length > 24) return;
        BOOL hit = [text isEqualToString:@"红包"] ||
                   ([text rangeOfString:@"价值"].location != NSNotFound &&
                    [text rangeOfString:@"钻"].location != NSNotFound);
        if (!hit) return;
        CGPoint origin = [view convertPoint:view.bounds.origin toView:nil];
        if (origin.y > H * 0.55) return;
        if (origin.y < bestY) { bestY = origin.y; best = view; }
    }];
    return best;
}

// 点弹窗里的「抢」按钮。只认精确文本「抢」——子串匹配会把弹幕「抢到了」/
// 「抢购」点开(弹开个人资料卡,等同于误触),绝不放宽。
// 通道:① 原生视图树精确「抢」 ② H5 注入(弹窗若是 H5/Lynx 承载,JS 取最短
// 文本节点,天然命中按钮而非标题「xx的红包」)。
// 视图级弹窗探测:精确「抢」按钮视图(30~340pt 大按钮)是否在窗口上。
// 弹窗标题/倒计时可能是图片(09:09 实测:挂件点了弹窗文本一直不出来),但「抢」
// 按钮本身是文本(09:09:27 精确命中实锤)——文本探测漏网时用它兜底。
+ (BOOL)diamondGrabExactViewPresent {
    UIWindow *win = [FudaiScan keyWindow];
    if (!win) return NO;
    __block BOOL present = NO;
    [FudaiScan walkFrom:win block:^(UIView *view, NSInteger depth, BOOL *stop) {
        CGFloat w = view.bounds.size.width, h = view.bounds.size.height;
        if (w < 30 || w > 340 || h < 30 || h > 340) return;
        NSString *text = [[FudaiScan textOfView:view]
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if ([text isEqualToString:@"抢"]) { present = YES; *stop = YES; }
    }];
    return present;
}

// 点弹窗里的「抢」按钮。只认精确文本「抢」——子串匹配会把弹幕「抢到了」/
// 「抢购」点开(弹开个人资料卡,等同于误触),绝不放宽。
// 通道:① 原生视图树精确「抢」(轮播多卡取离屏心最近,防点侧卡)
// ② H5 注入(仅在文本探测确认弹窗在屏时——纯视图命中也可能是弹幕恰为「抢」,
//    不放 JS 防误点)。
+ (BOOL)tapDiamondGrabButton {
    UIWindow *win = [FudaiScan keyWindow];
    if (win) {
        CGFloat W = win.bounds.size.width, H = win.bounds.size.height;
        CGPoint center = CGPointMake(W / 2, H / 2);
        // 弹窗卡片区约束(防弹幕列恰好单字「抢」被点开)
        __block UIView *exact = nil;
        __block CGFloat bestArea = CGFLOAT_MAX;
        [FudaiScan walkFrom:win block:^(UIView *view, NSInteger depth, BOOL *stop) {
            if (view.bounds.size.width < 8 || view.bounds.size.height < 8) return;
            NSString *text = [[FudaiScan textOfView:view]
                stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (![text isEqualToString:@"抢"]) return;
            CGRect f = [view convertRect:view.bounds toView:nil];
            CGPoint c = CGPointMake(CGRectGetMidX(f), CGRectGetMidY(f));
            // 09:32 实测修正:「抢」必须落在弹窗卡片区(水平居中 ±22% 宽、
            // 垂直 22%~80% 屏高)。弹幕列在屏幕左半且可能恰好是单字「抢」,
            // 无约束会把弹幕点开(弹出资料卡 = 用户看到的"乱点评论区")。
            if (fabs(c.x - center.x) > W * 0.22) return;
            if (c.y < H * 0.22 || c.y > H * 0.80) return;
            // 10:44 实测修正:a11y「抢」常挂在整块 UILynxView 容器上,取"离中心最近"
            // 会选中容器,合成触摸点容器中心落不进按钮热区,Lynx 收到也不响应。
            // 改选**面积最小**的候选(真正的按钮节点)。
            CGFloat area = f.size.width * f.size.height;
            if (area < bestArea) { bestArea = area; exact = view; }
        }];
        if (exact) {
            // 19:49 实测(合成触摸对弹窗「抢」零响应):v3 坐标派发依然打不进 Lynx
            // JS 命中测试。挂件能开是因为我们直调了 onTapped——弹窗的「抢」同样是
            // Lynx 组件,若它自身/祖先(LynxBaseView 族)响应 onTapped,直接调语义
            // 动作,彻底绕过触摸命中。
            SEL tappedSel = NSSelectorFromString(@"onTapped");
            UIView *probe = exact;
            for (NSInteger i = 0; i < 6 && probe; i++) {
                if ([probe respondsToSelector:tappedSel]) {
                    FuLog(@"直调 Lynx 抢视图 onTapped(%@,经 %d 层)",
                          NSStringFromClass([probe class]), (int)i);
                    ((void (*)(id, SEL))objc_msgSend)(probe, tappedSel);
                    return YES;
                }
                probe = probe.superview;
            }
            // 关键:按「抢」候选的屏幕坐标中心,从窗口 hitTest 命中真实视图再
            // 合成触摸。FuSynthesizeTap 的 _locationInWindow 是 Lynx JS 命中测试的
            // 唯一依据——直接 tap 视图会把它设为 _view,坐标却是容器中心,JS 收到
            // 的落点错位(10:44 连点 8 次「成功」弹窗纹丝不动的根因)。
            CGRect f = [exact convertRect:exact.bounds toView:nil];
            CGPoint c = CGPointMake(CGRectGetMidX(f), CGRectGetMidY(f));
            BOOL ok = [FudaiScan tapScreenPoint:c];
            FuLog(@"红包弹窗点「抢」%@(%@ %.0f×%.0f @ %@)",
                  ok ? @"已派发" : @"失败",
                  NSStringFromClass([exact class]),
                  f.size.width, f.size.height, NSStringFromCGPoint(c));
            return ok;
        }
        // 视图树没有「抢」文本时:枚举无障碍元素(Lynx JS 节点常只暴露 a11y 且各带
        // 真实 frame),同样走屏幕坐标 hitTest,并在弹窗区域约束内防弹幕误触。
        __block NSValue *a11yPoint = nil;
        NSMutableString *dump = [NSMutableString string];
        [FudaiScan walkFrom:win block:^(UIView *view, NSInteger depth, BOOL *stop) {
            NSArray *els = view.accessibilityElements;
            if (!els.count) return;
            for (id el in els) {
                NSString *label = [(id)el accessibilityLabel] ?: @"";
                if (![label isEqualToString:@"抢"]) continue;
                CGRect f = [(id)el accessibilityFrame];
                CGPoint c = CGPointMake(CGRectGetMidX(f), CGRectGetMidY(f));
                if (fabs(c.x - center.x) > W * 0.22) continue;
                if (c.y < H * 0.22 || c.y > H * 0.80) continue;
                a11yPoint = [NSValue valueWithCGPoint:c];
                [dump appendFormat:@"%@(%.0f,%.0f) ", NSStringFromClass([(id)el class]), c.x, c.y];
                *stop = YES;
                return;
            }
        }];
        if (a11yPoint) {
            BOOL ok = [FudaiScan tapScreenPoint:[a11yPoint CGPointValue]];
            FuLog(@"红包弹窗a11y点「抢」%@:%@", ok ? @"已派发" : @"失败", dump);
            return ok;
        }
    }
    if ([self diamondGrabPanelShowing] &&
        [FudaiScan tapJoinButtonViaJS:@[@"抢", @"打开红包", @"拆红包"]]) {
        FuLog(@"红包弹窗点「抢」:H5 注入已派发");
        return YES;
    }
    return NO;
}

// 条件红包点「抢」后的确认框(需送人气票,可能有「确认发送」一步)
+ (BOOL)tapDiamondGrabConfirm {
    return [FudaiScan tapFirstMatching:@[@"确认发送", @"送1枚人气票", @"确认", @"确定"]];
}

// 关闭红包弹窗。09:32 实测根因:tapFirstMatching(@「关闭」)的无障碍兜底命中了
// 左下角评论区元素(667pt 屏 y=622 正是底部评论输入条),把评论区点开——用户看到
// 「不抢红包,反而动评论区」。重写:
//   ① 锚定弹窗「抢」按钮,只在卡片区(同列 ±60pt、竖向 ±260pt)找小尺寸
//      「关闭/close」标签视图直接点;
//   ② 找不到 → 点「抢」上方 90pt 的遮罩区(卡片外,标准点外关闭);
//   ③ 绝不做全局无障碍兜底;2s 节流(引擎 0.5s 一拍会反复调)。
+ (BOOL)closeDiamondGrabPopup {
    static NSDate *lastCloseAt = nil;
    NSDate *now = [NSDate date];
    if (lastCloseAt && [now timeIntervalSinceDate:lastCloseAt] < 2.0) return NO;
    // 锚点:弹窗卡片的「抢」按钮(区域约束与 tapDiamondGrabButton 一致)
    UIWindow *win = [FudaiScan keyWindow];
    if (!win) return NO;
    CGFloat W = win.bounds.size.width, H = win.bounds.size.height;
    __block UIView *grab = nil;
    [FudaiScan walkFrom:win block:^(UIView *view, NSInteger depth, BOOL *stop) {
        if (view.bounds.size.width < 8 || view.bounds.size.height < 8) return;
        NSString *text = [[FudaiScan textOfView:view]
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (![text isEqualToString:@"抢"]) return;
        CGRect f = [view convertRect:view.bounds toView:nil];
        CGPoint c = CGPointMake(CGRectGetMidX(f), CGRectGetMidY(f));
        if (fabs(c.x - W / 2) > W * 0.22) return;
        if (c.y < H * 0.22 || c.y > H * 0.80) return;
        grab = view;
        *stop = YES;
    }];
    if (!grab) return NO;   // 弹窗不在屏(锚点缺失),绝不盲点——防误触评论区
    lastCloseAt = now;
    CGRect gf = [grab convertRect:grab.bounds toView:nil];
    CGFloat gcx = CGRectGetMidX(gf), gcy = CGRectGetMidY(gf);
    __block UIView *closeBtn = nil;
    [FudaiScan walkFrom:win block:^(UIView *view, NSInteger depth, BOOL *stop) {
        CGFloat w = view.bounds.size.width, h = view.bounds.size.height;
        if (w < 8 || w > 80 || h < 8 || h > 80) return;
        NSString *text = [[FudaiScan textOfView:view]
            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        BOOL isClose = [text caseInsensitiveCompare:@"关闭"] == NSOrderedSame ||
                       [text caseInsensitiveCompare:@"close"] == NSOrderedSame;
        if (!isClose) return;
        CGRect f = [view convertRect:view.bounds toView:nil];
        CGPoint c = CGPointMake(CGRectGetMidX(f), CGRectGetMidY(f));
        if (fabs(c.x - gcx) > 60) return;
        if (fabs(c.y - gcy) > 260) return;
        closeBtn = view;
        *stop = YES;
    }];
    if (closeBtn && [FudaiScan tap:closeBtn]) {
        FuLog(@"已点红包弹窗关闭按钮");
        return YES;
    }
    // 兜底:点「抢」上方 90pt 遮罩(卡片外,标准点外关闭;不落在任何列表/输入条上)
    CGPoint mask = CGPointMake(gcx, MAX(64.0, gf.origin.y - 90.0));
    FuLog(@"红包弹窗点卡片外遮罩关闭");
    return [FudaiScan tapScreenPoint:mask];
}

// 红包模型直读(IDA 缓存实锤):HTSRedEnvelopeStore 上
//   currentShowingSmallRedEnvelope(0x2268cf24)/currentShowingRedEnvelope/
//   commingSmallRedEnvelope —— 当前在屏/即将上屏的红包模型,boxId 应在其中;
//   p_dealWithRedEnvelopResult: —— 领取结果处理。
// 每房 dump 一次,确认模型字段后即可绕 UI 直调领取 API(原生直抢最后一块拼图)。
+ (NSString *)v2RedEnvelopeModelDump {
    NSMutableString *out = [NSMutableString string];
    // hook 捕获的绑定模型(挂件 setRedEnvelope:;20:04 IDA 实锤 bindWith: 必经)
    id bound = [FudaiScan currentBoundRedEnvelopeModel];
    if (bound) {
        [out appendFormat:@"bound<%@>={", NSStringFromClass([bound class])];
        BOOL first = YES;
        for (NSString *k in @[@"boxId", @"envelopeId", @"envelope_id", @"boxStatus",
                              @"status", @"type", @"reqType", @"diamondCount",
                              @"diamond_count", @"totalDiamond", @"remainTime",
                              @"redpacketId", @"Id"]) {
            @try {
                id v = [bound valueForKey:k];
                if (v) {
                    [out appendFormat:@"%@%@=%@", first ? @"" : @" ", k, v];
                    first = NO;
                }
            } @catch (NSException *e) { }
        }
        [out appendString:@"}\n"];
    }
    for (id store in [FudaiScan registeredRedEnvelopeStores]) {
        [out appendFormat:@"<%@> ", NSStringFromClass([store class])];
        for (NSString *sel in @[@"currentShowingSmallRedEnvelope", @"currentShowingRedEnvelope",
                                @"commingSmallRedEnvelope"]) {
            SEL s = NSSelectorFromString(sel);
            if (![store respondsToSelector:s]) continue;
            id model = ((id (*)(id, SEL))objc_msgSend)(store, s);
            if (!model) { [out appendFormat:@"%@=nil; ", sel]; continue; }
            [out appendFormat:@"%@<%@>={", sel, NSStringFromClass([model class])];
            BOOL first = YES;
            for (NSString *k in @[@"boxId", @"envelopeId", @"envelope_id", @"boxStatus",
                                  @"status", @"type", @"reqType", @"diamondCount",
                                  @"diamond_count", @"totalDiamond", @"remainTime",
                                  @"redpacketId", @"Id"]) {
                @try {
                    id v = [model valueForKey:k];
                    if (v) {
                        [out appendFormat:@"%@%@=%@", first ? @"" : @" ", k, v];
                        first = NO;
                    }
                } @catch (NSException *e) { }
            }
            [out appendString:@"} "];
        }
        [out appendString:@"\n"];
    }
    NSString *res = [out stringByTrimmingCharactersInSet:
                     [NSCharacterSet whitespaceAndNewlineCharacterSet]];
    return res.length ? res : nil;
}

// 红包 Fragment 持有的挂件视图(12-03 IDA 实锤):
//   fragment.smallRedEnvelopeView(0x228d2e68)—— 挂件原生视图,可能是
//   HTSSmallRedEnvelopeView(原生,envelopeBtn 属性)或 IESLiveRedEnvelopeLynxView
//   (Lynx,类链 LynxBaseView.onTapped 0x228d379c 是点击处理器,转发 self.action)。
// 返回挂件视图 + 标记最佳动作(1=onTapped 直调 2=envelopeBtn 点按 3=合成触摸)
+ (UIView *)redEnvelopeFragmentPendantView:(NSInteger *)outAction {
    id frag = [FudaiScan currentRedEnvelopeFragment];
    if (!frag) return nil;
    @try {
        SEL sel = NSSelectorFromString(@"smallRedEnvelopeView");
        if (![frag respondsToSelector:sel]) return nil;
        UIView *v = ((UIView * (*)(id, SEL))objc_msgSend)(frag, sel);
        if (!v) return nil;
        SEL tapped = NSSelectorFromString(@"onTapped");
        if ([v respondsToSelector:tapped]) { if (outAction) *outAction = 1; return v; }
        SEL btn = NSSelectorFromString(@"envelopeBtn");
        if ([v respondsToSelector:btn]) {
            UIView *b = ((UIView * (*)(id, SEL))objc_msgSend)(v, btn);
            if (b) { if (outAction) *outAction = 2; return b; }
        }
        if (outAction) *outAction = 3;
        return v;
    } @catch (NSException *e) { return nil; }
}

// 屏上全部红包挂件候选(一房多红包轮换,16:23 实测一房 3 个红包:旧逻辑只点
// 第一个,发现是人气红包就关弹窗+8s 封印,之后还是点同一个——2/3 号免费红包
// 永远轮不到)。来源:
//   ① 类名含 RedEnvelope 且响应 onTapped(Lynx 挂件 IESLiveRedEnvelopeLynxView /
//      原生 HTSSmallRedEnvelopeView)
//   ② 文本挂件(精确「红包」或「价值…钻」小尺寸视图)
// 过滤:可见、10~200pt、屏幕上部 0.30H(挂件实测 y≈147≈0.18H;弹窗卡片区在屏中
// 下部,不会混入);祖先已在集合中的子视图跳过(防同一挂件按父子重复计数)。
// 返回按(y,x)排序,轮换顺序与屏面从上到下、从左到右一致。
+ (NSArray *)v2RedEnvelopePendantViews {
    UIWindow *win = [FudaiScan keyWindow];
    if (!win) return nil;
    CGFloat yLimit = win.bounds.size.height * 0.30;
    NSMutableOrderedSet *seen = [NSMutableOrderedSet orderedSet];
    SEL tappedSel = NSSelectorFromString(@"onTapped");
    [FudaiScan walkFrom:win block:^(UIView *view, NSInteger depth, BOOL *stop) {
        if (view.hidden || view.alpha < 0.05) return;
        CGFloat w = view.bounds.size.width, h = view.bounds.size.height;
        if (w < 10 || w > 200 || h < 10 || h > 200) return;
        CGPoint origin = [view convertPoint:view.bounds.origin toView:nil];
        if (origin.y > yLimit) return;
        BOOL isRed = [NSStringFromClass([view class])
            rangeOfString:@"RedEnvelope"].location != NSNotFound;
        BOOL hit = (isRed && [view respondsToSelector:tappedSel]);
        if (!hit) {
            NSString *text = [[FudaiScan textOfView:view]
                stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (!text.length || text.length > 24) return;
            hit = [text isEqualToString:@"红包"] ||
                  ([text rangeOfString:@"价值"].location != NSNotFound &&
                   [text rangeOfString:@"钻"].location != NSNotFound);
        }
        if (!hit) return;
        for (UIView *s in seen) {
            if ([view isDescendantOfView:s]) return;   // 祖先已计,防重复
        }
        [seen addObject:view];
    }];
    return [seen.array sortedArrayUsingComparator:^NSComparisonResult(UIView *a, UIView *b) {
        CGPoint pa = [a convertPoint:a.bounds.origin toView:nil];
        CGPoint pb = [b convertPoint:b.bounds.origin toView:nil];
        if (pa.y != pb.y) return pa.y < pb.y ? NSOrderedAscending : NSOrderedDescending;
        return pa.x < pb.x ? NSOrderedAscending :
               (pa.x > pb.x ? NSOrderedDescending : NSOrderedSame);
    }];
}

+ (NSInteger)v2RedEnvelopePendantCount {
    return [self v2RedEnvelopePendantViews].count;
}

// 打开第 index 个红包挂件(0 起,轮换入口)。直调 onTapped 优先(真人点击等价,
// 合成触摸对 Lynx 热区不可靠),合成触摸兜底。1.5s 节流(引擎 0.24s 一拍,连点
// 会把刚起的弹窗 toggle 掉)。
+ (BOOL)v2OpenRedpackPendant:(NSInteger)index {
    static NSDate *lastOpenAt = nil;
    NSDate *now = [NSDate date];
    if (lastOpenAt && [now timeIntervalSinceDate:lastOpenAt] < 1.5) return NO;
    NSArray *views = [self v2RedEnvelopePendantViews];
    if (index < 0 || index >= (NSInteger)views.count) return NO;
    UIView *v = views[index];
    CGPoint origin = [v convertPoint:v.bounds.origin toView:nil];
    SEL tapped = NSSelectorFromString(@"onTapped");
    if ([v respondsToSelector:tapped]) {
        ((void (*)(id, SEL))objc_msgSend)(v, tapped);
        FuLog(@"点第 %ld 个红包挂件 onTapped(%@ @ %.0f,%.0f)",
              (long)index + 1, v.class, origin.x, origin.y);
    } else if ([FudaiScan tap:v]) {
        FuLog(@"点第 %ld 个红包挂件(合成触摸 %@ @ %.0f,%.0f)",
              (long)index + 1, v.class, origin.x, origin.y);
    } else {
        return NO;
    }
    lastOpenAt = now;
    return YES;
}

// 打开红包弹窗(1.2s 节流:引擎 0.5s 一拍,连点会重复发起路由)。
// 优先级(12-03 IDA 实锤后重排):
//   ① 原生钻石红包按钮(hook Pineapple 命中时)
//   ② Fragment 挂件 onTapped/envelopeBtn 直调 —— 真人点击等价,合成触摸对 Lynx
//      视图命中不可靠(09:32 实测点 5 次弹窗起不来,直调后弹窗必开)
//   ③ 视图树找 Lynx 挂件实例直调 onTapped(hook 未登记时的兜底)
//   ④ 文本定位挂件合成触摸(最终兜底)
// 弹窗已开(envelopeShowing=官方在屏标志)时不点挂件,防 toggle 把弹窗关掉。
+ (BOOL)v2OpenDiamondRedpack {
    static NSDate *lastOpenAt = nil;
    NSDate *now = [NSDate date];
    if (lastOpenAt && [now timeIntervalSinceDate:lastOpenAt] < 1.2) return NO;
    UIView *nativeBtn = [self v2RedpackNativeButton];
    if (nativeBtn && [FudaiScan tap:nativeBtn]) {
        lastOpenAt = now;
        return YES;
    }
    // Fragment 的弹窗在屏标志:已开就不再点挂件(Lynx 弹窗标题可能是图片,
    // 文本探测不到时会误判未开而重按挂件,把弹窗 toggle 掉)
    @try {
        id frag = [FudaiScan currentRedEnvelopeFragment];
        if (frag) {
            SEL esSel = NSSelectorFromString(@"envelopeShowing");
            if ([frag respondsToSelector:esSel] &&
                ((BOOL (*)(id, SEL))objc_msgSend)(frag, esSel)) {
                return NO;   // 弹窗已在屏,交给点「抢」通道
            }
        }
    } @catch (NSException *e) { }
    NSInteger action = 0;
    UIView *fragPendant = [self redEnvelopeFragmentPendantView:&action];
    if (fragPendant && action == 1) {
        ((void (*)(id, SEL))objc_msgSend)(fragPendant, NSSelectorFromString(@"onTapped"));
        FuLog(@"直调红包挂件 onTapped(%@)", fragPendant.class);
        lastOpenAt = now;
        return YES;
    }
    if (fragPendant && action == 2 && [FudaiScan tap:fragPendant]) {
        FuLog(@"点红包挂件 envelopeBtn(%@)", fragPendant.class);
        lastOpenAt = now;
        return YES;
    }
    // ③ 视图树找 Lynx 挂件(hook 未登记时)。匹配两类:IESLiveRedEnvelopeLynxBaseView
    //    子类,或类名含 RedEnvelope 且响应 onTapped 的视图(10:44 日志:挂件类是
    //    IESLiveRedEnvelopeLynxView,是否继承 BaseView 未知,双保险)。
    UIWindow *win = [FudaiScan keyWindow];
    if (win) {
        Class lynxBase = objc_getClass("IESLiveRedEnvelopeLynxBaseView");
        SEL tappedSel = NSSelectorFromString(@"onTapped");
        __block UIView *lynxPendant = nil;
        [FudaiScan walkFrom:win block:^(UIView *view, NSInteger depth, BOOL *stop) {
            BOOL isBase = lynxBase && [view isKindOfClass:lynxBase];
            NSString *cn = NSStringFromClass([view class]);
            BOOL isRed = [cn rangeOfString:@"RedEnvelope"].location != NSNotFound;
            if ((isBase || isRed) && [view respondsToSelector:tappedSel]) {
                lynxPendant = view;
                *stop = YES;
            }
        }];
        if (lynxPendant) {
            ((void (*)(id, SEL))objc_msgSend)(lynxPendant, tappedSel);
            FuLog(@"直调 Lynx 红包挂件 onTapped(%@)", lynxPendant.class);
            lastOpenAt = now;
            return YES;
        }
    }
    // ④ 文本定位挂件合成触摸(最终兜底)
    if (fragPendant && [FudaiScan tap:fragPendant]) {
        FuLog(@"合成触摸点红包挂件(%@)", fragPendant.class);
        lastOpenAt = now;
        return YES;
    }
    UIView *pendant = [self diamondPendantView];
    if (pendant && [FudaiScan tap:pendant]) {
        FuLog(@"点红包挂件,等弹窗出现后点「抢」");
        lastOpenAt = now;
        return YES;
    }
    return [FudaiScan tapFirstMatching:@[@"钻石红包", @"钻石福袋", @"领钻石", @"免费钻石"]];
}

+ (BOOL)v2OpenLotteryPanel {
    if ([FudaiScan lotteryPanelShowing]) return YES;
    // 面板展开是异步的(hybrid.view 上屏 + H5 加载需要时间)。引擎每 0.24s 一拍,
    // 若每拍都点浮球/直调,会在面板渲染完成前反复 toggle,把刚打开的面板又关掉。
    // 统一节流 1.5s:发起一次打开动作后,给面板足够时间渲染,再由 lotteryPanelShowing
    // 判定是否真的展开;展开后 tapJoinButtonViaJS 才会注入 JS 点「参与福袋」。
    static NSDate *lastOpenAt = nil;
    NSDate *now = [NSDate date];
    if (lastOpenAt && [now timeIntervalSinceDate:lastOpenAt] < 1.5) return NO;
    lastOpenAt = now;

    // lotteryItemClick 是最可靠的打开入口,且是 toggle 型。无论它这次是否真的发起
    // (冷却期会返回 NO),都直接返回,不再叠加点浮球/文本——否则两个 toggle 叠加
    // 会把刚打开的面板又关掉。下一拍(1.5s 后)由 lotteryPanelShowing 确认是否展开。
    // 直调的「本轮次数上限」在 FudaiScan.invokeFragmentLotteryItemClick 内管控,
    // 防止 14:13 那种 hybrid.view 恒 NO 导致每 1.5s toggle 一次、刷 60+ 次的死循环。
    return [FudaiScan invokeFragmentLotteryItemClick];
}

+ (BOOL)v2JoinLottery {
    BOOL ok = [FudaiScan tapJoinButtonViaJS:FuV2JoinKeys()];
    if (!ok) ok = [FudaiScan tapJoinButtonAtPanelBottom];
    if (!ok) ok = [FudaiScan tapJoinButtonMatching:FuV2JoinKeys() minYRatio:0.35];
    // 关键:Lynx 自绘面板里上面三种 UI 兜底候选恒 0,但 H5 注入其实已真实点中
    // 「参与福袋」(日志 clicked:参与福袋)——只是 tapJoinButtonViaJS 异步返回 NO。
    // 用打点标记确认,避免引擎误判失败空转几十秒、错过参与时间窗。
    if (!ok) ok = [FudaiScan joinClickedRecently];
    return ok;
}

+ (BOOL)v2FollowAnchor {
    return [FudaiScan tapFollowButtonForLottery];
}

+ (BOOL)v2ShareRoom {
    // 只点开分享入口:真正"分享给谁"涉及外部 App 授权,默认开关关闭,
    // 由用户明确打开后再走到这里,分享面板的第一选择仍需人工确认。
    return [FudaiScan tapFirstMatching:@[@"分享直播间", @"分享", @"分享给好友"]];
}

+ (BOOL)v2JoinFansClub {
    BOOL ok = [FudaiScan tapFirstMatching:@[@"加入粉丝团", @"加入粉丝", @"开通粉丝团"]];
    if (ok) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [FudaiScan tapFirstMatching:@[@"确认加入", @"立即加入", @"确认开通", @"确认"]];
        });
    }
    return ok;
}

/// 原生红包按钮(已 hook 登记的元素里找还在窗口上的)
+ (UIView *)v2RedpackNativeButton {
    @synchronized (sRedpackElements ?: [NSNull null]) {
        for (id e in sRedpackElements) {
            @try {
                UIView *btn = [e valueForKey:@"redPacketButton"];
                if ([btn isKindOfClass:[UIView class]] && !btn.hidden && btn.window) return btn;
            } @catch (NSException *ex) { }
        }
    }
    return nil;
}

@end
