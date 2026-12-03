//
//  FudaiScan.m
//

#import "FudaiScan.h"
#import <objc/runtime.h>
#import <objc/message.h>
#import <WebKit/WebKit.h>

static const NSInteger kMaxWalkNodes = 8000;
static const NSInteger kMaxWalkDepth = 60;

// H5 注入真实点中「参与福袋」的时刻(异步 JS 回调打点),引擎据此确认参与成功。
static NSDate *sJoinClickedAt = nil;
// JS 探测最后一次看到福袋面板特征文本的时刻。lotteryPanelShowing 的 hybrid.view
// 判定在该版本上不可靠(面板真实开着也返回 NO),用 JS 探测结果做 4s 兜底,
// 防 lotteryItemClick 每 1.5s toggle 一次把面板开了又关(14:33 实测)。
static NSDate *sPanelSeenAt = nil;

// 本轮 lotteryItemClick(toggle) 直调次数,进房/新一轮清零,防面板反复开关死循环。
static NSInteger sLotteryOpenAttempts = 0;

const NSInteger FudaiUITagMin = 209530;
const NSInteger FudaiUITagMax = 209539;

BOOL FuIsOwnChrome(UIView *view) {
    return view.tag >= FudaiUITagMin && view.tag <= FudaiUITagMax;
}

@interface FudaiScan (Private)
+ (void)walkFrom:(UIView *)root block:(void (^)(UIView *view, NSInteger depth, BOOL *stop))block;
+ (BOOL)matches:(NSString *)text keywords:(NSArray<NSString *> *)keywords;
+ (NSArray<UIView *> *)editableViews;
+ (UIButton *)findSendControl;
+ (BOOL)tap:(UIView *)view atPoint:(CGPoint)point;
+ (NSArray<UIView *> *)rankCandidates:(NSArray<UIView *> *)candidates;
+ (NSInteger)scoreOfCandidate:(UIView *)v screenH:(CGFloat)H;
+ (BOOL)tapAccessibilityElementMatching:(NSArray<NSString *> *)keywords;
+ (BOOL)tapA11yElementMatching:(NSArray<NSString *> *)keywords minYRatio:(CGFloat)minYRatio;
+ (BOOL)tapJoinButtonAtPanelBottom;
+ (BOOL)tapScreenPoint:(CGPoint)screenPoint;
+ (BOOL)tapFirstViewOfClassNameHint:(NSString *)hint;
+ (NSString *)accessibilityTextsJoinedLimit:(NSInteger)limit;
// 0.7.23:H5 DOM 直点(WKWebView JS 注入)与诊断
+ (NSArray<WKWebView *> *)fuPanelWebViews;
+ (void)evalJSInPanelWebViews:(NSString *)js completion:(void (^)(NSString *desc, id result))done;
+ (BOOL)tapJoinButtonViaJS:(NSArray<NSString *> *)keywords;
+ (void)dismissLotteryResultPopupViaJS;
+ (void)dismissLotteryResultPopupForce:(void (^)(BOOL clicked))done;
+ (void)dismissLotteryPopupExec:(void (^)(BOOL clicked))done;
+ (void)dumpPanelDomOnce;
+ (BOOL)lotteryPanelShowing;
// 0.7.25 多条件福袋
+ (NSArray *)currentLotteryConditions;
+ (NSString *)lotteryUnhandledConditionText;
+ (BOOL)lotteryHasFollowCondition;
+ (BOOL)tapFollowButtonForLottery;
@end

#pragma mark - 文本提取

// 抖音把一堆容器类的类名塞进 accessibilityLabel(Layer/Container/View/Node 等),
// 这些不是口令也不是可见文案,会污染文本采集与诊断。按后缀 + 无中文判定剔除。
static BOOL FuIsContainerNoise(NSString *text) {
    if (text.length < 4 || text.length > 40) return NO;
    // 含中文的一律保留(口令可能是中文)
    for (NSInteger i = 0; i < (NSInteger)text.length; i++) {
        if ([text characterAtIndex:i] > 127) return NO;
    }
    NSArray *suffixes = @[@"Layer", @"Container", @"View", @"Node", @"Wrapper", @"View_ctrl",
                          @"view", @"layer", @"container"];
    for (NSString *s in suffixes) {
        if ([text hasSuffix:s]) return YES;
    }
    return NO;
}

@implementation FudaiScan

// 弹幕口令推断是否放行(由引擎按配置开关同步,默认 NO=关)
static BOOL fuDanmakuInferAllowed = NO;
+ (void)setDanmakuInferAllowed:(BOOL)allowed { fuDanmakuInferAllowed = allowed; }
+ (BOOL)danmakuInferAllowed { return fuDanmakuInferAllowed; }

+ (NSString *)textOfView:(UIView *)view {
    if (!view) return nil;
    NSString *text = nil;
    if ([view isKindOfClass:[UILabel class]]) {
        text = ((UILabel *)view).text;
    } else if ([view isKindOfClass:[UIButton class]]) {
        UIButton *btn = (UIButton *)view;
        text = [btn titleForState:UIControlStateNormal];
        if (!text.length) text = btn.currentTitle;
    } else if ([view isKindOfClass:[UITextField class]]) {
        UITextField *field = (UITextField *)view;
        text = field.text.length ? field.text : field.placeholder;
    } else if ([view isKindOfClass:[UITextView class]]) {
        text = ((UITextView *)view).text;
    }
    if (!text.length) {
        NSString *label = view.accessibilityLabel;
        if ([label isKindOfClass:[NSString class]] && label.length) text = label;
    }
    return text.length ? text : nil;
}

#pragma mark - 遍历

+ (void)walkFrom:(UIView *)root block:(void (^)(UIView *view, NSInteger depth, BOOL *stop))block {
    if (!root || !block) return;
    if (FuIsOwnChrome(root)) return;
    NSMutableArray<NSArray *> *stack = [NSMutableArray array];
    [stack addObject:@[root, @0]];
    NSInteger visited = 0;
    BOOL stop = NO;
    while (stack.count) {
        NSArray *item = stack.lastObject;
        [stack removeLastObject];
        UIView *view = item[0];
        NSInteger depth = [item[1] integerValue];
        visited += 1;
        if (visited > kMaxWalkNodes || stop) break;
        block(view, depth, &stop);
        if (stop) break;
        if (depth >= kMaxWalkDepth) continue;
        NSArray<UIView *> *subviews = view.subviews;
        for (NSInteger i = (NSInteger)subviews.count - 1; i >= 0; i--) {
            UIView *sub = subviews[(NSUInteger)i];
            if (sub.hidden || sub.alpha < 0.01) continue;
            if (FuIsOwnChrome(sub)) continue;   // 插件面板/悬浮球/横幅整棵跳过
            [stack addObject:@[sub, @(depth + 1)]];
        }
    }
}

+ (BOOL)matches:(NSString *)text keywords:(NSArray<NSString *> *)keywords {
    if (!text.length || !keywords.count) return NO;
    for (NSString *key in keywords) {
        if (!key.length) continue;
        if ([text rangeOfString:key options:NSCaseInsensitiveSearch].location != NSNotFound) return YES;
    }
    return NO;
}

#pragma mark - 环境

+ (UIWindow *)keyWindow {
    UIApplication *app = [UIApplication sharedApplication];
    UIWindow *fallback = nil;
    for (UIWindow *win in app.windows) {
        if (!win.isHidden && win.alpha > 0.01) {
            if (win.isKeyWindow) return win;
            if (!fallback) fallback = win;
        }
    }
    if (fallback) return fallback;
    if (@available(iOS 13.0, *)) {
        for (UIScene *scene in app.connectedScenes) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *win in ((UIWindowScene *)scene).windows) {
                if (win.isKeyWindow) return win;
            }
        }
    }
    return app.windows.firstObject;
}

+ (UIViewController *)topViewController {
    UIViewController *vc = [self keyWindow].rootViewController;
    NSInteger guard = 0;
    while (vc && guard < 20) {
        guard += 1;
        if (vc.presentedViewController && !vc.presentedViewController.isBeingDismissed) {
            vc = vc.presentedViewController;
            continue;
        }
        if ([vc isKindOfClass:[UINavigationController class]]) {
            UIViewController *top = ((UINavigationController *)vc).topViewController;
            if (top) { vc = top; continue; }
        }
        if ([vc isKindOfClass:[UITabBarController class]]) {
            UIViewController *sel = ((UITabBarController *)vc).selectedViewController;
            if (sel) { vc = sel; continue; }
        }
        if ([vc isKindOfClass:[UISplitViewController class]]) {
            UIViewController *last = ((UISplitViewController *)vc).viewControllers.lastObject;
            if (last) { vc = last; continue; }
        }
        break;
    }
    // 我们的面板/横幅不算页面:面板开着时 topVC 仍要指向直播间,
    // 否则 looksLikeLiveRoom 误判「离开直播间」,引擎跟着停(实测诊断:类名链变成 FuPanelVC…)
    while (vc && [NSStringFromClass([vc class]) rangeOfString:@"FuPanelVC"].location != NSNotFound) {
        vc = vc.presentingViewController;
    }
    return vc;
}

+ (NSString *)topViewControllerClassChain {
    UIViewController *vc = [self topViewController];
    if (!vc) return @"?";
    NSMutableArray<NSString *> *chain = [NSMutableArray array];
    Class cls = [vc class];
    for (NSInteger i = 0; i < 4 && cls; i++) {
        [chain addObject:NSStringFromClass(cls)];
        cls = class_getSuperclass(cls);
    }
    return [chain componentsJoinedByString:@" < "];
}

// 福袋 Fragment 登记表(Tweak.x hook componentMount 登记/componentUnmount 清理)。
// 前置声明:looksLikeLiveRoom 用「Fragment 还活着」作为直播间的铁证——
// 16:30 实测福袋 H5 面板全屏打开瞬间,topVC 链短暂不含 Live/Room/HTS 关键词,
// 误判「不在直播间」→ 引擎离开房间 → 开奖等待作废 + 同一福袋重复发口令。
static NSMutableArray *sLotteryFragments = nil;

// 直播间红包 Fragment 登记(Tweak.x hook IESLiveRedEnvelopeFragment,12-03 IDA 实锤)。
// IESLiveRedEnvelopeFragment 持有:
//   smallRedEnvelopeView —— 挂件原生视图(其类链上 LynxBaseView.onTapped 是点击处理器,
//                           直调 = 真人点击,09:32 实测合成触摸点挂件弹窗起不来)
//   envelopeShowing      —— 大红包弹窗在屏标志,比文本探测可靠
static NSMutableArray *sRedEnvelopeFragments = nil;

// 红包 Store 登记(Tweak.x hook HTSRedEnvelopeStore)。IDA 实锤(129 方法):
//   currentShowingRedEnvelope —— 当前展示的红包模型(boxId 在里面)
//   requestReceiveWithBoxIds:result:count:reqType: —— 原生领取网络 API
//   closeRedEnvelopeView —— 关弹窗回调
// hook requestReceiveWithBoxIds 打点后,用户手动抢一次即可看到真实参数,
// 为后续原生直抢(绕过 Lynx 触摸)铺路。
static NSMutableArray *sRedEnvelopeStores = nil;

+ (void)noteRedEnvelopeStore:(id)store {
    if (!store) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ sRedEnvelopeStores = [NSMutableArray array]; });
    @try {
        if (![store isKindOfClass:objc_getClass("HTSRedEnvelopeStore")]) return;
        if (![sRedEnvelopeStores containsObject:store]) {
            [sRedEnvelopeStores insertObject:store atIndex:0];   // 最新的排最前
            if (sRedEnvelopeStores.count > 4) [sRedEnvelopeStores removeLastObject];
            FuLog(@"已登记红包Store实例(共 %lu 个)", (unsigned long)sRedEnvelopeStores.count);
        }
    } @catch (NSException *e) { }
}

+ (void)forgetRedEnvelopeStore:(id)store {
    @try { [sRedEnvelopeStores removeObject:store]; } @catch (NSException *e) { }
}

+ (id)currentRedEnvelopeStore {
    return [sRedEnvelopeStores ?: @[] firstObject];
}

// 红包网络 API 登记(Tweak.x hook IESLiveRevenuePlayRedEnvelopeAPIImpl)。
// 12-03 15:36 实测:用户手动抢一次红包,[领取请求](HTSRedEnvelopeStore.
// requestReceiveWithBoxIds)零输出——该路径未被调用。缓存实锤真正的领取
// 网络 API 是 requestLuckyBoxReceiveApiWithReqType:boxIds:completion:
// (LuckyBox 命名与挂件系统一致,同 fetchAllRedEnvelopesWithRoomId: 同类)。
// hook 打点后手动抢一次即可拿到真实 reqType/boxIds,为原生直抢铺路。
static NSMutableArray *sRedEnvelopeAPIs = nil;

+ (void)noteRedEnvelopeAPI:(id)api {
    if (!api) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ sRedEnvelopeAPIs = [NSMutableArray array]; });
    @try {
        if (![api isKindOfClass:objc_getClass("IESLiveRevenuePlayRedEnvelopeAPIImpl")]) return;
        if (![sRedEnvelopeAPIs containsObject:api]) {
            [sRedEnvelopeAPIs insertObject:api atIndex:0];   // 最新的排最前
            if (sRedEnvelopeAPIs.count > 4) [sRedEnvelopeAPIs removeLastObject];
            FuLog(@"已登记红包API实例(共 %lu 个)", (unsigned long)sRedEnvelopeAPIs.count);
        }
    } @catch (NSException *e) { }
}

+ (NSArray *)registeredRedEnvelopeAPIs {
    return [sRedEnvelopeAPIs ?: @[] copy];
}

+ (NSArray *)registeredRedEnvelopeStores {
    return [sRedEnvelopeStores ?: @[] copy];
}

#pragma mark - 红包原生领取链路:运行时惰性 hook + 自学习原生直抢

// 15:52 IDA 反编译实锤完整链路:
//   Lynx「抢」→ HTSRedEnvelopeStore.requestReceiveWithBoxIds:result:count:reqType:
//   → IESLiveRevenuePlayRedEnvelopeAPIImpl.requestLuckyBoxReceiveApiWithReqType:boxIds:completion:
//   → POST /luckybox/receive/(参数 box_id_str + req_type,响应模型 ReceiveLuckyBoxResponse)
// 参数类型均为反编译实锤(count/reqType 是整数,result/boxIds/completion 是对象)。
// Logos %hook 对 HTSRedEnvelopeStore 全程零输出(15:36 实测,疑 HTS framework
// 晚于 %ctor 加载导致类查找落空)→ 改运行时惰性 hook:引擎每拍 ensure,
// 两个类都加载成功后 hook 一次(别名选择器防重复 hook)。
// APIImpl 无 ivar 无状态 → 可直接 alloc/init 实例发起领取(原生直抢)。
// reqType 语义客户端侧未知 → 不猜:手动抢一次被 hook 观察到真实 reqType 后,
// 插件复用同一 reqType 原生直抢;未观察到前只走 UI 通道(点「抢」)。

static BOOL sRedEnvHookApplied = NO;
static NSInteger sRedEnvObservedReqType = -1;   // 手动抢观察到的 reqType(-1=未观察)
static NSString *sRedEnvObservedBoxIds = nil;   // 手动抢观察到的 boxIds 描述
static NSDate *sRedEnvObservedAt = nil;
static id sRedEnvBoundModel = nil;              // 挂件绑定的红包模型(20:04 IDA 实锤:
                                                // bindWith: 会 setRedEnvelope: + setStore:)

// 换 IMP 前先把原实现挂到别名选择器上;别名已存在=已 hook 过,跳过防叠加。
static BOOL FuHookMethod(Class cls, SEL sel, NSString *prefix, IMP newImp) {
    if (!cls || !sel || !newImp) return NO;
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return NO;
    SEL alias = NSSelectorFromString([NSString stringWithFormat:@"%@_%@",
                                      prefix, NSStringFromSelector(sel)]);
    if (class_getInstanceMethod(cls, alias)) return NO;   // 已 hook
    IMP orig = method_getImplementation(m);
    if (!class_addMethod(cls, alias, orig, method_getTypeEncoding(m))) return NO;
    method_setImplementation(m, newImp);
    return YES;
}

// 类型编码串只取类型字母(去掉帧长/偏移数字):"v32@0:8@16@24q32" → "v:@@@q"
// block 指针编码为 "@?"(@ 后跟 ?),归一成 "@":"v@:@?@Q" → "v:@@@Q"
static NSString *FuEncLetters(const char *enc) {
    if (!enc) return @"";
    NSMutableString *out = [NSMutableString string];
    for (const char *p = enc; *p; ++p) {
        char c = *p;
        if (c >= '0' && c <= '9') continue;
        [out appendFormat:@"%c", c];
    }
    [out replaceOccurrencesOfString:@"@?" withString:@"@"
                            options:0
                              range:NSMakeRange(0, out.length)];
    return out;
}

+ (void)ensureRedEnvelopeRuntimeHooks {
    if (sRedEnvHookApplied) return;
    Class storeCls = objc_getClass("HTSRedEnvelopeStore");
    Class apiCls = objc_getClass("IESLiveRevenuePlayRedEnvelopeAPIImpl");
    if (!storeCls || !apiCls) return;   // 未加载齐,下一拍再试(引擎 0.24s 一拍)

    // Store.componentMount → 登记 Store 实例(模型/队列的读取入口)
    IMP hMount = imp_implementationWithBlock(^(id self, SEL cmd) {
        [FudaiScan noteRedEnvelopeStore:self];
        ((void (*)(id, SEL))objc_msgSend)(self,
            NSSelectorFromString(@"fudai_orig_componentMount"));
    });
    BOOL a = FuHookMethod(storeCls, @selector(componentMount), @"fudai_orig", hMount);

    // Store.requestReceiveWithBoxIds:result:count:reqType: → 领取请求打点
    // (手动抢一次即拿到真实 reqType/boxIds,自学习的来源)
    IMP hReq = imp_implementationWithBlock(^(id self, SEL cmd, id boxIds, id result,
                                             long long count, long long reqType) {
        FuLog(@"[领取请求] boxIds=%@ count=%lld reqType=%lld result=%@",
              boxIds, count, reqType, result);
        sRedEnvObservedReqType = reqType;
        sRedEnvObservedBoxIds = [boxIds description];
        sRedEnvObservedAt = [NSDate date];
        ((void (*)(id, SEL, id, id, long long, long long))objc_msgSend)(self,
            NSSelectorFromString(@"fudai_orig_requestReceiveWithBoxIds:result:count:reqType:"),
            boxIds, result, count, reqType);
    });
    BOOL b = FuHookMethod(storeCls,
        NSSelectorFromString(@"requestReceiveWithBoxIds:result:count:reqType:"),
        @"fudai_orig", hReq);

    // Store.handleReceivedRedEnvelope:isByHand:message: → 红包到达(模型类名暴露)
    IMP hRecv = imp_implementationWithBlock(^(id self, SEL cmd, id envelope,
                                              BOOL byHand, id message) {
        FuLog(@"[红包到达] 模型=%@ isByHand=%d", NSStringFromClass([envelope class]), byHand);
        ((void (*)(id, SEL, id, BOOL, id))objc_msgSend)(self,
            NSSelectorFromString(@"fudai_orig_handleReceivedRedEnvelope:isByHand:message:"),
            envelope, byHand, message);
    });
    BOOL c = FuHookMethod(storeCls,
        NSSelectorFromString(@"handleReceivedRedEnvelope:isByHand:message:"),
        @"fudai_orig", hRecv);

    // API.fetchAllRedEnvelopesWithRoomId: → 登记实例 + roomId 打点
    IMP hFetch = imp_implementationWithBlock(^(id self, SEL cmd, id roomId) {
        [FudaiScan noteRedEnvelopeAPI:self];
        FuLog(@"[红包API] fetchAll roomId=%@", roomId);
        ((void (*)(id, SEL, id))objc_msgSend)(self,
            NSSelectorFromString(@"fudai_orig_fetchAllRedEnvelopesWithRoomId:"), roomId);
    });
    BOOL d = FuHookMethod(apiCls,
        NSSelectorFromString(@"fetchAllRedEnvelopesWithRoomId:"), @"fudai_orig", hFetch);

    // API.requestLuckyBoxReceiveApiWithReqType:boxIds:completion: → 真正发请求处
    IMP hApiRecv = imp_implementationWithBlock(^(id self, SEL cmd, long long reqType,
                                                 id boxIds, id completion) {
        FuLog(@"[领取API] reqType=%lld boxIds=%@", reqType, boxIds);
        if (sRedEnvObservedReqType < 0) {
            sRedEnvObservedReqType = reqType;
            sRedEnvObservedBoxIds = [boxIds description];
            sRedEnvObservedAt = [NSDate date];
        }
        ((void (*)(id, SEL, long long, id, id))objc_msgSend)(self,
            NSSelectorFromString(@"fudai_orig_requestLuckyBoxReceiveApiWithReqType:boxIds:completion:"),
            reqType, boxIds, completion);
    });
    BOOL e = FuHookMethod(apiCls,
        NSSelectorFromString(@"requestLuckyBoxReceiveApiWithReqType:boxIds:completion:"),
        @"fudai_orig", hApiRecv);

    // API.requestLuckyboxShortTouchApiWithRoomId: → 登记实例(兜底登记点)
    IMP hShort = imp_implementationWithBlock(^(id self, SEL cmd, id roomId) {
        [FudaiScan noteRedEnvelopeAPI:self];
        ((void (*)(id, SEL, id))objc_msgSend)(self,
            NSSelectorFromString(@"fudai_orig_requestLuckyboxShortTouchApiWithRoomId:"), roomId);
    });
    FuHookMethod(apiCls,
        NSSelectorFromString(@"requestLuckyboxShortTouchApiWithRoomId:"),
        @"fudai_orig", hShort);

    // Store.p_dealWithRedEnvelopResult:now:nativeTimeInterval:(0x22689988) → 领取结果
    // 处理。16:40 实测:UI 点「抢」弹窗 1s 后自动收起(大概率抢中)但 [领取请求]/
    // [领取API] 均未命中 → Lynx「抢」的网络请求走了别的路径(可能 JS 侧直发)。
    // 结果处理是兜底观察点:签名不匹配就只打编码不 hook,防 block IMP 签名错配 crash。
    SEL dealSel = NSSelectorFromString(
        @"p_dealWithRedEnvelopResult:now:nativeTimeInterval:");
    Method dm = class_getInstanceMethod(storeCls, dealSel);
    if (dm) {
        const char *enc = method_getTypeEncoding(dm);
        NSString *encStr = enc ? [NSString stringWithUTF8String:enc] : @"";
        FuLog(@"[领取结果签名] %@", encStr.length ? encStr : @"?");
        // 期望 v@:@@q(id,id,long long);编码宽松校验,防签名意外导致 crash
        if (encStr.length &&
            [encStr rangeOfString:@"@@"].location != NSNotFound &&
            [encStr rangeOfString:@"q"].location != NSNotFound) {
            IMP hDeal = imp_implementationWithBlock(
                ^(id self, SEL cmd, id result, id now, long long ti) {
                FuLog(@"[领取结果] result=%@ now=%@ ti=%lld", result, now, ti);
                ((void (*)(id, SEL, id, id, long long))objc_msgSend)(self,
                    NSSelectorFromString(
                        @"fudai_orig_p_dealWithRedEnvelopResult:now:nativeTimeInterval:"),
                    result, now, ti);
            });
            FuHookMethod(storeCls, dealSel, @"fudai_orig", hDeal);
        }
    }

    // Store.monitorRushBoxWithStatus:error:box:result:(0x2268c704) → 抢红包结果处理
    // (IDA 反编译实锤:expired/succeed/failed + diamondCount + giftId + boxId,
    // 埋点 ttlive_redpacket_rushed_status)。手动抢(UI 路径)没经过 requestReceive/
    // requestLuckyBoxReceiveApi,这里是判定「抢中没」的关键观察点。
    // 期望签名 v@:q@@@(status, error, box, result);编码不符只打日志防 crash。
    SEL rushSel = NSSelectorFromString(@"monitorRushBoxWithStatus:error:box:result:");
    Method rm = class_getInstanceMethod(storeCls, rushSel);
    if (rm) {
        NSString *enc = [NSString stringWithUTF8String:method_getTypeEncoding(rm) ?: ""];
        FuLog(@"[抢红包结果签名] %@", enc.length ? enc : @"?");
        if ([enc rangeOfString:@"q@@@"].location != NSNotFound) {
            IMP hRush = imp_implementationWithBlock(^(id self, SEL cmd, long long status,
                                                     id error, id box, id result) {
                FuLog(@"[抢红包结果] status=%lld error=%@ box=%@ result=%@",
                      status, error, box, result);
                ((void (*)(id, SEL, long long, id, id, id))objc_msgSend)(self,
                    NSSelectorFromString(
                        @"fudai_orig_monitorRushBoxWithStatus:error:box:result:"),
                    status, error, box, result);
            });
            FuHookMethod(storeCls, rushSel, @"fudai_orig", hRush);
        }
    }

    // Store.redEnvelopeDidFinish:(updateRedenvelope:completion: 反编译实锤:
    // [store redEnvelopeDidFinish:...],红包流程完成回调)。返回类型分支处理:
    // @@:=返回 id;v@:=返回 void,block 签名必须匹配否则 crash。
    SEL finSel = NSSelectorFromString(@"redEnvelopeDidFinish:");
    Method fm = class_getInstanceMethod(storeCls, finSel);
    if (fm) {
        NSString *enc = [NSString stringWithUTF8String:method_getTypeEncoding(fm) ?: ""];
        FuLog(@"[红包完成签名] %@", enc.length ? enc : @"?");
        if ([enc hasPrefix:@"@@"]) {
            IMP hFin = imp_implementationWithBlock(^(id self, SEL cmd, id envelope) {
                FuLog(@"[红包完成] envelope=%@", envelope);
                return ((id (*)(id, SEL, id))objc_msgSend)(self,
                    NSSelectorFromString(@"fudai_orig_redEnvelopeDidFinish:"), envelope);
            });
            FuHookMethod(storeCls, finSel, @"fudai_orig", hFin);
        } else if ([enc hasPrefix:@"v@"]) {
            IMP hFin = imp_implementationWithBlock(^(id self, SEL cmd, id envelope) {
                FuLog(@"[红包完成] envelope=%@", envelope);
                ((void (*)(id, SEL, id))objc_msgSend)(self,
                    NSSelectorFromString(@"fudai_orig_redEnvelopeDidFinish:"), envelope);
            });
            FuHookMethod(storeCls, finSel, @"fudai_orig", hFin);
        }
    }

    // Store 登记 fallback v2(20:04 IDA 归属仲裁):updateRedenvelope:completion:
    // 属于 Fragment 不属于 Store,hook Store 永远不命中。改 hook 挂件视图
    // HTSSmallRedEnvelopeView 的两个 setter——bindWith: 反编译实锤:
    //   [store currentShowingSmallRedEnvelope] → setRedEnvelope: + setStore:
    // 只要挂件绑定(有红包的房间必经),就能同时拿到 Store 实例和红包模型。
    Class smallCls = objc_getClass("HTSSmallRedEnvelopeView");
    if (smallCls) {
        SEL storeSel = NSSelectorFromString(@"setStore:");
        Method m1 = class_getInstanceMethod(smallCls, storeSel);
        if (m1) {
            IMP hStore = imp_implementationWithBlock(^(id self, SEL cmd, id store) {
                [FudaiScan noteRedEnvelopeStore:store];
                ((void (*)(id, SEL, id))objc_msgSend)(self,
                    NSSelectorFromString(@"fudai_orig_setStore:"), store);
            });
            FuHookMethod(smallCls, storeSel, @"fudai_orig", hStore);
        }
        SEL modelSel = NSSelectorFromString(@"setRedEnvelope:");
        Method m2 = class_getInstanceMethod(smallCls, modelSel);
        if (m2) {
            IMP hModel = imp_implementationWithBlock(^(id self, SEL cmd, id model) {
                sRedEnvBoundModel = model;
                FuLog(@"[挂件绑定红包模型] %@", model);
                ((void (*)(id, SEL, id))objc_msgSend)(self,
                    NSSelectorFromString(@"fudai_orig_setRedEnvelope:"), model);
            });
            FuHookMethod(smallCls, modelSel, @"fudai_orig", hModel);
        }
    }
    // Fragment.updateRedenvelope:completion:(0x228d0fb4,归属仲裁实锤在 Fragment)
    Class fragCls = objc_getClass("IESLiveRedEnvelopeFragment");
    if (fragCls) {
        SEL fuSel = NSSelectorFromString(@"updateRedenvelope:completion:");
        Method m3 = class_getInstanceMethod(fragCls, fuSel);
        if (m3) {
            IMP hFu = imp_implementationWithBlock(^(id self, SEL cmd, id arg, id comp) {
                FuLog(@"[红包数据更新] arg=%@", arg);
                ((void (*)(id, SEL, id, id))objc_msgSend)(self,
                    NSSelectorFromString(@"fudai_orig_updateRedenvelope:completion:"),
                    arg, comp);
            });
            FuHookMethod(fragCls, fuSel, @"fudai_orig", hFu);
        }
    }

    // ===== Lynx JSB 桥观察(20:34 日志实锤:红包 UI 纯 Lynx 渲染——挂件
    // IESLiveRedEnvelopeLynxView / 弹窗抢按钮 UILynxView,store=0 全程,
    // 手动点「抢」2 次零 hook 命中 → JS 领取走 JSB,不经过 Store/APIImpl。
    // IDA:IESLivePiper.registerHandlerBlock:forMethod:authType:(0x250b2f0c)
    // 是直播间 Lynx 组件 JSB 注册总入口;IESLiveAioLinkStub.callLynxService:
    // method:tag:view:params:error:(0x22a12714)是 Lynx→原生服务调用通道;
    // 且存在 IESLiveAioLinkSendHttpRequest/Response 协议消息 → JS 大概率用
    // 通用 HTTP 服务直发 /luckybox/receive/。挂上两个通道看全貌,关键词过滤防刷屏)
    static NSSet *sRedEnvJsKeywords = nil;
    static dispatch_once_t onceTok;
    dispatch_once(&onceTok, ^{
        sRedEnvJsKeywords = [NSSet setWithArray:
            @[@"red", @"box", @"lucky", @"envel", @"grab", @"receive", @"http"]];
    });

    // 1) IESLivePiper.registerHandlerBlock:forMethod:authType: → JSB 方法名单
    Class piperCls = objc_getClass("IESLivePiper");
    if (piperCls) {
        SEL regSel = NSSelectorFromString(@"registerHandlerBlock:forMethod:authType:");
        Method pm = class_getInstanceMethod(piperCls, regSel);
        if (pm) {
            NSString *letters = FuEncLetters(method_getTypeEncoding(pm));
            FuLog(@"[Lynx桥签名] reg=%@", letters);
            // authType 可能是 q(long long)/Q(unsigned)/i(int),全串精确匹配防 ABI 错配
            if ([letters isEqualToString:@"v@:@@q"]) {
                IMP hReg = imp_implementationWithBlock(^(id self, SEL cmd, id handler,
                                                         id method, long long auth) {
                    NSString *ms = [method description] ?: @"";
                    for (NSString *k in sRedEnvJsKeywords)
                        if ([ms rangeOfString:k options:NSCaseInsensitiveSearch].location != NSNotFound) {
                            FuLog(@"[Lynx桥注册] method=%@", ms); break;
                        }
                    ((void (*)(id, SEL, id, id, long long))objc_msgSend)(self,
                        NSSelectorFromString(@"fudai_orig_registerHandlerBlock:forMethod:authType:"),
                        handler, method, auth);
                });
                FuHookMethod(piperCls, regSel, @"fudai_orig", hReg);
            } else if ([letters isEqualToString:@"v@:@@Q"]) {
                IMP hReg = imp_implementationWithBlock(^(id self, SEL cmd, id handler,
                                                         id method, unsigned long long auth) {
                    @try {
                        NSString *ms = [method description] ?: @"";
                        for (NSString *k in sRedEnvJsKeywords)
                            if ([ms rangeOfString:k options:NSCaseInsensitiveSearch].location != NSNotFound) {
                                FuLog(@"[Lynx桥注册] method=%@", ms); break;
                            }
                    } @catch (NSException *e) {}
                    ((void (*)(id, SEL, id, id, unsigned long long))objc_msgSend)(self,
                        NSSelectorFromString(@"fudai_orig_registerHandlerBlock:forMethod:authType:"),
                        handler, method, auth);
                });
                FuHookMethod(piperCls, regSel, @"fudai_orig", hReg);
            } else if ([letters isEqualToString:@"v@:@@i"]) {
                IMP hReg = imp_implementationWithBlock(^(id self, SEL cmd, id handler,
                                                         id method, int auth) {
                    NSString *ms = [method description] ?: @"";
                    for (NSString *k in sRedEnvJsKeywords)
                        if ([ms rangeOfString:k options:NSCaseInsensitiveSearch].location != NSNotFound) {
                            FuLog(@"[Lynx桥注册] method=%@", ms); break;
                        }
                    ((void (*)(id, SEL, id, id, int))objc_msgSend)(self,
                        NSSelectorFromString(@"fudai_orig_registerHandlerBlock:forMethod:authType:"),
                        handler, method, auth);
                });
                FuHookMethod(piperCls, regSel, @"fudai_orig", hReg);
            }
        }
    }

    // 2) IESLiveAioLinkStub.callLynxService:method:tag:view:params:error: → 服务调用
    //    (tag 若为整数则签名含 q,按编码分支)
    Class stubCls = objc_getClass("IESLiveAioLinkStub");
    if (stubCls) {
        SEL callSel = NSSelectorFromString(@"callLynxService:method:tag:view:params:error:");
        Method sm = class_getInstanceMethod(stubCls, callSel);
        if (sm) {
            NSString *letters = FuEncLetters(method_getTypeEncoding(sm));
            FuLog(@"[AioLink签名] call=%@", letters);
            void (^logCall)(id, id, id) = ^(id service, id method, id params) {
                @try {
                    NSString *key = [NSString stringWithFormat:@"%@%@",
                                     [service description] ?: @"", [method description] ?: @""];
                    for (NSString *k in sRedEnvJsKeywords)
                        if ([key rangeOfString:k options:NSCaseInsensitiveSearch].location != NSNotFound) {
                            FuLog(@"[AioLink调用] service=%@ method=%@ params=%@",
                                  service, method, params); break;
                        }
                } @catch (NSException *e) {}
            };
            if ([letters isEqualToString:@"v@:@@@@@@"]) {
                IMP hCall = imp_implementationWithBlock(^(id self, SEL cmd, id service,
                                                          id method, id tag, id view,
                                                          id params, id error) {
                    logCall(service, method, params);
                    ((void (*)(id, SEL, id, id, id, id, id, id))objc_msgSend)(self,
                        NSSelectorFromString(@"fudai_orig_callLynxService:method:tag:view:params:error:"),
                        service, method, tag, view, params, error);
                });
                FuHookMethod(stubCls, callSel, @"fudai_orig", hCall);
            } else if ([letters isEqualToString:@"v@:@q@@@"]) {
                IMP hCall = imp_implementationWithBlock(^(id self, SEL cmd, id service,
                                                          id method, long long tag, id view,
                                                          id params, id error) {
                    logCall(service, method, params);
                    ((void (*)(id, SEL, id, id, long long, id, id, id))objc_msgSend)(self,
                        NSSelectorFromString(@"fudai_orig_callLynxService:method:tag:view:params:error:"),
                        service, method, tag, view, params, error);
                });
                FuHookMethod(stubCls, callSel, @"fudai_orig", hCall);
            }
        }
        // 3) IESLiveAioLinkStub.receiveLynxData:params:error:diContext: → 数据回流观察
        SEL rcvSel = NSSelectorFromString(@"receiveLynxData:params:error:diContext:");
        Method rm2 = class_getInstanceMethod(stubCls, rcvSel);
        if (rm2) {
            NSString *letters2 = FuEncLetters(method_getTypeEncoding(rm2));
            FuLog(@"[AioLink签名] rcv=%@", letters2);
            if ([letters2 isEqualToString:@"v@:@@@@"]) {   // 4 对象参数
                IMP hRcv = imp_implementationWithBlock(^(id self, SEL cmd, id data,
                                                          id params, id err, id diCtx) {
                    ((void (*)(id, SEL, id, id, id, id))objc_msgSend)(self,
                        NSSelectorFromString(@"fudai_orig_receiveLynxData:params:error:diContext:"),
                        data, params, err, diCtx);
                });
                FuHookMethod(stubCls, rcvSel, @"fudai_orig", hRcv);
            }
            // 其他签名(带 q/Q 尾参等)一律不挂,先看日志再定,防 ABI 错配闪退
        }
    }

    // 4) AnnieLatchBridgeExcutor.excuteLatchLynxMethodWithMessage:callback:
    //    (20:53 定点实锤)Lynx JS→原生方法执行总分发器,message 含方法名+参数。
    //    红包弹窗点「抢」的 JSB 调用必经此处 → 手动点一次即拿到方法名+boxId。
    Class annieCls = objc_getClass("AnnieLatchBridgeExcutor");
    if (annieCls) {
        SEL exSel = NSSelectorFromString(@"excuteLatchLynxMethodWithMessage:callback:");
        Method em = class_getInstanceMethod(annieCls, exSel);
        if (em) {
            NSString *letters = FuEncLetters(method_getTypeEncoding(em));
            FuLog(@"[Annie签名] exc=%@", letters);
            if ([letters isEqualToString:@"v@:@@"]) {   // 全串精确匹配,防多参方法误命中
                IMP hEx = imp_implementationWithBlock(^(id self, SEL cmd, id msg, id cb) {
                    @try {
                        NSString *desc = [msg description] ?: @"";
                        for (NSString *k in sRedEnvJsKeywords)
                            if ([desc rangeOfString:k options:NSCaseInsensitiveSearch].location != NSNotFound) {
                                FuLog(@"[Annie分发] %@", desc); break;
                            }
                    } @catch (NSException *e) {}
                    ((void (*)(id, SEL, id, id))objc_msgSend)(self,
                        NSSelectorFromString(@"fudai_orig_excuteLatchLynxMethodWithMessage:callback:"),
                        msg, cb);
                });
                FuHookMethod(annieCls, exSel, @"fudai_orig", hEx);
            }
        }
    }

    // 5) IESLiveAioLinkLynxServiceHandler.process:params:error:tag:returnContentType:
    //    AioLink 服务调用处理器(与 Stub.callLynxService 互补)
    Class lynxSvcCls = objc_getClass("IESLiveAioLinkLynxServiceHandler");
    if (lynxSvcCls) {
        SEL pSel = NSSelectorFromString(@"process:params:error:tag:returnContentType:");
        Method ppm = class_getInstanceMethod(lynxSvcCls, pSel);
        if (ppm) {
            NSString *letters = FuEncLetters(method_getTypeEncoding(ppm));
            FuLog(@"[AioLink签名] proc=%@", letters);
            void (^logProc)(id) = ^(id params) {
                @try {
                    NSString *desc = [params description] ?: @"";
                    for (NSString *k in sRedEnvJsKeywords)
                        if ([desc rangeOfString:k options:NSCaseInsensitiveSearch].location != NSNotFound) {
                            FuLog(@"[AioLink分发] params=%@", desc); break;
                        }
                } @catch (NSException *e) {}
            };
            if ([letters isEqualToString:@"v@:@@@@Q"]) {   // 4 对象 + unsigned long long(实测签名)
                IMP hP = imp_implementationWithBlock(^(id self, SEL cmd, id params,
                                                       id err, id tag, id ct,
                                                       unsigned long long rct) {
                    logProc(params);
                    ((void (*)(id, SEL, id, id, id, id, unsigned long long))objc_msgSend)(self,
                        NSSelectorFromString(@"fudai_orig_process:params:error:tag:returnContentType:"),
                        params, err, tag, ct, rct);
                });
                FuHookMethod(lynxSvcCls, pSel, @"fudai_orig", hP);
            } else if ([letters isEqualToString:@"v@:@@@@q"]) {   // 末参 long long
                IMP hP = imp_implementationWithBlock(^(id self, SEL cmd, id params,
                                                       id err, id tag, id ct,
                                                       long long rct) {
                    logProc(params);
                    ((void (*)(id, SEL, id, id, id, id, long long))objc_msgSend)(self,
                        NSSelectorFromString(@"fudai_orig_process:params:error:tag:returnContentType:"),
                        params, err, tag, ct, rct);
                });
                FuHookMethod(lynxSvcCls, pSel, @"fudai_orig", hP);
            } else if ([letters isEqualToString:@"v@:@@@@"]) {   // 纯 4 对象参数
                IMP hP = imp_implementationWithBlock(^(id self, SEL cmd, id params,
                                                       id err, id tag, id ct) {
                    logProc(params);
                    ((void (*)(id, SEL, id, id, id, id))objc_msgSend)(self,
                        NSSelectorFromString(@"fudai_orig_process:params:error:tag:returnContentType:"),
                        params, err, tag, ct);
                });
                FuHookMethod(lynxSvcCls, pSel, @"fudai_orig", hP);
            }
            // 其他签名一律不挂,先看 [AioLink签名] 日志再定
        }
    }

    // 6) HTTP 层兜底:URL 含 luckybox/red_envelope 直接抓请求(不依赖 JSB 知识,
    //    拿到 box_id 即点亮原生直抢)。抖音若走 cronet 栈则此 hook 落空,属尽力而为。
    Class sessCls = objc_getClass("NSURLSession");
    if (sessCls) {
        SEL dtSel = NSSelectorFromString(@"dataTaskWithRequest:completionHandler:");
        Method dtm = class_getInstanceMethod(sessCls, dtSel);
        if (dtm) {
            NSString *letters = FuEncLetters(method_getTypeEncoding(dtm));
            if ([letters isEqualToString:@"@@:@@@"]) {   // 返回 task(@),参数 request+block(全串精确)
                IMP hDt = imp_implementationWithBlock(^(id self, SEL cmd, id req, id comp) {
                    @try {
                        NSURL *u = [(NSURLRequest *)req URL];
                        NSString *us = u.absoluteString ?: @"";
                        if ([us rangeOfString:@"luckybox" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                            [us rangeOfString:@"red_envelope" options:NSCaseInsensitiveSearch].location != NSNotFound) {
                            NSData *body = [(NSURLRequest *)req HTTPBody];
                            NSString *bs = body.length ? [[NSString alloc] initWithData:body
                                                                               encoding:NSUTF8StringEncoding] : nil;
                            FuLog(@"[HTTP拦截] %@ body=%@", us, bs ?: @"(空/非文本)");
                        }
                    } @catch (NSException *e) {}
                    return ((id (*)(id, SEL, id, id))objc_msgSend)(self,
                        NSSelectorFromString(@"fudai_orig_dataTaskWithRequest:completionHandler:"),
                        req, comp);
                });
                FuHookMethod(sessCls, dtSel, @"fudai_orig", hDt);
            }
        }
    }

    sRedEnvHookApplied = YES;
    FuLog(@"红包原生链路hook完成(store=%d api=%d/%d/%d)",
          a, b, c, (d ? 1 : 0) + (e ? 1 : 0));
}

// 手动抢观察到的 reqType 摘要(nil=尚未观察到,原生直抢不可用)
+ (NSString *)redEnvObservedSummary {
    if (sRedEnvObservedReqType < 0) return nil;
    return [NSString stringWithFormat:@"reqType=%ld boxIds=%@ (%.0fs 前)",
            (long)sRedEnvObservedReqType, sRedEnvObservedBoxIds ?: @"",
            -[sRedEnvObservedAt timeIntervalSinceNow]];
}

// 原生直抢:自学习 reqType + 自建 APIImpl 实例(无 ivar 无状态,IDA 实锤),
// 绕过 Lynx 触摸/弹窗直接发领取请求。未观察到 reqType 时返回 NO(走 UI 通道)。
+ (BOOL)v2NativeGrabRedpack:(NSString *)boxId {
    if (sRedEnvObservedReqType < 0 || boxId.length == 0) return NO;
    static NSDate *lastAt = nil;
    NSDate *now = [NSDate date];
    if (lastAt && [now timeIntervalSinceDate:lastAt] < 2.0) return NO;
    Class apiCls = objc_getClass("IESLiveRevenuePlayRedEnvelopeAPIImpl");
    if (!apiCls) return NO;
    id api = [[apiCls alloc] init];
    if (!api) return NO;
    lastAt = now;
    FuLog(@"原生直抢发起:reqType=%ld boxId=%@", (long)sRedEnvObservedReqType, boxId);
    @try {
        id completion = ^(id response) {
            FuLog(@"[原生直抢响应] %@", response);
        };
        ((void (*)(id, SEL, long long, id, id))objc_msgSend)(api,
            NSSelectorFromString(@"requestLuckyBoxReceiveApiWithReqType:boxIds:completion:"),
            sRedEnvObservedReqType, @[boxId], completion);
        return YES;
    } @catch (NSException *ex) {
        FuLog(@"原生直抢异常:%@", ex.name);
        return NO;
    }
}

// 当前在屏红包的 boxId(原生直抢的入参)。
// ① Store.currentShowingSmallRedEnvelope / currentShowingRedEnvelope(模型响应 boxId,
//    monitorRushBox 反编译实锤 [box boxId]);
// ② Fragment.smallRedEnvelopeView(HTSSmallRedEnvelopeView)的 _redEnvelope ivar(KVC)。
+ (NSString *)v2CurrentRedEnvelopeBoxId {
    SEL boxIdSel = NSSelectorFromString(@"boxId");
    NSString *(^boxOf)(id) = ^(id model) {
        if (!model || ![model respondsToSelector:boxIdSel]) return (NSString *)nil;
        @try {
            id v = ((id (*)(id, SEL))objc_msgSend)(model, boxIdSel);
            NSString *s = ([v isKindOfClass:[NSString class]] ? v :
                           ([v isKindOfClass:[NSNumber class]] ? [(NSNumber *)v stringValue] : nil));
            if (s.length && ![s isEqualToString:@"0"]) return s;
        } @catch (NSException *e) { }
        return (NSString *)nil;
    };
    for (id store in sRedEnvelopeStores ?: @[]) {
        for (NSString *sel in @[@"currentShowingSmallRedEnvelope", @"currentShowingRedEnvelope"]) {
            SEL s = NSSelectorFromString(sel);
            if (![store respondsToSelector:s]) continue;
            @try {
                id model = ((id (*)(id, SEL))objc_msgSend)(store, s);
                NSString *bid = boxOf(model);
                if (bid) return bid;
            } @catch (NSException *e) { }
        }
    }
    // ①' hook 捕获的绑定模型(挂件 setRedEnvelope:,最新鲜)
    NSString *bid0 = boxOf(sRedEnvBoundModel);
    if (bid0) return bid0;
    // ② 挂件视图模型(HTSSmallRedEnvelopeView._redEnvelope)
    SEL viewSel = NSSelectorFromString(@"smallRedEnvelopeView");
    id frag = [self currentRedEnvelopeFragment];
    if (frag && [frag respondsToSelector:viewSel]) {
        @try {
            UIView *v = ((UIView * (*)(id, SEL))objc_msgSend)(frag, viewSel);
            if ([v isKindOfClass:objc_getClass("HTSSmallRedEnvelopeView")]) {
                NSString *bid = boxOf([v valueForKey:@"redEnvelope"]);
                if (bid) return bid;
            }
        } @catch (NSException *e) { }
    }
    return nil;
}

// 挂件绑定的红包模型(HTSSmallRedEnvelopeView.setRedEnvelope: hook 捕获,
// 供模型 dump;nil=尚未绑定)
+ (id)currentBoundRedEnvelopeModel {
    return sRedEnvBoundModel;
}

+ (void)noteRedEnvelopeFragment:(id)fragment {
    if (!fragment) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ sRedEnvelopeFragments = [NSMutableArray array]; });
    @try {
        if (![fragment isKindOfClass:objc_getClass("IESLiveRedEnvelopeFragment")]) return;
        if (![sRedEnvelopeFragments containsObject:fragment]) {
            [sRedEnvelopeFragments insertObject:fragment atIndex:0];   // 最新的排最前
            if (sRedEnvelopeFragments.count > 4) [sRedEnvelopeFragments removeLastObject];
            FuLog(@"已登记红包Fragment实例(共 %lu 个)", (unsigned long)sRedEnvelopeFragments.count);
        }
    } @catch (NSException *e) { }
}

+ (void)forgetRedEnvelopeFragment:(id)fragment {
    @try { [sRedEnvelopeFragments removeObject:fragment]; } @catch (NSException *e) { }
}

+ (id)currentRedEnvelopeFragment {
    for (id f in sRedEnvelopeFragments ?: @[]) {
        return f;   // 列表首 = 最新登记(componentUnmount 已清旧房间)
    }
    return nil;
}

// 开奖事件时间戳(Tweak.x hook IESLiveLotteryActionMethodImpl 记录):
// JSB type=get_result_extra_info 精确出现在开奖时刻,是比数据模型 realDrawTime
// 更可靠的开奖信号(16:46 实测开奖后 drawn 恒 NO,引擎在阶段A空等 2.7 分钟)。
static NSDate *sLastDrawEventAt = nil;

+ (void)noteDrawEvent {
    sLastDrawEventAt = [NSDate date];
}

+ (BOOL)drawEventRecently:(NSTimeInterval)windowSec {
    return sLastDrawEventAt && [[NSDate date] timeIntervalSinceDate:sLastDrawEventAt] < windowSec;
}

// 免费红包(粉丝团/口令红包)挂件登记表(Tweak.x hook LeftFansRedpacketElement)。
// IDA 40.2.0:AWEPlayInteractionLeftFansRedpacketElement.openRedpacket(0x1697afa8)
// 是完整领取入口——埋点+loading+领取请求,回调直接 setIsOpenedRedpacket:,
// 不需要再点任何弹窗。钻石红包(Pineapple)之外,直播间的免费红包挂件就是这个类。
static NSHashTable *sFreeRedPacketElements = nil;
static NSInteger sFreeRPAttempts = 0;
static NSDate *sFreeRPLastAt = nil;

+ (void)noteFreeRedPacketElement:(id)element {
    if (!element) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ sFreeRedPacketElements = [NSHashTable weakObjectsHashTable]; });
    @synchronized (sFreeRedPacketElements) {
        [sFreeRedPacketElements addObject:element];
    }
}

+ (void)forgetFreeRedPacketElement:(id)element {
    if (!element || !sFreeRedPacketElements) return;
    @synchronized (sFreeRedPacketElements) {
        [sFreeRedPacketElements removeObject:element];
    }
}

+ (void)resetFreeRedPacketAttempts {
    sFreeRPAttempts = 0;
}

// 免费红包快照:找还在窗口上的挂件,读已领取状态与按钮文案
+ (NSDictionary *)v2FreeRedPacketSnapshot {
    if (!sFreeRedPacketElements) return @{@"hasElement": @NO, @"opened": @YES, @"buttonText": @""};
    __block id visible = nil;
    __block BOOL opened = YES;
    __block NSString *text = @"";
    @synchronized (sFreeRedPacketElements) {
        for (id e in sFreeRedPacketElements) {
            if (!e) continue;
            @try {
                UIView *btn = [e valueForKey:@"redpacketBtn"];
                if (![btn isKindOfClass:[UIView class]] || btn.hidden || !btn.window) continue;
                visible = e;
                opened = [[e valueForKey:@"isOpenedRedpacket"] boolValue];
                if ([btn isKindOfClass:[UIButton class]]) text = [(UIButton *)btn currentTitle] ?: @"";
                break;
            } @catch (NSException *ex) { }
        }
    }
    if (!visible) return @{@"hasElement": @NO, @"opened": @YES, @"buttonText": @""};
    return @{@"hasElement": @YES, @"opened": @(opened), @"buttonText": text};
}

// 直调挂件 openRedpacket 领取。3s 冷却 + 每房 3 次上限(进房由引擎重置):
// 领取请求是异步的,回调刷 isOpenedRedpacket 前挂件仍在,不设上限会连打请求。
+ (BOOL)v2GrabFreeRedPacket {
    NSDate *now = [NSDate date];
    if (sFreeRPLastAt && [now timeIntervalSinceDate:sFreeRPLastAt] < 3.0) return NO;
    if (sFreeRPAttempts >= 3) return NO;
    NSDictionary *snap = [self v2FreeRedPacketSnapshot];
    if (![snap[@"hasElement"] boolValue] || [snap[@"opened"] boolValue]) return NO;
    // 快照只给了可见性,重新拿元素对象直调
    __block id target = nil;
    @synchronized (sFreeRedPacketElements) {
        for (id e in sFreeRedPacketElements) {
            if (!e) continue;
            @try {
                UIView *btn = [e valueForKey:@"redpacketBtn"];
                if ([btn isKindOfClass:[UIView class]] && !btn.hidden && btn.window) { target = e; break; }
            } @catch (NSException *ex) { }
        }
    }
    if (!target) return NO;
    SEL sel = NSSelectorFromString(@"openRedpacket");
    if (![target respondsToSelector:sel]) return NO;
    @try {
        sFreeRPLastAt = now;
        sFreeRPAttempts += 1;
        ((void (*)(id, SEL))objc_msgSend)(target, sel);
        return YES;
    } @catch (NSException *ex) {
        FuLog(@"免费红包 openRedpacket 异常:%@", ex.name);
        return NO;
    }
}


+ (BOOL)looksLikeLiveRoom {
    // 只要福袋 Fragment 还活着(componentUnmount 会清),就一定还在直播间,
    // 不受 H5 面板全屏/转场对 VC 链探测的干扰。
    if (sLotteryFragments.count > 0) return YES;
    NSString *chain = [self topViewControllerClassChain];
    NSArray *roomKeys = @[@"Live", @"Room", @"HTS"];
    for (NSString *key in roomKeys) {
        if ([chain rangeOfString:key options:NSCaseInsensitiveSearch].location != NSNotFound) return YES;
    }
    // 类名不含 Live 时,再看层级里有没有直播间专属视图(悬挂福袋/礼物面板/观众列表)
    UIWindow *win = [self keyWindow];
    if (!win) return NO;
    __block BOOL hit = NO;
    [self walkFrom:win block:^(UIView *view, NSInteger depth, BOOL *stop) {
        NSString *cls = NSStringFromClass([view class]);
        if ([cls rangeOfString:@"LiveRoom" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [cls rangeOfString:@"HTSLive" options:NSCaseInsensitiveSearch].location != NSNotFound) {
            hit = YES;
            *stop = YES;
        }
    }];
    return hit;
}

// 强直播证据:VC 链或视图层确有直播特征(不依赖 Fragment 残留)。
// 12-03 用户实测:从直播间返回普通视频流后 Fragment 未及时 unmount,
// looksLikeLiveRoom 的 Fragment 铁证导致把视频流当直播间并自动下滑普通视频。
// 划走前用它复核,防止在非直播间执行滑动。
+ (BOOL)strongLiveEvidence {
    NSString *chain = [self topViewControllerClassChain] ?: @"";
    for (NSString *key in @[@"Live", @"Room", @"HTS"]) {
        if ([chain rangeOfString:key options:NSCaseInsensitiveSearch].location != NSNotFound) return YES;
    }
    UIWindow *win = [self keyWindow];
    if (!win) return NO;
    __block BOOL hit = NO;
    [self walkFrom:win block:^(UIView *view, NSInteger depth, BOOL *stop) {
        NSString *cls = NSStringFromClass([view class]);
        if ([cls rangeOfString:@"LiveRoom" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [cls rangeOfString:@"HTSLive" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [cls rangeOfString:@"IESLive" options:NSCaseInsensitiveSearch].location != NSNotFound) {
            hit = YES;
            *stop = YES;
        }
    }];
    return hit;
}

#pragma mark - 视图检索

+ (NSArray<UIView *> *)viewsMatching:(NSArray<NSString *> *)keywords limit:(NSInteger)limit {
    UIWindow *win = [self keyWindow];
    NSMutableArray<UIView *> *found = [NSMutableArray array];
    if (!win || !keywords.count) return found;
    [self walkFrom:win block:^(UIView *view, NSInteger depth, BOOL *stop) {
        NSString *text = [self textOfView:view];
        if (![self matches:text keywords:keywords]) return;
        if (view.bounds.size.width < 1 || view.bounds.size.height < 1) {
            // 文本节点常挂在 0 尺寸容器上,取其父视图作为点击目标
            UIView *parent = view.superview;
            if (parent && parent.bounds.size.width > 8 && parent.bounds.size.height > 8) {
                [found addObject:parent];
                return;
            }
        }
        [found addObject:view];
        if (limit > 0 && (NSInteger)found.count >= limit) *stop = YES;
    }];
    return found;
}

+ (BOOL)hasVisibleViewMatching:(NSArray<NSString *> *)keywords {
    return [self viewsMatching:keywords limit:1].count > 0;
}

+ (NSString *)joinedTextsLimit:(NSInteger)limit {
    UIWindow *win = [self keyWindow];
    if (!win) return @"";
    NSMutableOrderedSet *set = [NSMutableOrderedSet orderedSet];
    [self walkFrom:win block:^(UIView *view, NSInteger depth, BOOL *stop) {
        NSString *text = [self textOfView:view];
        if (text.length > 0 && text.length < 60 && !FuIsContainerNoise(text)) [set addObject:text];
        if (limit > 0 && (NSInteger)set.count >= limit) *stop = YES;
    }];
    return [[set array] componentsJoinedByString:@" | "];
}

// Lynx/H5 福袋面板的文本不在 UILabel 里,而是挂在 accessibilityElements 上。
// 这里把这些元素的 label/value 也收集进来,供口令提取使用。
+ (NSString *)accessibilityTextsJoinedLimit:(NSInteger)limit {
    UIWindow *win = [self keyWindow];
    if (!win) return @"";
    NSMutableOrderedSet *set = [NSMutableOrderedSet orderedSet];
    [self walkFrom:win block:^(UIView *view, NSInteger depth, BOOL *stop) {
        NSArray *elements = view.accessibilityElements;
        if (![elements isKindOfClass:[NSArray class]]) return;
        for (id el in elements) {
            if (![el respondsToSelector:@selector(accessibilityLabel)]) continue;
            NSString *label = [el accessibilityLabel];
            if ([label isKindOfClass:[NSString class]] && label.length > 0 && label.length < 60 &&
                !FuIsContainerNoise(label)) {
                [set addObject:label];
            }
            if ([el respondsToSelector:@selector(accessibilityValue)]) {
                NSString *val = [el accessibilityValue];
                if ([val isKindOfClass:[NSString class]] && val.length > 0 && val.length < 60 &&
                    !FuIsContainerNoise(val)) {
                    [set addObject:val];
                }
            }
            if (limit > 0 && (NSInteger)set.count >= limit) { *stop = YES; return; }
        }
    }];
    return [[set array] componentsJoinedByString:@" | "];
}

#pragma mark - 交互

// 合成触摸兜底已移除(适配 40.2.0 的稳定性改动):
// 一次性 dump UITouch/UIEvent 的私有字段名。合成触摸一旦放弃就调用,
// 把当前 iOS 版本的真实字段名打进日志,便于按实际字段适配(无需 IDA,
// 因为这些字段属于系统 UIKit,不在抖音二进制里)。只打印一次,不刷屏。
static void FuDumpTouchIVarsOnce(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        Class classes[] = {[UITouch class], [UIEvent class]};
        const char *labels[] = {"UITouch", "UIEvent"};
        for (size_t c = 0; c < 2; c++) {
            unsigned int n = 0;
            Ivar *ivars = class_copyIvarList(classes[c], &n);
            NSMutableArray *names = [NSMutableArray arrayWithCapacity:n];
            for (unsigned int i = 0; i < n; i++) {
                const char *nm = ivar_getName(ivars[i]);
                if (nm) [names addObject:[NSString stringWithUTF8String:nm]];
            }
            if (ivars) free(ivars);
            FuLog(@"%s 私有字段(%u): %@", labels[c], n,
                  [names componentsJoinedByString:@", "]);
        }
    });
}

// 合成触摸(最后兜底):福袋入口 IESLiveLotteryFloatingView 是 Lynx/H5 容器,
// 既不是 UIControl、accessibilityActivate 也不响应,只能伪造 UITouch 走 sendEvent:。
//
// 背景:曾因怀疑它导致闪退而移除,但已确认闪退真凶是 FudaiProbe 探测卡死
// (0.7.6 修复),与合成触摸无关;移除后实测"福袋可见但没有可点按的参与入口",
// 福袋一枚都点不进去。故恢复该兜底。
//
// 安全加固(降低字段漂移风险):
//  1) 先用 runtime 校验所需私有 ivar 真实存在,缺字段就放弃,不盲目 KVC 写入;
//  2) 坐标字段名跨 iOS 版本有差异(13+ 多为 _tapLocation,更早为 _locationInWindow),
//     按运行时实际存在的名字选用;
//  3) 写入与 sendEvent: 全部 @try 包住,字段类型不符抛出的 NSException 可捕获;
//  4) 只有字段齐全时才构造/发送事件,避免残缺 touch 进 sendEvent: 触发 SIGSEGV。
static BOOL FuSynthesizeTap(UIView *view, CGPoint point) {
    UIWindow *win = view.window ?: [FudaiScan keyWindow];
    if (!win) return NO;
    CGPoint windowPoint = [view convertPoint:point toView:win];

    Class touchCls = [UITouch class];
    const char *locKey = NULL;
    if (class_getInstanceVariable(touchCls, "_tapLocation")) locKey = "_tapLocation";
    else if (class_getInstanceVariable(touchCls, "_locationInWindow")) locKey = "_locationInWindow";
    if (!locKey) {
        FuLog(@"合成触摸跳过:UITouch 无可用坐标字段");
        FuDumpTouchIVarsOnce();
        return NO;
    }
    const char *need[] = {"_phase", "_window", "_view"};
    for (size_t i = 0; i < sizeof(need) / sizeof(need[0]); i++) {
        if (!class_getInstanceVariable(touchCls, need[i])) {
            FuLog(@"合成触摸跳过:UITouch 缺少私有字段 %s", need[i]);
            FuDumpTouchIVarsOnce();
            return NO;
        }
    }
    NSString *locKeyStr = [NSString stringWithUTF8String:locKey];

    @try {
        UITouch *touch = [[UITouch alloc] init];
        [touch setValue:[NSValue valueWithCGPoint:windowPoint] forKey:locKeyStr];
        [touch setValue:[NSDate date] forKey:@"_timestamp"];
        [touch setValue:@(1) forKey:@"_tapCount"];
        [touch setValue:@(UITouchPhaseBegan) forKey:@"_phase"];
        [touch setValue:win forKey:@"_window"];
        [touch setValue:view forKey:@"_view"];
        [touch setValue:@[] forKey:@"_gestureRecognizers"];

        UIEvent *event = [[UIEvent alloc] init];
        NSMethodSignature *sig = [event methodSignatureForSelector:@selector(_addTouch:forDelayedDelivery:)];
        if (sig) {
            NSInvocation *inv = [NSInvocation invocationWithMethodSignature:sig];
            [inv setTarget:event];
            [inv setSelector:@selector(_addTouch:forDelayedDelivery:)];
            id touchArg = touch;
            BOOL noDelivery = NO;
            [inv setArgument:&touchArg atIndex:2];
            [inv setArgument:&noDelivery atIndex:3];
            [inv invoke];
        } else {
            [event setValue:[NSSet setWithObject:touch] forKey:@"_touches"];
        }
        [[UIApplication sharedApplication] sendEvent:event];

        [touch setValue:@(UITouchPhaseEnded) forKey:@"_phase"];
        [touch setValue:[NSValue valueWithCGPoint:windowPoint] forKey:locKeyStr];
        [[UIApplication sharedApplication] sendEvent:event];
        // 每秒最多一条,避免 tick 高频触发刷屏
        static NSTimeInterval lastSynthLog = 0;
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        if (now - lastSynthLog > 1.0) {
            FuLog(@"已用合成触摸点按 %@ %@", NSStringFromClass([view class]),
                  NSStringFromCGPoint(windowPoint));
            lastSynthLog = now;
        }
        return YES;
    } @catch (NSException *e) {
        FuLog(@"合成触摸失败(%@),放弃", e.name);
        FuDumpTouchIVarsOnce();
        return NO;
    }
}

+ (BOOL)tap:(UIView *)view {
    if (!view) return NO;
    return [self tap:view
             atPoint:CGPointMake(CGRectGetMidX(view.bounds), CGRectGetMidY(view.bounds))];
}

+ (BOOL)tap:(UIView *)view atPoint:(CGPoint)point {
    if (!view) return NO;
    UIView *cursor = view;
    for (NSInteger i = 0; i < 6 && cursor; i++) {
        if ([cursor isKindOfClass:[UIControl class]] && cursor.isUserInteractionEnabled) {
            [(UIControl *)cursor sendActionsForControlEvents:UIControlEventTouchUpInside];
            return YES;
        }
        cursor = cursor.superview;
    }
    if ([view respondsToSelector:@selector(accessibilityActivate)] && view.accessibilityActivate) {
        return YES;
    }
    if ([view respondsToSelector:@selector(sendActionsForControlEvents:)]) {
        [(UIControl *)view sendActionsForControlEvents:UIControlEventTouchUpInside];
        return YES;
    }
    return FuSynthesizeTap(view, point);
}

// 候选打分:优先「是按钮」>「屏幕靠下」>「不是超大容器」。
// 参与按钮几乎总在面板底部且是 UIControl;而「参与规则」这类纯文本在顶部,得分低。
+ (NSInteger)scoreOfCandidate:(UIView *)v screenH:(CGFloat)H {
    NSInteger score = 0;
    UIView *cur = v;
    for (NSInteger i = 0; i < 6 && cur; i++) {
        if ([cur isKindOfClass:[UIControl class]]) { score += 1000; break; }
        cur = cur.superview;
    }
    if (!v.userInteractionEnabled) score -= 300;
    CGRect f = [v convertRect:v.bounds toView:nil];
    if (f.size.height > 0) score += (NSInteger)(f.origin.y / MAX(H, 1) * 200.0);
    if (f.size.width * f.size.height > 60000) score -= 150;   // 整块容器不是按钮
    return score;
}

+ (NSArray<UIView *> *)rankCandidates:(NSArray<UIView *> *)candidates {
    UIWindow *win = [self keyWindow];
    CGFloat H = win ? win.bounds.size.height : 800.0;
    return [candidates sortedArrayUsingComparator:^NSComparisonResult(UIView *a, UIView *b) {
        NSInteger sa = [self scoreOfCandidate:a screenH:H];
        NSInteger sb = [self scoreOfCandidate:b screenH:H];
        if (sa != sb) return sa > sb ? NSOrderedAscending : NSOrderedDescending;
        return NSOrderedSame;
    }];
}

// 无障碍元素兜底:福袋面板常是 Lynx/H5,文本不在 UILabel 里,
// 但 iOS 会把 web 内容暴露成 accessibilityElements(label + 屏幕坐标 frame)。
+ (BOOL)tapAccessibilityElementMatching:(NSArray<NSString *> *)keywords {
    UIWindow *win = [self keyWindow];
    if (!win) return NO;
    __block BOOL done = NO;
    [self walkFrom:win block:^(UIView *view, NSInteger depth, BOOL *stop) {
        if (done) { *stop = YES; return; }
        NSArray *elements = view.accessibilityElements;
        if (![elements isKindOfClass:[NSArray class]] || !elements.count) return;
        for (id el in elements) {
            // accessibilityElements 里的对象不一定是 UIAccessibility 对象,
            // 直接发 accessibilityLabel/accessibilityFrame 可能抛 unrecognized selector。
            if (![el respondsToSelector:@selector(accessibilityLabel)] ||
                ![el respondsToSelector:@selector(accessibilityFrame)]) continue;
            NSString *label = [el accessibilityLabel];
            if (![self matches:label keywords:keywords]) continue;
            CGRect frame = [el accessibilityFrame];
            if (frame.size.width < 8 || frame.size.height < 8) continue;
            FuLog(@"无障碍元素命中「%@」,屏幕坐标 %@", label, NSStringFromCGRect(frame));
            if ([self tapScreenPoint:CGPointMake(CGRectGetMidX(frame), CGRectGetMidY(frame))]) {
                done = YES;
                *stop = YES;
                return;
            }
        }
    }];
    return done;
}

// accessibilityFrame 是屏幕坐标;转窗口坐标后 hitTest 拿到真实视图再点
// 按类名子串找视图并点按:抖音直播间福袋入口固定是 IESLiveLotteryFloatingView,
// 类名定位比文本匹配快且不受 Lynx/H5 渲染影响
+ (BOOL)tapFirstViewOfClassNameHint:(NSString *)hint {
    if (!hint.length) return NO;
    UIWindow *win = [self keyWindow];
    if (!win) return NO;
    __block UIView *hit = nil;
    [self walkFrom:win block:^(UIView *view, NSInteger depth, BOOL *stop) {
        if (hit) { *stop = YES; return; }
        // 大小写不敏感:40.2.0 实测红包类是 HTSLiveRedpackActivityInfo(小写 p),
        // 调用方可能写 RedPacket/Redpack,大小写敏感会导致入口永远匹配不到。
        if ([[NSStringFromClass([view class]) lowercaseString] rangeOfString:[hint lowercaseString]].location != NSNotFound) {
            hit = view;
            *stop = YES;
        }
    }];
    return hit ? [self tap:hit] : NO;
}

+ (BOOL)tapScreenPoint:(CGPoint)screenPoint {
    UIWindow *win = [self keyWindow];
    if (!win) return NO;
    CGPoint local = CGPointMake(screenPoint.x - win.frame.origin.x,
                                screenPoint.y - win.frame.origin.y);
    UIView *hit = [win hitTest:local withEvent:nil];
    if (!hit) return NO;
    return [self tap:hit atPoint:[hit convertPoint:local fromView:win]];
}

+ (BOOL)tapFirstMatching:(NSArray<NSString *> *)keywords {
    NSArray<UIView *> *candidates = [self viewsMatching:keywords limit:10];
    for (UIView *view in [self rankCandidates:candidates]) {
        if ([self tap:view]) return YES;
    }
    return [self tapAccessibilityElementMatching:keywords];
}

// 参与按钮专用:先按屏幕坐标过滤掉顶部悬浮条,再点。
// 0.7.13:顶部悬浮条有「参与人数500+」,裸文本会命中;真正的参与按钮在面板底部。
// 0.7.20:0.7.19 实测福袋面板是 Lynx 自绘,UIView 树候选恒 0,按钮永远点不到。
// 三级查找:UI 树 → 无障碍元素(带下半屏过滤,防悬浮条「参与人数」) → 面板特征坐标兜底。
+ (BOOL)tapJoinButtonMatching:(NSArray<NSString *> *)keywords minYRatio:(CGFloat)minYRatio {
    UIWindow *win = [self keyWindow];
    CGFloat H = win ? win.bounds.size.height : 800.0;
    CGFloat minY = H * minYRatio;
    NSArray<UIView *> *candidates = [self viewsMatching:keywords limit:15];
    NSMutableArray<UIView *> *low = [NSMutableArray array];
    for (UIView *view in candidates) {
        CGRect f = [view convertRect:view.bounds toView:nil];
        CGFloat cy = CGRectGetMidY(f);
        if (cy >= minY) [low addObject:view];
    }
    // 降噪:候选恒为 0(Lynx 自绘)时每拍打印会刷屏几百条,只在计数变化时打一次。
    static NSInteger lastC = -1, lastL = -1;
    if ((NSInteger)candidates.count != lastC || (NSInteger)low.count != lastL) {
        lastC = (NSInteger)candidates.count;
        lastL = (NSInteger)low.count;
        FuLog(@"参与按钮筛选:候选 %lu → 下半屏 %lu (minY=%.0f)",
              (unsigned long)candidates.count, (unsigned long)low.count, minY);
    }
    for (UIView *view in [self rankCandidates:low]) {
        if ([self tap:view]) return YES;
    }
    // ⓪ H5 DOM 直点(0.7.23 核心):逆向确认原生侧无任何参与 API(melon 端点只有
    // check_user_right/get_candidate_state/lottery_config/lottery_info),参与请求由
    // H5 页面自身发出;福袋 JSB 通道仅 get_lottery_left_time/get_result_extra_info/
    // real_time_refresh 三个方法,均与参与无关。唯一可靠路径:找到面板的 WKWebView,
    // 注入 JS 直接点 DOM 里的「参与福袋」按钮。WKWebView 是公开类,完全可行。
    if ([self tapJoinButtonViaJS:keywords]) return YES;
    // ① 无障碍兜底:Lynx 会把面板文本暴露成 accessibilityElements(label+屏幕frame)
    if ([self tapA11yElementMatching:keywords minYRatio:minYRatio]) return YES;
    // ② 面板特征坐标兜底:按钮固定在面板底部(水平居中、距底 ~13%)
    if ([self tapJoinButtonAtPanelBottom]) return YES;
    // ③ 全部未命中且面板展开:dump H5 DOM 文本 + 无障碍树(30s 节流)
    [self dumpPanelDomOnce];
    [self dumpPanelA11yOnce];
    return NO;
}

// 收集 keyWindow 视图树里的全部 WKWebView(福袋面板的 H5 载体)
+ (NSArray<WKWebView *> *)fuPanelWebViews {
    UIWindow *win = [self keyWindow];
    if (!win) return @[];
    NSMutableArray<WKWebView *> *out = [NSMutableArray array];
    NSMutableArray *queue = [NSMutableArray arrayWithObject:win];
    NSInteger guard = 0;
    while (queue.count && guard++ < 4000) {
        UIView *v = queue.firstObject;
        [queue removeObjectAtIndex:0];
        if ([v isKindOfClass:[WKWebView class]]) {
            WKWebView *wv = (WKWebView *)v;
            // 15:02 实测:抖音直播间常驻一个隐藏 JSB WebView,参与阶段窗口里
            // 根本没有面板 WebView,JS 全打进桥接壳里空跑(body 恒无「福袋」→ 'nf')。
            // 过滤不可见/过小的 WebView,别让桥接壳挡住真面板的命中。
            if (!wv.hidden && wv.alpha >= 0.3 &&
                wv.bounds.size.width >= 100 && wv.bounds.size.height >= 100) {
                [out addObject:wv];
            }
        }
        [queue addObjectsFromArray:v.subviews];
    }
    return out;
}

// 向面板 WKWebView 执行 JS,completion 在主队列异步回调
+ (void)evalJSInPanelWebViews:(NSString *)js
                   completion:(void (^)(NSString *desc, id result))done {
    NSArray<WKWebView *> *wvs = [self fuPanelWebViews];
    if (!wvs.count) {
        static NSDate *lastEmptyLog = nil;
        NSDate *now = [NSDate date];
        if (!lastEmptyLog || [now timeIntervalSinceDate:lastEmptyLog] > 15.0) {
            lastEmptyLog = now;
            FuLog(@"H5注入:窗口内没有 WKWebView(福袋面板未展开)");
        }
        if (done) done(@"none", nil);
        return;
    }
    for (WKWebView *wv in wvs) {
        [wv evaluateJavaScript:js
             completionHandler:^(id result, NSError *error) {
            NSString *desc = error
                ? [NSString stringWithFormat:@"err:%@", error.localizedDescription]
                : ([result isKindOfClass:[NSString class]] ? result : [result description]);
            if (done) done(desc, result);
        }];
    }
}

// H5 DOM 直点「参与福袋」:精确/包含匹配关键词,取文本最短的命中节点(按钮通常比
// 容器文本短);touchstart/touchend/mouseup/click 全事件派发(H5 可能监听任一)。
// 异步特性决定不做同步记账(返回 NO):真实参与与否由 userHasOrdered 直读确认,
// 异步 completion 打日志「H5注入:已点击参与按钮」。
+ (BOOL)tapJoinButtonViaJS:(NSArray<NSString *> *)keywords {
    if (!keywords.count) return NO;
    static NSDate *lastTry = nil;
    NSDate *now = [NSDate date];
    if (lastTry && [now timeIntervalSinceDate:lastTry] < 2.0) return NO;
    lastTry = now;
    // 注意:不再用 lotteryPanelShowing 做前置挡板——hybrid.view 判定实测不可靠,
    // 面板开着它也返回 NO,导致 JS 从未注入(14:33 实测参与阶段一条 H5 日志都没有)。
    // JS 只在 DOM 里命中「参与福袋」才派发事件,空跑一次只是浪费一次 evalJS,不会误点。
    // 顺带在本 JS 里探测面板特征(body 含「福袋」),给 lotteryPanelShowing 做 4s 兜底。
    NSString *kwJoined = [keywords componentsJoinedByString:@"|"];
    NSString *js = [NSString stringWithFormat:
        @"(function(){"
        "var kws='%@'.split('|');"
        "var nodes=document.querySelectorAll('button,a,div,span,p,[role=button]');"
        "var best=null,bt='';"
        "for(var i=0;i<nodes.length;i++){"
        " var e=nodes[i];"
        " var t=(e.innerText||e.textContent||'').replace(/\\s+/g,'');"
        " if(!t||t.length>16)continue;"
        " for(var j=0;j<kws.length;j++){"
        "  if(t===kws[j]||t.indexOf(kws[j])>=0){"
        "   if(!best||t.length<bt.length){best=e;bt=t;}break;"
        "  }"
        " }"
        "}"
        "if(!best){"
        " var b=document.body;"
        " var bt2=b?((b.innerText||b.textContent||'')):'';"
        " if(bt2.indexOf('福袋')>=0)return 'panel';"
        " return 'nf';"
        "}"
        "var r=best.getBoundingClientRect();"
        "var o={clientX:r.left+r.width/2,clientY:r.top+r.height/2,bubbles:true,cancelable:true,view:window};"
        "var evs=['touchstart','touchend','mousedown','mouseup','click'];"
        "for(var k=0;k<evs.length;k++){try{best.dispatchEvent(new Event(evs[k],o));}catch(e){}}"
        "try{best.click();}catch(e){}"
        "return 'clicked:'+bt;"
        "})()", kwJoined];
    [self evalJSInPanelWebViews:js
                     completion:^(NSString *desc, id result) {
        static NSDate *lastClickedLog = nil, *lastMissLog = nil;
        NSDate *n2 = [NSDate date];
        if ([desc hasPrefix:@"clicked"]) {
            // 打标记供引擎确认「参与按钮已真实点中」。Lynx 自绘面板 UI 树候选恒 0,
            // v2JoinLottery 的 UI 兜底永远失败;若不看这个标记,引擎会空转几十秒重试。
            sJoinClickedAt = n2;
            sPanelSeenAt = n2;
            if (!lastClickedLog || [n2 timeIntervalSinceDate:lastClickedLog] > 8.0) {
                lastClickedLog = n2;
                FuLog(@"H5注入:已点击参与按钮「%@」(等待 userHasOrdered 确认)", desc);
            }
        } else if ([desc isEqualToString:@"panel"]) {
            // 面板特征可见但没找到参与按钮(可能已参与/渲染中):记时间戳,
            // lotteryPanelShowing 用它做 4s 兜底,防止面板被误判关闭而 toggle 关掉。
            sPanelSeenAt = n2;
        } else if (![desc isEqualToString:@"none"]) {
            if (!lastMissLog || [n2 timeIntervalSinceDate:lastMissLog] > 15.0) {
                lastMissLog = n2;
                FuLog(@"H5注入未命中:%@", desc);
            }
        }
    }];
    return NO;
}

// H5 注入是否刚点中过「参与福袋」(5s 窗口)。引擎 v2JoinLottery 的 UI 兜底在
// Lynx 自绘面板里候选恒 0,只能靠这个标记确认「按钮真的点下去了」,否则空转几十秒。
+ (BOOL)joinClickedRecently {
    if (!sJoinClickedAt) return NO;
    return [[NSDate date] timeIntervalSinceDate:sJoinClickedAt] <= 5.0;
}

+ (void)resetJoinClicked {
    sJoinClickedAt = nil;
    sPanelSeenAt = nil;   // 新房间清掉上一房的面板特征缓存,防误判「面板已开」
}

// 深度命中点按:14:52 实测,清屏状态下 hitTest 返回 UITransitionView(窗口级过渡容器,
// 因为下层播放器视图被置为不可交互被 hitTest 跳过),触摸直接发给祖先容器——
// 而「点画面恢复 UI」的手势挂在播放器容器上,手势识别器只收「命中视图及其祖先」的
// 触摸,发给祖先它根本收不到,唤醒永远无效。
// 做法:无视 userInteractionEnabled,walk 整棵子树找「frame 包含该点的最深视图」,
// 把触摸发给最深视图——祖先(挂手势的容器)自然也能收到。
+ (BOOL)tapDeepestViewAtScreenPoint:(CGPoint)screenPoint {
    UIWindow *win = [self keyWindow];
    if (!win) return NO;
    __block UIView *best = nil;
    __block NSInteger bestDepth = -1;
    NSMutableArray *stack = [NSMutableArray arrayWithObject:win];
    NSMutableArray *depths = [NSMutableArray arrayWithObject:@0];
    while (stack.count) {
        UIView *v = stack.lastObject;
        NSInteger depth = [depths.lastObject integerValue];
        [stack removeLastObject];
        [depths removeLastObject];
        if (v.hidden || v.alpha < 0.05) continue;
        CGRect f = [v convertRect:v.bounds toView:win];
        if (!CGRectContainsPoint(f, screenPoint)) continue;
        if (f.size.width < 60 || f.size.height < 60) continue;
        if (depth > bestDepth) { bestDepth = depth; best = v; }
        if (depth > 40) continue;
        for (UIView *sub in v.subviews) {
            [stack addObject:sub];
            [depths addObject:@(depth + 1)];
        }
    }
    if (!best) return NO;
    FuLog(@"清屏唤醒:命中最深视图 %@ %@", NSStringFromClass([best class]), NSStringFromCGPoint(screenPoint));
    // 直接合成触摸,不走 tap:atPoint:——后者会先向上找 UIControl 发 sendActions,
    // 绕过手势路径;唤醒要的正是挂在播放器容器上的单击手势。
    CGPoint local = [best convertPoint:screenPoint fromView:win];
    return FuSynthesizeTap(best, local);
}

// 清屏画面唤醒:抖音双击/长按会隐藏所有 UI(福袋浮标/评论入口一起消失),
// 单击视频画面中上部可恢复。只在引擎确认「在直播间、可见文本为空、未发现福袋」
// 时调用,内部 6s 节流防连点(连点会触发点赞/进度拖动)。避开底部评论栏与顶部主播区。
+ (BOOL)wakeClearedLiveUI {
    static NSDate *lastWake = nil;
    NSDate *now = [NSDate date];
    if (lastWake && [now timeIntervalSinceDate:lastWake] < 6.0) return NO;
    lastWake = now;
    UIWindow *win = [self keyWindow];
    if (!win) return NO;
    CGFloat w = CGRectGetWidth(win.bounds), h = CGRectGetHeight(win.bounds);
    // y=42% 屏高:直播画面中部偏上,既避开顶部主播/关注区,也避开底部输入框/礼物栏。
    // 用深度命中而非 hitTest:清屏态下层视图不可交互,hitTest 会跳到窗口容器,
    // 手势挂在下层播放器视图上,发给容器无效(14:52 实测)。
    BOOL ok = [self tapDeepestViewAtScreenPoint:CGPointMake(w * 0.5, h * 0.42)];
    if (ok) FuLog(@"清屏画面:已单击视频画面唤醒 UI(福袋浮标/评论)");
    return ok;
}

// 0.7.27:开奖结果弹窗自动关闭。0.7.26 实测:福袋开奖后 H5 弹出
// 「没抽中福袋 送你一个好运气~ 100+人已参与，查看幸运观众 知道了」,
// 不自动关就挡住整个直播间——后续 H5 注入全是 nf(DOM 里只有弹窗文本),
// 福袋浮球点不到,第二个福袋也抢不了。
// 做法:JS 判定页面同时含弹窗特征词和「知道了」按钮,命中就全事件派发点击。
+ (void)dismissLotteryResultPopupViaJS {
    static NSDate *lastTry = nil;
    NSDate *now = [NSDate date];
    if (lastTry && [now timeIntervalSinceDate:lastTry] < 3.0) return;
    lastTry = now;
    [self dismissLotteryPopupExec:nil];
}

// 开奖瞬间强制关窗:不受 3s 节流限制,回调告知是否真的点中「知道了」
+ (void)dismissLotteryResultPopupForce:(void (^)(BOOL clicked))done {
    [self dismissLotteryPopupExec:done];
}

+ (void)dismissLotteryPopupExec:(void (^)(BOOL clicked))done {
    // 实测:中奖结果弹窗可能只有右上角 ❌ 图标,没有「知道了」文字。
    // 旧逻辑把「知道了」当硬门槛,直接 return 'nf',弹窗永远关不掉。
    // 新版:①任一结果特征词即认弹窗(不再要求"知道了");
    //      ②文字按钮 / ❌字符 / class 含 close 三路找关闭按钮;
    //      ③优先选「弹窗容器内」的按钮(inPop),避免误点礼物/任务面板的关闭键。
    NSString *js = @"(function(){"
        "function hasW(s){return s.indexOf('没抽中')>=0||s.indexOf('中奖记录')>=0||"
        " s.indexOf('恭喜中奖')>=0||s.indexOf('查看幸运观众')>=0||s.indexOf('好运气')>=0||"
        " s.indexOf('开奖结果')>=0||s.indexOf('未中奖')>=0||s.indexOf('再接再厉')>=0||"
        " s.indexOf('谢谢参与')>=0||s.indexOf('知道了')>=0;}"
        "var b=document.body,t=b?(b.innerText||b.textContent||''):'';"
        "if(!hasW(t))return 'nf';"
        "function inPop(e){var a=e,d=0;while(a&&d++<6){var s=a.innerText||a.textContent||'';"
        " if(hasW(s))return true;a=a.parentElement;}return false;}"
        "var nodes=document.querySelectorAll('button,a,div,span,p,i,em,[role=button]');"
        "var best=null,bt='',bs=0;"
        "var txt=['知道了','我知道了','确定','好的','关闭','领奖'];"
        "var ico=['×','✕','✖','✘','╳','x','X'];"
        "for(var i=0;i<nodes.length;i++){"
        " var e=nodes[i],r=e.getBoundingClientRect();"
        " if(r.width<=0||r.height<=0)continue;"
        " var ip=inPop(e),small=r.width<60&&r.height<60;"
        " var s=(e.innerText||e.textContent||'').replace(/\\s+/g,'');"
        " var c='';try{c=((e.className&&e.className.toString)?e.className.toString():'')"
        "  +' '+(e.getAttribute('aria-label')||'');}catch(ex){}"
        " var hit=0,label='';"
        " if(s.length<=2){for(var j=0;j<ico.length;j++){if(s===ico[j]){hit=ip?5:2;label=s;break;}}}"
        " if(!hit){for(var j2=0;j2<txt.length;j2++){"
        "  if(s===txt[j2]||(s.length<=8&&s.indexOf(txt[j2])>=0)){hit=ip?4:1;label=s;break;}}}"
        " if(!hit&&/close|dismiss|关闭/i.test(c)&&small){hit=ip?3:1;label='close';}"
        " if(hit&&(!best||hit>bs||(hit===bs&&s.length<bt.length))){best=e;bt=label||s||'close';bs=hit;}"
        "}"
        "if(!best)return 'nf';"
        "var rr=best.getBoundingClientRect();"
        "var o={clientX:rr.left+rr.width/2,clientY:rr.top+rr.height/2,bubbles:true,cancelable:true,view:window};"
        "var evs=['touchstart','touchend','mousedown','mouseup','click'];"
        "for(var k=0;k<evs.length;k++){try{best.dispatchEvent(new Event(evs[k],o));}catch(ex){}}"
        "try{best.click();}catch(ex){}"
        "return 'clicked:'+bt;"
        "})()";
    [self evalJSInPanelWebViews:js
                     completion:^(NSString *desc, id result) {
        BOOL clicked = [desc hasPrefix:@"clicked"];
        if (clicked) {
            static NSDate *lastOk = nil;
            NSDate *n2 = [NSDate date];
            if (!lastOk || [n2 timeIntervalSinceDate:lastOk] > 5.0) {
                lastOk = n2;
                FuLogKey(@"已关闭开奖结果弹窗(%@)", desc);
            }
        }
        // nf=无弹窗,none=无 WebView:静默,不打日志
        if (done) done(clicked);
    }];
}

// H5 面板 DOM 文本 dump(30s 节流):直接看 H5 页面里有什么文本,
// 对 WebView 面板比 a11y dump 有效得多——参与按钮的真实文案一目了然。
+ (void)dumpPanelDomOnce {    if (![self lotteryPanelShowing]) return;
    static NSDate *lastDump = nil;
    NSDate *now = [NSDate date];
    if (lastDump && [now timeIntervalSinceDate:lastDump] < 30.0) return;
    lastDump = now;
    NSString *js = @"(function(){var b=document.body;"
        "var t=b?(b.innerText||b.textContent||''):'';"
        "return t.replace(/\\s+/g,' ').substring(0,700);})()";
    [self evalJSInPanelWebViews:js
                     completion:^(NSString *desc, id result) {
        if ([result isKindOfClass:[NSString class]] && ((NSString *)result).length > 3) {
            FuLog(@"H5面板DOM文本:\n%@", result);
        } else {
            FuLog(@"H5面板DOM dump失败:%@", desc);
        }
    }];
}

// 收集一个无障碍节点的全部子元素。
// 0.7.21 关键升级:福袋面板是 WebView/H5,WebKit 把 DOM 暴露成嵌套无障碍树——
// 只看 view.accessibilityElements 数组永远拿不到按钮;必须同时走
// UIAccessibilityContainer 非正式协议(accessibilityElementCount/ElementAtIndex:)。
static NSArray *FuA11yChildrenOf(id node) {
    NSMutableArray *out = [NSMutableArray array];
    if (![node respondsToSelector:@selector(accessibilityLabel)]) return out;
    @try {
        if ([node respondsToSelector:@selector(accessibilityElements)]) {
            NSArray *arr = [node accessibilityElements];
            if ([arr isKindOfClass:[NSArray class]]) [out addObjectsFromArray:arr];
        }
        // UIAccessibilityContainer 非正式协议(WebKit H5 元素的核心暴露通道)
        if ([node respondsToSelector:@selector(accessibilityElementCount)] &&
            [node respondsToSelector:@selector(accessibilityElementAtIndex:)]) {
            NSInteger n = [(id)node accessibilityElementCount];
            if (n > 0 && n < 2000) {
                for (NSInteger i = 0; i < n; i++) {
                    id child = [(id)node accessibilityElementAtIndex:i];
                    if (child) [out addObject:child];
                }
            }
        }
    } @catch (NSException *e) { }
    return out;
}

// 无障碍元素查找(带下半屏过滤):命中即按 accessibilityFrame 中心坐标点按。
// 与 tapAccessibilityElementMatching 的区别:多了 minYRatio 过滤,
// 防止顶部悬浮条的「参与人数500+」无障碍元素被当成参与按钮误点。
+ (BOOL)tapA11yElementMatching:(NSArray<NSString *> *)keywords minYRatio:(CGFloat)minYRatio {
    UIWindow *win = [self keyWindow];
    if (!win) return NO;
    CGFloat minY = win.bounds.size.height * minYRatio;
    __block BOOL done = NO;
    // 深度遍历:根为窗口及其全部子节点,再递归 a11y 子树(0.7.21 支持嵌套容器)
    [self walkFrom:win block:^(UIView *view, NSInteger depth, BOOL *stop) {
        if (done) { *stop = YES; return; }
        NSMutableArray *queue = [NSMutableArray arrayWithObject:view];
        NSInteger guard = 0;
        while (queue.count && !done && guard++ < 3000) {
            id node = queue.firstObject;
            [queue removeObjectAtIndex:0];
            if (![node respondsToSelector:@selector(accessibilityLabel)]) continue;
            NSString *label = [node accessibilityLabel] ?: @"";
            if ([self matches:label keywords:keywords]) {
                CGRect frame = CGRectZero;
                @try {
                    if ([node respondsToSelector:@selector(accessibilityFrame)]) {
                        frame = [(id)node accessibilityFrame];
                    }
                } @catch (NSException *e) { }
                if (frame.size.width >= 8 && frame.size.height >= 8 && CGRectGetMidY(frame) >= minY) {
                    static NSDate *lastLog = nil;
                    NSDate *now = [NSDate date];
                    if (!lastLog || [now timeIntervalSinceDate:lastLog] > 5.0) {
                        lastLog = now;
                        FuLog(@"无障碍命中参与按钮「%@」%@(节点 %@)", label,
                              NSStringFromCGRect(frame), NSStringFromClass([node class]));
                    }
                    if ([self tapScreenPoint:CGPointMake(CGRectGetMidX(frame), CGRectGetMidY(frame))]) {
                        done = YES;
                        *stop = YES;
                        return;
                    }
                }
            }
            [queue addObjectsFromArray:FuA11yChildrenOf(node)];
        }
    }];
    return done;
}

// 坐标兜底(最后手段):福袋面板特征文本的无障碍元素可见时,
// 「参与福袋」按钮必然在其下方固定位置(半屏弹窗底部:水平居中、距窗口底 ~13%)。
// 特征不存在绝不盲点,防止误点直播间其他区域。
+ (BOOL)tapJoinButtonAtPanelBottom {
    UIWindow *win = [self keyWindow];
    if (!win) return NO;
    CGFloat H = win.bounds.size.height;
    __block BOOL featFound = NO;
    [self walkFrom:win block:^(UIView *view, NSInteger depth, BOOL *stop) {
        if (featFound) { *stop = YES; return; }
        NSMutableArray *queue = [NSMutableArray arrayWithObject:view];
        NSInteger guard = 0;
        while (queue.count && !featFound && guard++ < 3000) {
            id node = queue.firstObject;
            [queue removeObjectAtIndex:0];
            if (![node respondsToSelector:@selector(accessibilityLabel)]) continue;
            NSString *label = [node accessibilityLabel] ?: @"";
            if ([self matches:label keywords:@[@"参与条件", @"人已参加", @"已参加", @"已达条件", @"参与人数"]]) {
                CGRect frame = CGRectZero;
                @try {
                    if ([node respondsToSelector:@selector(accessibilityFrame)]) {
                        frame = [(id)node accessibilityFrame];
                    }
                } @catch (NSException *e) { }
                if (frame.size.width >= 8 && frame.size.height >= 8 && CGRectGetMidY(frame) >= H * 0.35) {
                    featFound = YES;
                    *stop = YES;
                    return;
                }
            }
            [queue addObjectsFromArray:FuA11yChildrenOf(node)];
        }
    }];
    if (!featFound) return NO;
    CGPoint p = CGPointMake(win.bounds.size.width / 2.0, H * 0.87);
    static NSDate *lastLog = nil;
    NSDate *now = [NSDate date];
    if (!lastLog || [now timeIntervalSinceDate:lastLog] > 5.0) {
        lastLog = now;
        FuLog(@"坐标兜底:福袋面板特征可见,点按底部按钮位置 %@", NSStringFromCGPoint(p));
    }
    return [self tapScreenPoint:p];
}

#pragma mark - 口令

+ (NSString *)extractCode {
    return [self extractCodeQuiet:NO];
}

// 判断一段文本是否像口令:含中文/字母/数字,长度适中,且不是纯界面提示噪音。
static BOOL FuLooksLikeCodeCandidate(NSString *s) {
    if (s.length < 2 || s.length > 20) return NO;
    // 0.7.15:过滤对象替换字符(表情占位符￼)、@提及消息、纯标点
    if ([s rangeOfString:@"￼"].location != NSNotFound) return NO;
    if ([s hasPrefix:@"@"]) return NO;
    // 必须含中文、字母或数字之一(排除纯符号/纯空格)
    BOOL hasUseful = NO;
    for (NSInteger i = 0; i < (NSInteger)s.length; i++) {
        unichar c = [s characterAtIndex:i];
        if ((c >= '0' && c <= '9') || (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c > 127) {
            hasUseful = YES;
            break;
        }
    }
    if (!hasUseful) return NO;
    return YES;
}

// 0.7.15:从官方数据模型提取口令(IDA 分析结论)。
// 数据流: IESLiveLotteryFloatingView.store → IESLiveLotteryStore.currentLottery
//        → conditions/conditionsArray/conditionsDetailArray → condition.content
// 福袋参与条件模型 HTSLiveLotteryCondition/LotteryCondition 的 content 字段,
// 在「发口令」类条件(type 标识)里就是官方口令文本。LotteryUserCondition.hasCommand
// 证明抖音内部把口令叫 command。protobuf 模型无 ObjC 方法,只能 KVC + ivar 校验。
+ (NSString *)extractCodeFromLotteryModel {
    static NSDate *lastTry = nil;
    static NSString *cached = nil;
    NSDate *now = [NSDate date];
    if (cached && lastTry && [now timeIntervalSinceDate:lastTry] < 3.0) return cached;
    lastTry = now;

    Class fvCls = objc_getClass("IESLiveLotteryFloatingView");
    if (!fvCls) { cached = nil; return nil; }
    UIWindow *win = [self keyWindow];
    if (!win) { cached = nil; return nil; }

    __block UIView *fv = nil;
    [self walkFrom:win block:^(UIView *view, NSInteger depth, BOOL *stop) {
        if ([view isKindOfClass:fvCls]) { fv = view; *stop = YES; }
    }];
    if (!fv) { cached = nil; return nil; }

    id store = nil, lottery = nil;
    @try {
        if ([fv respondsToSelector:@selector(store)]) store = [fv valueForKey:@"store"];
    } @catch (NSException *e) { store = nil; }
    static BOOL diagDumped = NO;
    if (!store) {
        if (!diagDumped) { diagDumped = YES; FuLog(@"数据模型诊断:未取到 store(浮动视图存在但 store 属性为空)"); }
        cached = nil; return nil;
    }

    @try {
        if ([store respondsToSelector:@selector(currentLottery)]) {
            lottery = [store valueForKey:@"currentLottery"];
        }
    } @catch (NSException *e) { lottery = nil; }
    if (!lottery) {
        if (!diagDumped) { diagDumped = YES; FuLog(@"数据模型诊断:store.currentLottery 为空(无进行中抽奖,或字段名不同)"); }
        cached = nil; return nil;
    }

    // 条件数组字段名探测(0.7.18:不再要求 _conditions ivar 存在——protobuf 模型
    // 字段存在继承的 _storage 里,class_copyIvarList 只能看到 _storage 甚至为空,
    // 所以直接对宽候选键做 valueForKey: 探测,异常即跳过)
    NSArray *conds = nil;
    NSString *hitKey = nil;
    NSArray *condKeys = @[@"conditions", @"conditionsArray", @"conditionsDetailArray",
                          @"lotteryConditions", @"conditionList", @"joinConditions",
                          @"detailArray", @"conditionsList", @"extraConditions"];
    for (NSString *key in condKeys) {
        @try {
            id v = [lottery valueForKey:key];
            if ([v isKindOfClass:[NSArray class]] && [(NSArray *)v count] > 0) { conds = v; hitKey = key; break; }
        } @catch (NSException *e) { }
    }
    if (!conds.count) {
        if (!diagDumped) {
            diagDumped = YES;
            // 一次性 dump:本类+父类链的 ivar 名 + property 名,定位真实条件字段
            NSMutableArray *ivNames = [NSMutableArray array];
            NSMutableArray *propNames = [NSMutableArray array];
            Class c = [lottery class];
            for (int depth = 0; c && depth < 4; depth++) {
                unsigned int cnt = 0;
                Ivar *ivs = class_copyIvarList(c, &cnt);
                for (unsigned int i = 0; i < cnt && i < 60; i++) {
                    [ivNames addObject:[NSString stringWithFormat:@"%s:%s",
                                        depth == 0 ? "self" : class_getName(c), ivar_getName(ivs[i])]];
                }
                if (ivs) free(ivs);
                unsigned int pcnt = 0;
                objc_property_t *props = class_copyPropertyList(c, &pcnt);
                for (unsigned int i = 0; i < pcnt && i < 60; i++) {
                    [propNames addObject:[NSString stringWithFormat:@"%s", property_getName(props[i])]];
                }
                if (props) free(props);
                c = class_getSuperclass(c);
            }
            FuLog(@"数据模型诊断:currentLottery(%@)候选键均无数组;ivars: %@;props: %@",
                  NSStringFromClass([lottery class]), ivNames, propNames);
        }
        cached = nil; return nil;
    }
    if (hitKey && !diagDumped) {
        diagDumped = YES;
        FuLog(@"数据模型诊断:命中条件字段「%@」(%lu 项)", hitKey, (unsigned long)conds.count);
    }

    // 逐条件读 content;type 一并打日志(首次)便于确认「发口令」条件的 type 值
    // 0.7.18:去掉 _content/_type ivar 前置条件(protobuf 模型 ivar 在 _storage 里看不到),
    // 直接 KVC 探测,异常即视为无该字段
    static BOOL dumpedConds = NO;
    NSMutableArray *candidates = [NSMutableArray array];
    for (id cond in conds) {
        if (![cond isKindOfClass:[NSObject class]]) continue;
        NSString *content = nil;
        NSNumber *type = nil;
        NSString *desc = nil;
        NSNumber *needDiamond = nil, *fansLevel = nil;
        @try { content = [cond valueForKey:@"content"]; } @catch (NSException *e) { }
        @try { type = [cond valueForKey:@"type"]; } @catch (NSException *e) { }
        // 0.7.25:Condition 模型(逆向确认 LotteryInfoRedisCache_Condition)还有
        // description_p(官方人话描述)/needDiamondCount/fansClubLevel 字段,
        // 运行时直接读官方描述,不用猜 type 数字语义。
        @try { desc = [cond valueForKey:@"description_p"]; } @catch (NSException *e) { }
        @try { needDiamond = [cond valueForKey:@"needDiamondCount"]; } @catch (NSException *e) { }
        @try { fansLevel = [cond valueForKey:@"fansClubLevel"]; } @catch (NSException *e) { }
        if (!dumpedConds) {
            FuLog(@"福袋条件: type=%@ content=%@ desc=%@ 需钻=%@ 团等级=%@",
                  type, content, desc, needDiamond, fansLevel);
        }
        if ([content isKindOfClass:[NSString class]]) {
            content = [content stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (FuLooksLikeCodeCandidate(content) && content.length >= 2 && content.length <= 20) {
                [candidates addObject:content];
            }
        }
    }
    dumpedConds = YES;
    if (!candidates.count) { cached = nil; return nil; }

    cached = candidates.firstObject;
    // 0.7.20:只在口令内容变化时打日志(此前每 3s 缓存过期就重打,同一口令刷屏)
    static NSString *lastLoggedCode = nil;
    if (![cached isEqualToString:lastLoggedCode]) {
        lastLoggedCode = cached;
        FuLog(@"数据模型口令:「%@」(共 %lu 个条件)", cached, (unsigned long)candidates.count);
    }
    return cached;
}

#pragma mark - 多条件福袋(0.7.25)

// 当前福袋的参与条件数组(Fragment→store→currentLottery→conditionsArray,兼容多候选键)
+ (NSArray *)currentLotteryConditions {
    id fragment = [self currentLotteryFragment];
    if (!fragment) return nil;
    id lottery = nil;
    @try { lottery = [fragment valueForKeyPath:@"store.currentLottery"]; } @catch (NSException *e) { }
    if (!lottery) return nil;
    for (NSString *key in @[@"conditionsArray", @"conditions", @"conditionsDetailArray",
                            @"lotteryConditions", @"conditionList", @"joinConditions"]) {
        @try {
            id v = [lottery valueForKey:key];
            if ([v isKindOfClass:[NSArray class]] && [(NSArray *)v count] > 0) return v;
        } @catch (NSException *e) { }
    }
    return nil;
}

// 单条件的官方描述串(desc 优先,content 兜底;Condition 模型逆向确认有 description_p)
static NSString *FuCondText(id cond) {
    NSString *desc = nil, *content = nil;
    @try { desc = [cond valueForKey:@"description_p"]; } @catch (NSException *e) { }
    @try { content = [cond valueForKey:@"content"]; } @catch (NSException *e) { }
    NSString *t = [desc isKindOfClass:[NSString class]] && desc.length ? desc : content;
    return [t isKindOfClass:[NSString class]] ? t : @"";
}

+ (NSString *)lotteryUnhandledConditionText {
    NSArray *conds = [self currentLotteryConditions];
    if (!conds.count) return nil;
    NSMutableArray *unhandled = [NSMutableArray array];
    for (id cond in conds) {
        if (![cond isKindOfClass:[NSObject class]]) continue;
        NSString *text = FuCondText(cond);
        NSNumber *type = nil, *fans = nil;
        @try { type = [cond valueForKey:@"type"]; } @catch (NSException *e) { }
        @try { fans = [cond valueForKey:@"fansClubLevel"]; } @catch (NSException *e) { }
        if (FuLooksLikeCodeCandidate(text)) continue;               // 口令评论:已自动完成
        if ([text containsString:@"关注"]) continue;                 // 关注:autoFollow 自动点
        if ([text containsString:@"粉丝团"] || fans.intValue > 0) {
            [unhandled addObject:[NSString stringWithFormat:@"加入粉丝团%@(需人工/可能扣钻)",
                                  fans.intValue > 0 ? [NSString stringWithFormat:@" 等级%ld", (long)fans.intValue] : @""]];
            continue;
        }
        if ([text containsString:@"分享"]) {
            [unhandled addObject:@"分享直播间(需人工分享)"];
            continue;
        }
        [unhandled addObject:[NSString stringWithFormat:@"未知条件 type=%@ desc=%@",
                              type, text.length ? text : @"?"]];
    }
    return unhandled.count ? [unhandled componentsJoinedByString:@";"] : nil;
}

+ (BOOL)lotteryHasFollowCondition {
    NSArray *conds = [self currentLotteryConditions];
    if (!conds.count) return NO;
    for (id cond in conds) {
        if (![cond isKindOfClass:[NSObject class]]) continue;
        NSString *text = FuCondText(cond);
        if (FuLooksLikeCodeCandidate(text)) continue;
        if ([text containsString:@"关注"]) return YES;
    }
    return NO;
}

// 精准点直播间主播区的「关注」按钮:精确文本匹配(排除「已关注」/评论文本/
// 勋章文案),位置限定顶部主播区(y<40%屏高)。UI 树找不到再走无障碍精确匹配。
+ (BOOL)tapFollowButtonForLottery {
    UIWindow *win = [self keyWindow];
    if (!win) return NO;
    CGFloat H = win.bounds.size.height;
    __block BOOL done = NO;
    [self walkFrom:win block:^(UIView *view, NSInteger depth, BOOL *stop) {
        if (done) { *stop = YES; return; }
        if (FuIsOwnChrome(view)) return;
        NSString *text = nil;
        if ([view isKindOfClass:[UILabel class]]) text = [(UILabel *)view text];
        else if ([view isKindOfClass:[UIButton class]]) text = [(UIButton *)view currentTitle];
        if (![text isEqualToString:@"关注"]) return;   // 精确匹配,已关注/点点关注等一律排除
        CGRect f = [view convertRect:view.bounds toView:nil];
        if (f.size.width < 10 || f.size.height < 8) return;
        if (CGRectGetMidY(f) > H * 0.4) return;
        if ([self tap:view]) { done = YES; *stop = YES; }
    }];
    if (done) return YES;
    // 无障碍兜底:精确 label 匹配 + 位置过滤
    UIWindow *w2 = [self keyWindow];
    if (!w2) return NO;
    NSMutableArray *queue = [NSMutableArray arrayWithObject:w2];
    NSInteger seen = 0;
    while (queue.count && seen++ < 3000 && !done) {
        id node = queue.firstObject;
        [queue removeObjectAtIndex:0];
        if (![node respondsToSelector:@selector(accessibilityLabel)]) continue;
        [queue addObjectsFromArray:FuA11yChildrenOf(node)];
        NSString *label = [node accessibilityLabel] ?: @"";
        if (![label isEqualToString:@"关注"]) continue;
        if (![node respondsToSelector:@selector(accessibilityFrame)]) continue;
        CGRect f = [(id)node accessibilityFrame];
        if (f.size.width < 10 || f.size.height < 8) continue;
        if (CGRectGetMidY(f) > H * 0.4) continue;
        if ([node respondsToSelector:@selector(accessibilityActivate)]) {
            @try {
                [(id)node accessibilityActivate];
                done = YES;
                FuLog(@"无障碍命中关注按钮「%@」%@", label, NSStringFromCGRect(f));
            } @catch (NSException *e) { }
        }
    }
    return done;
}

+ (NSString *)extractCodeQuiet:(BOOL)quiet {
    // 0.7.15:优先从官方数据模型取口令(最可靠,不依赖 UI 文本)。
    NSString *modelCode = [self extractCodeFromLotteryModel];
    if (modelCode.length) return modelCode;

    // 原生文本 + Lynx/H5 无障碍文本都要抓(福袋口令多在 H5 面板里)
    // 0.7.12:采集上限 220→400,口令文案常埋在弹幕后面,之前被截断。
    NSString *native = [self joinedTextsLimit:400] ?: @"";
    NSString *a11y = [self accessibilityTextsJoinedLimit:400] ?: @"";
    NSString *texts = native.length ? native : a11y;
    if (a11y.length && ![texts isEqualToString:a11y]) {
        texts = [texts stringByAppendingFormat:@" | %@", a11y];
    }
    if (!texts.length) {
        if (!quiet) FuLog(@"口令提取:无可见文本");
        return nil;
    }

    // 抖音口令文案有多种写法,按优先级依次尝试。
    // 0.7.12:每条 pattern 用「逐个候选令牌」扫描,而不是只取第一个匹配,
    // 因为第一个命中常常是噪音词(如「发送即可参与」里的「即可」)。
    NSArray<NSString *> *patterns = @[
        @"口令[^\\S\\n]*[:：]?[^\\S\\n]*([^\\s，,。；;|【】\\[\\]「」]{2,16})", // 口令: 8888 / 口令 8888
        @"评论口令[^\\S\\n]*[:：]?[^\\S\\n]*([^\\s，,。；;|【】\\[\\]「」]{2,16})",
        @"发送[【\\[「]?([^\\s，,。；;|】\\]」]{2,16})",          // 发送【8888】
        @"评论[^\\s]{0,4}[:：]?[^\\S\\n]*([^\\s，,。；;|]{2,16})", // 评论 8888 参与
        @"输入[^\\S\\n]*[:：]?[^\\S\\n]*([^\\s，,。；;|]{2,16})",  // 输入口令 8888
        @"弹幕[^\\S\\n]*[:：]?[^\\S\\n]*([^\\s，,。；;|]{2,16})",  // 弹幕 8888
        @"([A-Za-z0-9]{4,12})[^\\S\\n]*(?:参与|抽奖|口令|福袋)",   // 8888参与抽奖(码在前)
    ];
    NSArray *noise = @[@"参与", @"领取", @"开奖", @"点击", @"发送", @"评论", @"复制", @"输入",
                       @"福袋", @"即可", @"抽奖", @"口令", @"按钮", @"弹幕", @"关注", @"直播",
                       @"开始", @"结束", @"恭喜", @"输入", @"本场", @"房间", @"点赞"];

    for (NSString *pattern in patterns) {
        NSError *err = nil;
        NSRegularExpression *regex = [NSRegularExpression regularExpressionWithPattern:pattern
                                                                              options:0 error:&err];
        if (err || !regex) continue;
        NSArray<NSTextCheckingResult *> *matches = [regex matchesInString:texts options:0
                                                          range:NSMakeRange(0, texts.length)];
        for (NSTextCheckingResult *match in matches) {
            if (match.numberOfRanges < 2) continue;
            NSString *code = [texts substringWithRange:[match rangeAtIndex:1]];
            code = [code stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (!FuLooksLikeCodeCandidate(code)) continue;
            BOOL bad = NO;
            for (NSString *b in noise) {
                if ([code isEqualToString:b] || [code hasPrefix:b]) { bad = YES; break; }
            }
            if (bad) continue;
            for (NSString *suffix in @[@"参与", @"领取", @"即可", @"抽奖", @"评论", @"口令"]) {
                if ([code hasSuffix:suffix] && code.length > suffix.length) {
                    code = [code substringToIndex:code.length - suffix.length];
                }
            }
            if (code.length >= 2) {
                // 13:10:55 实测:参与阶段每拍(0.24s)都提取一次口令,同一结果
                // 5 秒刷 20 行「口令提取:…」。同口令 8s 内只报一次。
                static NSString *lastLoggedCode = nil;
                static NSDate *lastLoggedAt = nil;
                BOOL dup = lastLoggedCode && [lastLoggedCode isEqualToString:code] &&
                           lastLoggedAt &&
                           [[NSDate date] timeIntervalSinceDate:lastLoggedAt] < 8.0;
                if (!dup) {
                    FuLog(@"口令提取:「%@」← 模式 %@", code, pattern);
                    lastLoggedCode = code;
                    lastLoggedAt = [NSDate date];
                }
                return code;
            }
        }
    }
    // 0.7.17:弹幕推断独立开关(默认关)。关:只认官方数据模型/面板正则口令,
    // 不再从公屏聊天猜短语——热评刷屏(如主播口头禅)会被误当口令发出。
    if (fuDanmakuInferAllowed) {
        NSString *inferred = [self inferCodeFromDanmaku];
        if (inferred.length) return inferred;
    }

    // 0.7.25:不再 dump 未匹配文本(面板文本快照已移除——数据模型提取稳定后,
    // 该诊断既无用又会把 1124 字评论区内容刷进日志)
    return nil;
}

// 0.7.14:评论福袋的口令往往不是「口令:8888」这种格式,而是主播在公屏喊的一句话
// (如「交朋友，互互互」),观众刷屏参与。抖音会把相同评论聚合显示成
// 「XXX等N人在说 交朋友，互互互」,这是系统检测到的重复评论,是最强口令信号。
// 这里统计两类来源的出现次数,取频次最高且通过噪音校验的短语。
+ (NSString *)inferCodeFromDanmaku {
    NSString *texts = [self joinedTextsLimit:400] ?: @"";
    if (!texts.length) return nil;

    NSMutableDictionary<NSString *, NSNumber *> *aggFreq = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSNumber *> *chatFreq = [NSMutableDictionary dictionary];

    // 来源1:「等N人在说 XXX」聚合提示 —— 权重 3(系统已确认是重复评论)
    NSArray *aggPatterns = @[
        @"等\\d+人在说\\s*([^|]{2,20})",   // 天马星河等10人在说 交朋友，互互互
        @"等\\d+人[^|]{0,6}说\\s*([^|]{2,20})",
    ];
    for (NSString *pat in aggPatterns) {
        NSRegularExpression *re = [NSRegularExpression regularExpressionWithPattern:pat options:0 error:nil];
        for (NSTextCheckingResult *m in [re matchesInString:texts options:0 range:NSMakeRange(0, texts.length)]) {
            if (m.numberOfRanges < 2) continue;
            NSString *phrase = [[texts substringWithRange:[m rangeAtIndex:1]]
                                stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            // 截掉尾部的「 荣誉等级N级勋章」「 来了」等 UI 附加文本
            NSRange r = [phrase rangeOfString:@" 荣誉等级"];
            if (r.location != NSNotFound) phrase = [phrase substringToIndex:r.location];
            NSRange r2 = [phrase rangeOfString:@"荣誉等级"];
            if (r2.location != NSNotFound) phrase = [phrase substringToIndex:r2.location];
            phrase = [phrase stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (phrase.length >= 2 && phrase.length <= 16) {
                NSInteger old = aggFreq[phrase] ? [aggFreq[phrase] integerValue] : 0;
                aggFreq[phrase] = @(old + 3);
            }
        }
    }

    // 来源2:「用户名：评论」单条弹幕 —— 权重 1
    NSRegularExpression *re2 = [NSRegularExpression regularExpressionWithPattern:
                                @"[^|：:]{1,16}[：:]\\s*([^|]{2,20})" options:0 error:nil];
    for (NSTextCheckingResult *m in [re2 matchesInString:texts options:0 range:NSMakeRange(0, texts.length)]) {
        if (m.numberOfRanges < 2) continue;
        NSString *phrase = [[texts substringWithRange:[m rangeAtIndex:1]]
                            stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        NSRange r = [phrase rangeOfString:@" 荣誉等级"];
        if (r.location != NSNotFound) phrase = [phrase substringToIndex:r.location];
        NSRange r2 = [phrase rangeOfString:@"荣誉等级"];
        if (r2.location != NSNotFound) phrase = [phrase substringToIndex:r2.location];
        phrase = [phrase stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (phrase.length >= 2 && phrase.length <= 16) {
            NSInteger old = chatFreq[phrase] ? [chatFreq[phrase] integerValue] : 0;
            chatFreq[phrase] = @(old + 1);
        }
    }

    // 噪音:系统提示、礼物动作、通用寒暄,不能当口令
    NSArray *noise = @[@"来了", @"送人气票", @"送出", @"加入了直播间", @"分享了直播", @"点赞了",
                       @"本场点赞", @"关注", @"说点什么", @"荣誉等级", @"互互互互互", @"交朋友交朋友",
                       @"加粉丝团", @"关注主播", @"感谢", @"收到", @"好的", @"哈哈哈",
                       @"欢迎", @"早哇", @"早上好", @"下午好", @"晚上好", @"晚安", @"贴贴",
                       @"好看", @"漂亮", @"姐姐", @"美女", @"帅哥", @"点关注", @"不迷路",
                       @"一炮打响", @"热闹", @"捧场", @"支持", @"666", @"加油", @"点赞"];

    // 0.7.15:只有「等N人在说」聚合信号(aggFreq)才可信——普通聊天偶尔重复很常见,
    // 0.7.14 只靠普通弹幕重复就放行,抓到的全是「@xxx 欢迎呀」「哈哈」这类垃圾。
    // 聚合提示权重3/次,要求至少一次聚合(>=3);普通弹幕频次只作同分时的次序参考。
    NSString *best = nil;
    NSInteger bestScore = 0;
    for (NSString *phrase in aggFreq) {
        NSInteger score = [aggFreq[phrase] integerValue];
        if (score < 3) continue;                       // 至少出现一次聚合提示
        BOOL bad = NO;
        for (NSString *n in noise) {
            if ([phrase rangeOfString:n].location != NSNotFound) { bad = YES; break; }
        }
        if (bad) continue;
        if (!FuLooksLikeCodeCandidate(phrase)) continue;
        NSInteger chat = chatFreq[phrase] ? [chatFreq[phrase] integerValue] : 0;
        NSInteger total = score + chat;
        if (total > bestScore) { bestScore = total; best = phrase; }
    }
    if (best.length) {
        FuLog(@"弹幕口令推断:「%@」(权重 %ld)", best, (long)bestScore);
        return best;
    }
    // 0.7.18:无候选不再静默——节流打一条原因,方便用户理解为什么公屏刷屏却没有口令
    static NSTimeInterval lastNoCandLog = 0;
    NSTimeInterval now2 = [[NSDate date] timeIntervalSince1970];
    if (now2 - lastNoCandLog > 30.0) {
        lastNoCandLog = now2;
        FuLog(@"弹幕推断:无候选(本房间无「等N人在说」聚合信号,普通弹幕重复不单独放行)");
    }
    return nil;
}

#pragma mark - 评论注入

+ (NSArray<UIView *> *)editableViews {
    UIWindow *win = [self keyWindow];
    NSMutableArray<UIView *> *result = [NSMutableArray array];
    if (!win) return result;
    [self walkFrom:win block:^(UIView *view, NSInteger depth, BOOL *stop) {
        if ([view isKindOfClass:[UITextField class]]) {
            UITextField *f = (UITextField *)view;
            if (f.isUserInteractionEnabled && !f.secureTextEntry) [result addObject:f];
        } else if ([view isKindOfClass:[UITextView class]]) {
            UITextView *t = (UITextView *)view;
            if (t.isEditable && t.isUserInteractionEnabled) [result addObject:t];
        }
    }];
    return result;
}

#pragma mark - 评论注入(0.7.19 全异步:主线程零 runMode 忙等)

// 0.7.18 实测惨案:同步版在主线程 [[NSRunLoop mainRunLoop] runMode:beforeDate:]
// 忙等(等输入框 8×0.15s + 发送验证 0.8s + 收起复查 0.6s×2,单次最长 ~3.2s)。
// 引擎 tick 是挂在 Default mode 的 1s NSTimer,runMode 等待期间被重入 → tick 又发
// 评论 → 再次 runMode 忙等 → 无限递归,主线程永久卡死(用户看到的是:滑动/点击/
// 悬浮球全部无响应,只有直播画面还在动——渲染线程不归主线程管)。
// 0.7.19 铁律:评论链路任何等待一律 dispatch_after 轮询,主线程绝不忙等;
// 另加 busy 重入守卫双保险。

static BOOL sCommentBusy = NO;

+ (void)injectComment:(NSString *)text completion:(void (^)(BOOL ok))completion {
    if (!text.length) { if (completion) completion(NO); return; }
    if (sCommentBusy) {
        FuLog(@"评论注入进行中,本次调用跳过(防重入守卫)");
        if (completion) completion(NO);
        return;
    }
    sCommentBusy = YES;

    if ([self editableViews].count) {
        [self writeAndSendComment:text
                       completion:^(BOOL ok) {
                           sCommentBusy = NO;
                           if (completion) completion(ok);
                       }];
        return;
    }

    // 输入框未展开:点「说点什么」入口,输入面板弹出后 UITextView 才出现。
    UIView *entry = nil;
    for (UIView *v in [self viewsMatching:@[@"说点什么", @"说点什么...", @"聊两句", @"发弹幕"] limit:6]) {
        if ([self tap:v]) { entry = v; break; }
    }
    BOOL tappedA11y = NO;
    if (!entry) {
        tappedA11y = [self tapAccessibilityElementMatching:@[@"说点什么", @"聊两句"]];
    }
    if (!entry && !tappedA11y) {
        FuLog(@"评论注入失败:没有可编辑输入框,且未找到「说点什么」入口");
        [self dumpInputDiagnosticsOnce];
        sCommentBusy = NO;
        if (completion) completion(NO);
        return;
    }
    FuLog(@"已点评论入口展开输入框,异步等待输入面板…");
    // 异步轮询(0.15s×8)等输入框出现,每拍之间主线程照常处理事件/tick
    [self pollEditableRemain:8
                        then:^{
                            if (![self editableViews].count) {
                                FuLog(@"评论注入失败:点了入口但输入框仍未出现");
                                [self dumpInputDiagnosticsOnce];
                                sCommentBusy = NO;
                                if (completion) completion(NO);
                                return;
                            }
                            [self writeAndSendComment:text
                                           completion:^(BOOL ok) {
                                               sCommentBusy = NO;
                                               if (completion) completion(ok);
                                           }];
                        }];
}

// dispatch_after 轮询:输入框出现或拍数用尽时回调(主线程零忙等)
+ (void)pollEditableRemain:(NSInteger)remain then:(void (^)(void))then {
    if (!then) return;
    if ([self editableViews].count || remain <= 0) { then(); return; }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.15 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [self pollEditableRemain:remain - 1 then:then];
    });
}

// 输入框已出现:写文本 + 点发送(同步无等待),发送结果异步验证
+ (void)writeAndSendComment:(NSString *)text completion:(void (^)(BOOL ok))completion {
    NSArray *editables = [self editableViews];
    NSArray *preferredKeys = @[@"说点什么", @"评论", @"聊", @"发弹幕"];
    UIView *target = nil;
    for (UIView *view in editables) {
        NSString *hint = nil;
        if ([view isKindOfClass:[UITextField class]]) hint = ((UITextField *)view).placeholder;
        if (!hint.length) hint = view.accessibilityLabel;
        if ([self matches:hint keywords:preferredKeys]) { target = view; break; }
    }
    if (!target) target = editables.firstObject;

    // 0.7.16:写入文本后用合成触摸真实点「发送」按钮(真实事件链)
    if ([target isKindOfClass:[UITextField class]]) {
        UITextField *field = (UITextField *)target;
        field.text = text;
        [field sendActionsForControlEvents:UIControlEventEditingChanged];
    } else {
        UITextView *textView = (UITextView *)target;
        textView.text = text;
        // textViewDidChange: 是可选协议方法,delegate 没实现时直接发消息会 unrecognized selector
        if ([textView.delegate respondsToSelector:@selector(textViewDidChange:)]) {
            [textView.delegate textViewDidChange:textView];
        }
    }
    // 验证写入(自定义输入框可能吞掉 text setter)
    NSString *written = nil;
    if ([target isKindOfClass:[UITextField class]]) written = ((UITextField *)target).text;
    else written = ((UITextView *)target).text;
    if (![written isEqualToString:text]) {
        FuLog(@"评论注入失败:文本未真正写入输入框");
        if (completion) completion(NO);
        return;
    }

    BOOL tapped = NO;
    UIButton *send = [self findSendControl];
    if (send) tapped = [self tap:send];
    if (!tapped) {
        for (UIView *view in [self viewsMatching:@[@"发送"] limit:4]) {
            if ([self tap:view]) { tapped = YES; break; }
        }
    }
    if (!tapped && [target isKindOfClass:[UITextField class]]) {
        UITextField *field = (UITextField *)target;
        UIResponder *delegate = (UIResponder *)field.delegate;
        if ([delegate respondsToSelector:@selector(textFieldShouldReturn:)]) {
            [(id<UITextFieldDelegate>)field.delegate textFieldShouldReturn:field];
            tapped = YES;
        }
    }
    if (!tapped) {
        FuLog(@"评论注入失败:文本已填但未找到发送按钮");
        [self dismissCommentComposerRemain:2 done:nil];
        if (completion) completion(NO);
        return;
    }

    // 0.7.19:发送验证异步化——0.8s 后查输入框是否清空(发送成功会被清空),
    // 等待期间主线程照常跑,tick/触摸/渲染互不阻塞。
    __weak UIView *wTarget = target;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.8 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        UIView *t = wTarget;
        NSString *after = nil;
        if (t) {
            if ([t isKindOfClass:[UITextField class]]) after = ((UITextField *)t).text;
            else if ([t isKindOfClass:[UITextView class]]) after = ((UITextView *)t).text;
        }
        BOOL ok = (after.length == 0);
        if (ok) {
            FuLog(@"评论已真实发送(输入框已清空)");
        } else {
            FuLog(@"评论发送存疑:输入框文本未清空,可能未真正发出");
        }
        [self dismissCommentComposerRemain:2 done:nil];
        if (completion) completion(ok);
    });
}

// 0.7.19 异步收起评论输入面板:点一次「取消」,0.6s 后复查,仍展开且还有轮次就再点。
// 14:33/15:19 实测重大教训:【永远不搜「收起」】——抖音直播间的弹幕「收起」按钮
// 就在底部交互条容器里(和输入框同一容器层级,面板容器限定排除不掉它),
// 被误点后弹幕+右侧整排图标(含福袋浮标)全部收起,且收起态跨房间粘滞,
// 划走后下一间看起来像"清屏"(点一下屏幕才恢复)。评论输入面板的关闭按钮只有
// 「取消」,搜它一个就够了。
+ (void)dismissCommentComposerRemain:(NSInteger)remain done:(void (^)(void))done {
    NSArray<UIView *> *edits = [self editableViews];
    if (!edits.count) { if (done) done(); return; }
    // 输入面板容器:editable 控件向上最多 3 层的祖先。「取消」按钮一定和
    // 输入框在同一个 composer 容器里。
    NSMutableArray<UIView *> *panels = [NSMutableArray array];
    for (UIView *edit in edits) {
        UIView *panel = edit.superview;
        for (NSInteger up = 0; panel && up < 3; up++, panel = panel.superview) {
            if (![panels containsObject:panel]) [panels addObject:panel];
        }
    }
    BOOL closed = NO;
    // 只搜「取消」,绝不含「收起」——弹幕收起按钮与输入框同容器,搜了必误点
    for (UIView *v in [self viewsMatching:@[@"取消"] limit:6]) {
        BOOL inPanel = NO;
        for (UIView *panel in panels) {
            if ([v isDescendantOfView:panel]) { inPanel = YES; break; }
        }
        if (!inPanel) continue;   // 面板外的「取消」绝不碰
        // 双保险:候选中心点必须真的落在面板容器 frame 内。容器链若因层级意外放宽,
        // 这里能拦住面板外的同名按钮。
        CGRect candF = [v convertRect:v.bounds toView:nil];
        BOOL inPanelFrame = NO;
        for (UIView *panel in panels) {
            CGRect pf = [panel convertRect:panel.bounds toView:nil];
            if (CGRectContainsPoint(pf, CGPointMake(CGRectGetMidX(candF), CGRectGetMidY(candF)))) {
                inPanelFrame = YES;
                break;
            }
        }
        if (!inPanelFrame) continue;
        if ([self tap:v]) { closed = YES; break; }
    }
    if (!closed) {
        // 无障碍兜底同样限定在面板容器内,理由同上
        UIWindow *win = [self keyWindow];
        __block BOOL a11yHit = NO;
        for (UIView *panel in panels) {
            NSArray *elements = panel.accessibilityElements;
            if (![elements isKindOfClass:[NSArray class]]) continue;
            for (id el in elements) {
                if (![el respondsToSelector:@selector(accessibilityLabel)]) continue;
                NSString *label = [el accessibilityLabel] ?: @"";
                // 同样只认「取消」,绝不含「收起」
                if ([label rangeOfString:@"取消"].location == NSNotFound) continue;
                if (![el respondsToSelector:@selector(accessibilityFrame)]) continue;
                CGRect frame = [el accessibilityFrame];
                if (frame.size.width < 8 || frame.size.height < 8) continue;
                if ([self tapScreenPoint:CGPointMake(CGRectGetMidX(frame), CGRectGetMidY(frame))]) {
                    a11yHit = YES;
                    break;
                }
            }
            if (a11yHit) break;
        }
        (void)win;
        closed = a11yHit;
    }
    if (!closed) {
        FuLog(@"提示:未找到收起按钮,评论输入面板请手动点「取消」关闭");
        if (done) done();
        return;
    }
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        if ([self editableViews].count && remain > 1) {
            [self dismissCommentComposerRemain:remain - 1 done:done];
        } else {
            if ([self editableViews].count) {
                FuLog(@"提示:评论输入面板未能自动收起,请手动点「取消」关闭");
            }
            if (done) done();
        }
    });
}

// 0.7.15:输入框定位失败时,节流 dump 视图树里疑似输入控件的类名,
// 用于确认抖音评论框的真实类型(自定义控件时据此扩展 editableViews)。
+ (void)dumpInputDiagnosticsOnce {
    static NSDate *lastDump = nil;
    NSDate *now = [NSDate date];
    if (lastDump && [now timeIntervalSinceDate:lastDump] < 10.0) return;
    lastDump = now;
    UIWindow *win = [self keyWindow];
    if (!win) return;
    NSMutableSet *names = [NSMutableSet set];
    [self walkFrom:win block:^(UIView *view, NSInteger depth, BOOL *stop) {
        NSString *cls = NSStringFromClass([view class]);
        if ([cls rangeOfString:@"ext" options:NSCaseInsensitiveSearch].location != NSNotFound ||
            [cls rangeOfString:@"ield"].location != NSNotFound ||
            [cls rangeOfString:@"nput"].location != NSNotFound ||
            [cls rangeOfString:@"omment"].location != NSNotFound ||
            [cls rangeOfString:@"ompose"].location != NSNotFound) {
            [names addObject:cls];
        }
    }];
    if (names.count) {
        FuLog(@"输入框诊断:疑似控件类 %@", [names allObjects]);
    } else {
        FuLog(@"输入框诊断:视图树中无 text/field/input/compose 类控件");
    }
}

+ (UIButton *)findSendControl {
    UIWindow *win = [self keyWindow];
    if (!win) return nil;
    __block UIButton *hit = nil;
    [self walkFrom:win block:^(UIView *view, NSInteger depth, BOOL *stop) {
        if (![view isKindOfClass:[UIButton class]]) return;
        UIButton *btn = (UIButton *)view;
        NSString *title = [btn titleForState:UIControlStateNormal] ?: btn.currentTitle;
        NSString *label = btn.accessibilityLabel;
        if ([self matches:title keywords:@[@"发送", @"Send"]] || [self matches:label keywords:@[@"发送", @"Send"]]) {
            if (btn.isUserInteractionEnabled && !btn.hidden) {
                hit = btn;
                *stop = YES;
            }
        }
    }];
    return hit;
}

#pragma mark - 福袋原生通道(0.7.21)

// 方法⑤数据源:Tweak.x hook IESLiveLotteryFragment 时登记实例。
// Fragment 是直播间福袋业务组件,持有 store(currentLottery 口令/参与状态)与
// lotteryItemClick(官方"点福袋"入口)。进新房间会触发新的 componentMount,自然更新。
// (登记表静态声明前移到 looksLikeLiveRoom 前,那边要用它判"是否还在直播间")

+ (void)noteLotteryFragment:(id)fragment {
    if (!fragment) return;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ sLotteryFragments = [NSMutableArray array]; });
    @try {
        if (![fragment isKindOfClass:objc_getClass("IESLiveLotteryFragment")]) return;
        if (![sLotteryFragments containsObject:fragment]) {
            [sLotteryFragments insertObject:fragment atIndex:0];   // 最新的排最前
            if (sLotteryFragments.count > 4) [sLotteryFragments removeLastObject];
            FuLog(@"已登记福袋Fragment实例(共 %lu 个)", (unsigned long)sLotteryFragments.count);
        }
    } @catch (NSException *e) { }
}

+ (id)currentLotteryFragment {
    // 取当前房间的福袋 Fragment。可见性只是「优先级」,不是硬门槛:
    // 实测(11:41:33)Fragment 已 componentMount 登记,但浮标异步渲染还没挂到 window,
    // 旧逻辑直接 continue → hasModel=NO → 引擎判「无福袋」过早划走,福袋根本没等到。
    // 切房后旧 Fragment 缓存的问题改由 componentUnmount→forgetLotteryFragment 清理,
    // 再加引擎 stepSwipe 的「剩余时间回升」校验兜底,不再靠浮标可见性一刀切。
    UIWindow *win = [self keyWindow];
    id fallback = nil;   // 浮标还没上屏,但 store 还在的实例(最可能是当前房刚加载)
    for (id f in sLotteryFragments ?: @[]) {
        @try {
            if (![f respondsToSelector:@selector(store)] || ![f valueForKey:@"store"]) continue;
            UIView *floatView = nil;
            @try { floatView = [f valueForKey:@"lotteryFloatingView"]; } @catch (NSException *e) { }
            if ([floatView isKindOfClass:[UIView class]] &&
                (floatView.window == win || floatView.superview != nil)) {
                return f;   // 浮标在窗口上:当前房间,最可信
            }
            // 浮标不存在或暂时不在窗口(清屏/数据未渲染):作为兜底候选。
            // 实测(12:42:00)Fragment 已 componentMount 登记,但浮标未上屏且
            // store.currentLottery 还在异步加载(nil)——旧逻辑 `if(!lottery)continue`
            // 把它过滤成 hasModel=NO,引擎立刻判「无福袋」划走,福袋根本没等到。
            // 现在切房清理靠 componentUnmount→forgetLotteryFragment(已验证每个房间
            // 只剩 1 个实例),不再靠这里的 lottery 非空保护。数据是否就绪交给 Analyze
            // 的「数据就绪闸门」判定,这里只要实例还活着且未开奖就算当前房间候选。
            id lottery = [f valueForKeyPath:@"store.currentLottery"];
            BOOL alreadyDrawn = NO;
            if (lottery) {
                id drawn = nil;
                @try { drawn = [lottery valueForKey:@"realDrawTime"]; } @catch (NSException *e) { }
                if ([drawn isKindOfClass:[NSDate class]]) alreadyDrawn = YES;
                if ([drawn isKindOfClass:[NSNumber class]] && [drawn longLongValue] > 0) alreadyDrawn = YES;
            }
            if (!alreadyDrawn && !fallback) fallback = f;
        } @catch (NSException *e) { }
    }
    return fallback;
}

+ (void)forgetLotteryFragment:(id)fragment {
    if (!fragment) return;
    @synchronized (sLotteryFragments ?: [NSNull null]) {
        [sLotteryFragments removeObjectIdenticalTo:fragment];
    }
}

// 方法④:悬浮球按钮本体。比合成触摸点整个 FloatingView 更精准
// (FloatingView 自身点按坐标在图标区,lotteryButton 才是可点热区)
+ (UIView *)lotteryFloatingButton {
    Class fvCls = objc_getClass("IESLiveLotteryFloatingView");
    if (!fvCls) return nil;
    UIWindow *win = [self keyWindow];
    if (!win) return nil;
    __block UIView *button = nil;
    [self walkFrom:win block:^(UIView *view, NSInteger depth, BOOL *stop) {
        if (![view isKindOfClass:fvCls]) return;
        @try {
            id btn = [view valueForKey:@"lotteryButton"];
            if ([btn isKindOfClass:[UIView class]] && ![(UIView *)btn isHidden]) {
                button = (UIView *)btn;
                *stop = YES;
            }
        } @catch (NSException *e) { }
    }];
    return button;
}

// 面板显示状态直读(IDA 40.2.0 逆向实锤):
// p_openWebViewWithUrl: 经 IESLiveInternalRouter openHybridWithScheme: 打开面板后
// setHybridLotteryPanel: 把面板控制器记进 Fragment 偏移88 的【weak】ivar;
// 面板关闭、控制器释放时 weak 引用自动置 nil。
// → hybrid 非 nil = 面板控制器存活 = 面板大概率在屏,这是本版本最可靠的信号。
// hybridLotteryPanel 取 view:它是路由产物,不一定是 VC,respondsToSelector 判别。
+ (BOOL)lotteryPanelShowing {
    NSDate *now = [NSDate date];
    id fragment = [self currentLotteryFragment];
    if (!fragment) return NO;
    id hybrid = nil;
    @try { hybrid = [fragment valueForKey:@"hybridLotteryPanel"]; } @catch (NSException *e) { }
    if (hybrid) {
        UIView *hv = nil;
        @try {
            if ([hybrid respondsToSelector:@selector(view)]) {
                hv = [hybrid performSelector:@selector(view)];
            }
        } @catch (NSException *e) { }
        if (hv) return !hv.hidden && hv.window != nil;   // 能取到 view 就以上屏为准
        return YES;   // 控制器存活但 view 懒加载/非 VC:按在屏处理,避免重复开面板
    }
    // hybrid 为 nil 且 JS 近 4s 见过面板特征(H5 已加载)也按在屏处理
    if (sPanelSeenAt && [now timeIntervalSinceDate:sPanelSeenAt] < 4.0) return YES;
    return NO;
}

// 方法⑤:直调 Fragment.lotteryItemDidClick——IDA 40.2.0 反编译实锤:
// 老入口 lotteryItemClick(0x21872b7c) 只发埋点 livesdk_anchor_lottery_click,
// 【不打开任何面板】——之前 6 次直调全是无效空转,面板从未打开过!
// 真正入口链:lotteryItemDidClick(0x21875a54,无参,非 toggle)
//   →(status<2)→ p_checkAuthorizationAndShowLotteryPanelWithParams:(0x21873364)
//   → p_realOpenLotteryPanelWithParams:(0x21873768)
//   → IESLiveInternalRouter openHybridWithScheme: 打开面板。
// 直调 lotteryItemDidClick 不含 toggle 逻辑,面板开着也不会被它关掉。
+ (BOOL)invokeFragmentLotteryItemClick {
    NSDate *now = [NSDate date];
    if ([self lotteryPanelShowing]) {
        static NSDate *lastSkipLog = nil;
        if (!lastSkipLog || [now timeIntervalSinceDate:lastSkipLog] > 5.0) {
            lastSkipLog = now;
            FuLog(@"福袋面板已展开(hybrid 在屏),跳过直调");
        }
        return NO;
    }
    // 面板打开是异步的(hybrid 创建 + H5 加载),3s 冷却防连点重复开面板
    static NSDate *lastCallAt = nil;
    if (lastCallAt && [now timeIntervalSinceDate:lastCallAt] < 3.0) return NO;
    // 防御上限保留:新一轮由 resetLotteryOpenAttempts 清零
    if (sLotteryOpenAttempts >= 6) return NO;
    id fragment = [self currentLotteryFragment];
    if (!fragment) return NO;
    SEL sel = NSSelectorFromString(@"lotteryItemDidClick");
    BOOL selOk = [fragment respondsToSelector:sel];
    id arg = nil;
    if (!selOk) {
        // 兜底:走鉴权直达链(内部处理授权引导后 p_realOpenLotteryPanelWithParams:)
        sel = NSSelectorFromString(@"p_checkAuthorizationAndShowLotteryPanelWithParams:");
        selOk = [fragment respondsToSelector:sel];
        arg = nil;
    }
    if (!selOk) {
        FuLog(@"直调失败:Fragment 既无 lotteryItemDidClick 也无 p_checkAuthorization...");
        sLotteryOpenAttempts = 6;   // 不再重试
        return NO;
    }
    @try {
        lastCallAt = now;
        sLotteryOpenAttempts += 1;
        if (arg || sel == NSSelectorFromString(@"p_checkAuthorizationAndShowLotteryPanelWithParams:")) {
            ((void (*)(id, SEL, id))objc_msgSend)(fragment, sel, arg);
        } else {
            ((void (*)(id, SEL))objc_msgSend)(fragment, sel);
        }
        FuLog(@"已直调 Fragment.lotteryItemDidClick 打开福袋面板(%ld/6)", (long)sLotteryOpenAttempts);
        return YES;
    } @catch (NSException *e) {
        FuLog(@"lotteryItemDidClick 直调失败:%@", e.name);
        return NO;
    }
}

// 进房/新一轮清零 lotteryItemClick 直调计数(配合 6 次上限,防 toggle 死循环)
+ (void)resetLotteryOpenAttempts {
    sLotteryOpenAttempts = 0;
}

// 划走前收尾:若福袋面板还开着(hybridLotteryPanel weak ivar 存活且 view 在屏),
// 全屏浮层会盖住下一间——看起来像"清屏"。在面板子树内找「关闭/收起」按钮点掉,
// 绝不碰面板外视图(找不到就不动,面板归属房间容器,切台后通常随房间关闭)。
+ (BOOL)closeLotteryPanelIfOpen {
    id fragment = [self currentLotteryFragment];
    if (!fragment) return NO;
    id hybrid = nil;
    @try { hybrid = [fragment valueForKey:@"hybridLotteryPanel"]; } @catch (NSException *e) { }
    if (!hybrid) return NO;
    UIView *hv = nil;
    @try {
        if ([hybrid respondsToSelector:@selector(view)]) {
            hv = [hybrid performSelector:@selector(view)];
        }
    } @catch (NSException *e) { }
    if (!hv || !hv.window || hv.hidden) return NO;
    for (UIView *v in [self viewsMatching:@[@"关闭", @"收起", @"取消"] limit:8]) {
        if ([v isDescendantOfView:hv] && [self tap:v]) {
            FuLog(@"划走前已关闭福袋面板(面板子树内点「关闭」)");
            return YES;
        }
    }
    FuLog(@"划走前:福袋面板在屏但没找到关闭按钮,交由切台收尾");
    return NO;
}

// 面板展开时的无障碍树 dump(节流 30s):
// 0.7.21 实测 a11y 深度遍历从未命中「参与福袋」——H5 元素的真实 label/载体形态未知。
// dump 前 60 个节点(label+类名),直接看清 WebView 把参与按钮暴露成了什么。
+ (void)dumpPanelA11yOnce {
    if (![self lotteryPanelShowing]) return;
    static NSDate *lastDump = nil;
    NSDate *now = [NSDate date];
    if (lastDump && [now timeIntervalSinceDate:lastDump] < 30.0) return;
    lastDump = now;
    UIWindow *win = [self keyWindow];
    if (!win) return;
    NSMutableString *out = [NSMutableString string];
    NSMutableArray *queue = [NSMutableArray arrayWithObject:win];
    NSInteger seen = 0;
    NSInteger labeled = 0;
    while (queue.count && seen < 3000 && labeled < 60) {
        id node = queue.firstObject;
        [queue removeObjectAtIndex:0];
        seen += 1;
        if (![node respondsToSelector:@selector(accessibilityLabel)]) continue;
        [queue addObjectsFromArray:FuA11yChildrenOf(node)];
        NSString *label = [node accessibilityLabel];
        if (!label.length) continue;
        labeled += 1;
        CGRect frame = CGRectZero;
        @try {
            if ([node respondsToSelector:@selector(accessibilityFrame)]) {
                frame = [(id)node accessibilityFrame];
            }
        } @catch (NSException *e) { }
        [out appendFormat:@"「%@」%@ %@\n", label,
              NSStringFromClass([node class]), NSStringFromCGRect(frame)];
    }
    if (labeled) {
        FuLog(@"面板无障碍树dump(%ld个带标签节点):\n%@", (long)labeled, out);
    } else {
        FuLog(@"面板无障碍树dump:遍历 %ld 节点无一有 label(H5 自绘/未暴露)", (long)seen);
    }
}

// 参与状态直读:store.currentLottery.userHasOrdered(YES=已参与过本福袋)
+ (NSNumber *)lotteryUserHasOrdered {
    id fragment = [self currentLotteryFragment];
    if (!fragment) return nil;
    @try {
        id lottery = [fragment valueForKeyPath:@"store.currentLottery"];
        if (!lottery) return nil;
        id ordered = [lottery valueForKey:@"userHasOrdered"];
        if ([ordered isKindOfClass:[NSNumber class]]) return ordered;
    } @catch (NSException *e) { }
    return nil;
}

+ (NSNumber *)lotteryCandidateState {
    id fragment = [self currentLotteryFragment];
    if (!fragment) return nil;
    @try {
        id lottery = [fragment valueForKeyPath:@"store.currentLottery"];
        if (!lottery) return nil;
        id st = [lottery valueForKey:@"candidateState"];
        if ([st isKindOfClass:[NSNumber class]]) return st;
    } @catch (NSException *e) { }
    return nil;
}

// 15:55 IDA 实锤(倒计时不准的根因):LotteryInfo.remainTime 只是服务器**下发时刻**
// 的静态快照(protobuf),不走表、不递减,还叠加网络延迟——福袋挂 5 分钟后它还是老值。
// 官方权威计算是 IESLiveLotteryStore.getCurrentLotteryRemainTime(0x2187b978):
//   remain_ms = (drawTime - serverCurrentTime)*1000 - 本地流逝*1000,负值钳 0
// 每次调用实时算,自带本地流逝校正。直调它(毫秒→秒),快照只做兜底。
+ (NSNumber *)lotteryRemainSeconds {
    id fragment = [self currentLotteryFragment];
    if (!fragment) return nil;
    @try {
        id lottery = [fragment valueForKeyPath:@"store.currentLottery"];
        if (!lottery) return nil;
        // 首选:store 官方实时剩余(毫秒)。lottery 存在时返回 0 = 开奖临界,是真实值。
        id store = nil;
        @try { store = [fragment valueForKey:@"store"]; } @catch (NSException *e) { }
        SEL remainSel = NSSelectorFromString(@"getCurrentLotteryRemainTime");
        if (store && [store respondsToSelector:remainSel]) {
            long long ms = ((long long (*)(id, SEL))objc_msgSend)(store, remainSel);
            if (ms <= 0) return @0;
            return @(ms / 1000);
        }
        // 兜底1:remainTime 快照(仅 store 方法不可用时,值可能偏大,注释已说明)
        id remain = [lottery valueForKey:@"remainTime"];
        if ([remain isKindOfClass:[NSNumber class]] && [remain longLongValue] > 0) {
            long long v = [remain longLongValue];
            // 单位防御:福袋最长约 10 分钟,超过 24h 必然不是秒(按毫秒折算)
            if (v > 86400) v /= 1000;
            return @(v);
        }
        // 兜底2:drawTime(Unix 秒时间戳)- 当前时间(含服务器时差,仅兜底)
        id draw = [lottery valueForKey:@"drawTime"];
        if ([draw isKindOfClass:[NSNumber class]] && [draw longLongValue] > 0) {
            long long diff = [draw longLongValue] - (long long)[NSDate date].timeIntervalSince1970;
            if (diff > 0) return @(diff);
        }
    } @catch (NSException *e) { }
    return nil;
}

// 0.7.26:开奖判定。只认 realDrawTime(NSDate 或 Unix 时间戳)——
// 0.7.27 修正:去掉 status>=2 判定,实测出现 candidateState=2(语义未知),
// status 字段语义未确认,避免把"进行中"误判成"已开奖"而误报未中奖。
+ (BOOL)lotteryHasDrawn {
    id fragment = [self currentLotteryFragment];
    if (!fragment) return NO;
    @try {
        id lottery = [fragment valueForKeyPath:@"store.currentLottery"];
        if (!lottery) return NO;
        id drawn = [lottery valueForKey:@"realDrawTime"];
        if ([drawn isKindOfClass:[NSDate class]]) return YES;
        if ([drawn isKindOfClass:[NSNumber class]] && [drawn longLongValue] > 0) return YES;
    } @catch (NSException *e) { }
    return NO;
}

// 0.7.26:开奖摘要。luckyUsersArray 是中奖名单,数量可直读;
// 名单元素是否有可与自己比对的 userId 字段待实测确认(先只报数量)。
+ (NSString *)lotteryDrawSummary {
    id fragment = [self currentLotteryFragment];
    if (!fragment) return nil;
    @try {
        id lottery = [fragment valueForKeyPath:@"store.currentLottery"];
        if (!lottery) return nil;
        NSArray *lucky = [lottery valueForKey:@"luckyUsersArray"];
        id realCnt = [lottery valueForKey:@"realLuckyCount"];
        if ([realCnt isKindOfClass:[NSNumber class]] && [realCnt integerValue] > 0) {
            return [NSString stringWithFormat:@"(中奖名单 %ld 人)", (long)[realCnt integerValue]];
        }
        if ([lucky isKindOfClass:[NSArray class]] && lucky.count > 0) {
            return [NSString stringWithFormat:@"(中奖名单 %lu 人)", (unsigned long)lucky.count];
        }
        return @"(中奖名单为空)";
    } @catch (NSException *e) { }
    return nil;
}

#pragma mark - 切台

+ (BOOL)switchToNextRoom {
    UIWindow *win = [self keyWindow];
    if (!win) return NO;
    __block UIScrollView *best = nil;
    __block CGFloat bestArea = 0;
    [self walkFrom:win block:^(UIView *view, NSInteger depth, BOOL *stop) {
        if (![view isKindOfClass:[UIScrollView class]]) return;
        UIScrollView *sv = (UIScrollView *)view;
        CGSize size = sv.bounds.size;
        if (size.width < 200 || size.height < 200) return;
        if (sv.contentSize.height <= size.height * 1.2) return;
        // 只认纵向信息流:横向内容更宽的是轮播/横滑分页器,在它身上动 y 会把画面左右扯歪
        if (sv.contentSize.width > size.width * 1.05) return;
        CGFloat area = size.width * size.height;
        if (area > bestArea) {
            bestArea = area;
            best = sv;
        }
    }];
    if (!best) {
        FuLog(@"切台失败:未找到可翻页的信息流容器");
        return NO;
    }

    CGFloat pageH = best.bounds.size.height > 100 ? best.bounds.size.height : 600.0;
    CGFloat pageW = best.bounds.size.width;
    CGFloat maxY = MAX(0, best.contentSize.height - best.bounds.size.height);

    // x 归位到最近的横向分页边界:切台前若有横向半滑/亚像素残留,pager 回弹会让画面左右歪
    CGFloat targetX = best.contentOffset.x;
    if (pageW > 1) {
        targetX = round(best.contentOffset.x / pageW) * pageW;
        targetX = MAX(0, MIN(targetX, MAX(0, best.contentSize.width - pageW)));
    }

    // y 落整页边界,而不是当前 offset + 一屏:半滑状态下那样加会落在两页中间,回弹画面就是斜的
    NSInteger pageIdx = (NSInteger)ceil(best.contentOffset.y / pageH);
    CGFloat nextY = (CGFloat)(pageIdx + 1) * pageH;
    if (nextY > maxY) nextY = maxY;
    if (nextY <= best.contentOffset.y + 1) {
        nextY = best.contentOffset.y + pageH;   // 已到 maxY:强翻一屏,由 pager 自行 clamp
    }

    FuLog(@"切台:偏移 (%.0f,%.0f) → (%.0f,%.0f)",
          best.contentOffset.x, best.contentOffset.y, targetX, nextY);
    [best setContentOffset:CGPointMake(targetX, nextY) animated:YES];

    // 16:10 IDA 实锤(划走后下一间清屏的根因):抖音直播翻页有一套自定义生命周期回调
    // innerFeedWillEndDragging:withVelocity:targetContentOffset: / innerFeedDidEndDecelerating:,
    // 由用户拖拽驱动;新房间控件的显示挂在 innerFeedDidEndDecelerating: 上。
    // setContentOffset:animated: 只会触发 UIScrollView 标准 delegate 回调,
    // innerFeed 系列永远不来 → 新房间交互层(danmaku/评论/右排图标)停在隐藏态 = 清屏。
    // 补救:动画结束后,按官方会触发的顺序手动补发标准结束回调 + innerFeed 结束回调。
    __weak UIScrollView *pager = best;
    __weak id dlg = best.delegate;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        UIScrollView *sv = pager;
        if (!sv) return;
        id delegate = dlg;
        SEL scrollAnim = NSSelectorFromString(@"scrollViewDidEndScrollingAnimation:");
        SEL didDecel = NSSelectorFromString(@"scrollViewDidEndDecelerating:");
        SEL innerDecel = NSSelectorFromString(@"innerFeedDidEndDecelerating:");
        FuLog(@"切台容器:%@ · 代理:%@",
              NSStringFromClass([sv class]),
              delegate ? NSStringFromClass([delegate class]) : @"nil");
        void (*send)(id, SEL, id) = (void (*)(id, SEL, id))objc_msgSend;
        if (delegate && [delegate respondsToSelector:scrollAnim]) {
            send(delegate, scrollAnim, sv);
        }
        if (delegate && [delegate respondsToSelector:didDecel]) {
            send(delegate, didDecel, sv);
        }
        if ([sv respondsToSelector:innerDecel]) {
            send(sv, innerDecel, sv);
        }
        if (delegate && [delegate respondsToSelector:innerDecel]) {
            send(delegate, innerDecel, sv);
        }
    });
    return YES;
}

@end
