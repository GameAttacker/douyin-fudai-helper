//
//  Tweak.x
//  抖音福袋助手 —— hook 入口
//  目标: 抖音 40.7.0 (com.ss.iphone.ugc.Aweme), 主二进制 AwemeCore.framework
//
//  注入面尽量窄:福袋参与/口令/切台全部走视图层级自动化(FudaiScan),
//  这里只做两件事:
//    ① 设置页注入面板入口(新/旧两套设置体系都挂,仅设置首页)
//    ② App 启动完成后拉起引擎与悬浮球
//
//  设置页类名取自 40.7.0 实测(AWESettingPageBaseController / AWEGeneralSettingViewController
//  是新旧两套; AWESettingsTableViewController 是 40.7.0 起的 DUX 自定义导航栏版本)。
//

#import "FudaiConfig.h"
#import "FudaiEngine.h"
#import "FudaiPanel.h"
#import "FudaiUI.h"
#import "FudaiScan.h"
#import "FudaiScan+V2.h"
#import <UIKit/UIKit.h>

#pragma mark - 福袋 Fragment 登记(0.7.21 方法⑤数据源)

// IESLiveLotteryFragment 是直播间福袋业务组件:进房间 componentMount 创建,
// 持有 store(口令/参与状态)与 lotteryItemClick(官方"点福袋"入口)。
// hook 登记实例后,FudaiScan 可直调其方法/直读其状态,不再依赖 UI 猜测。
%hook IESLiveLotteryFragment

- (void)componentMount {
    %orig;
    [FudaiScan noteLotteryFragment:(id)self];
}

- (void)setStore:(id)store {
    %orig;
    [FudaiScan noteLotteryFragment:(id)self];
}

// 切房间时组件卸载,立即从登记列表移除——否则旧房间的福袋 store 一直在,
// currentLotteryFragment 会返回旧福袋(剩余时间连续递减、反复划走同一福袋)。
- (void)componentUnmount {
    [FudaiScan forgetLotteryFragment:(id)self];
    %orig;
}

%end

// 参与 JSB 观察钩子:福袋面板(WebView)里「参与福袋」按钮的 native 落点。
// 手动参与一次福袋时,日志会打出真实的 type/lotteryId 值——
// 拿到 type 语义后,插件即可构造 ParamModel 直调,彻底绕开 UI。
// V2:直播间红包元素登记。AWEPlayInteractionPineappleRedPacketElement 是
// 直播间「钻石红包」按钮的原生元素,持有 socialRedPacketManager 与 model,
// 可直读 redPacketStatusOnAweme:/redPacketSubTypeWithAweme:,比文本快照可靠。
%hook AWEPlayInteractionPineappleRedPacketElement

- (void)viewDidLoad {
    %orig;
    [FudaiScan noteRedPacketElement:(id)self];
}

- (void)p_updateRedPacketButtonWithStatus:(NSInteger)status {
    %orig;
    [FudaiScan noteRedPacketElement:(id)self];
}

%end

// 免费红包(粉丝团/口令红包)挂件登记。IDA 40.2.0 实锤:
// AWEPlayInteractionLeftFansRedpacketElement.openRedpacket(0x1697afa8) 是完整领取入口
// ——埋点 + loading + 领取请求,回调直接 setIsOpenedRedpacket:/setRpReceiveCondition:,
// 全程无需再点任何弹窗按钮。之前只 hook 了 Pineapple(钻石红包),
// 免费红包挂件完全没覆盖 → 用户看到的「免费红包不会抢」。
%hook AWEPlayInteractionLeftFansRedpacketElement

- (void)viewDidLoad {
    %orig;
    [FudaiScan noteFreeRedPacketElement:(id)self];
}

- (void)viewController_didEndDisplaying {
    %orig;
    [FudaiScan forgetFreeRedPacketElement:(id)self];
}

%end

// 直播间红包 Fragment 登记(12-03 IDA 实锤:IESLiveRedEnvelopeFragment,69 方法):
//   smallRedEnvelopeView —— 挂件原生视图(类链 IESLiveRedEnvelopeLynxBaseView,
//                           其 onTapped(0x228d379c) 是点击处理器,转发 self.action 回调,
//                           直调 = 真人点击挂件,不依赖合成触摸命中 Lynx)
//   envelopeShowing      —— 大红包弹窗在屏标志
// 09:32 实测合成触摸点挂件 5 次弹窗起不来 → 改走直调 onTapped。
%hook IESLiveRedEnvelopeFragment

- (void)componentMount {
    %orig;
    [FudaiScan noteRedEnvelopeFragment:(id)self];
}

- (void)componentUnmount {
    [FudaiScan forgetRedEnvelopeFragment:(id)self];
    %orig;
}

%end

// 直播间红包 Store + 网络 API 的观察 hook 已迁移到 FudaiScan 的运行时惰性 hook
// (ensureRedEnvelopeRuntimeHooks,IDA 反编译实锤链路后重写):
//   Lynx「抢」→ HTSRedEnvelopeStore.requestReceiveWithBoxIds:result:count:reqType:
//   → IESLiveRevenuePlayRedEnvelopeAPIImpl.requestLuckyBoxReceiveApiWithReqType:
//     boxIds:completion: → POST /luckybox/receive/
// 15:36 实测 Logos %hook 对 HTSRedEnvelopeStore 全程零输出(HTS framework 晚于
// %ctor 加载,类查找落空)→ 引擎每拍 ensure,类加载后运行时 hook 一次,并支持
// 自学习:手动抢一次拿到真实 reqType/boxIds 后,插件可原生直抢绕过 UI。

%hook IESLiveLotteryActionMethodImpl

- (void)callWithParamModel:(id)param completionHandler:(id)handler {
    @try {
        id type = [param valueForKey:@"type"];
        id lid = [param valueForKey:@"lotteryId"];
        id refresh = [param valueForKey:@"refreshEnable"];
        FuLog(@"[JSB观察] LotteryAction type=%@ lotteryId=%@ refresh=%@(手动参与时记下 type 值)",
              type, lid, refresh);
        // get_result_extra_info 是开奖结果拉取事件:16:46/15:39 两次实测都精确出现在
        // 开奖时刻。官方开奖后 realDrawTime 不一定置位(16:46 实测快照 drawn 恒 NO,
        // 引擎在阶段A空等 2.7 分钟,第二波福袋只倒计时不参与),以此事件作权威开奖信号。
        if ([type isKindOfClass:[NSString class]] &&
            [(NSString *)type isEqualToString:@"get_result_extra_info"]) {
            [FudaiScan noteDrawEvent];
        }
    } @catch (NSException *e) {
        FuLog(@"[JSB观察] 参数读取失败:%@", e.name);
    }
    %orig;
}

%end

#pragma mark - 设置页入口

static const NSInteger kFudaiEntryTag = 209528;

static void FudaiAddSettingEntry(UIViewController *vc) {
    @try {
        if (!vc.navigationItem) return;
        if (vc.navigationItem.rightBarButtonItem) return;
        UINavigationController *nav = vc.navigationController;
        if (nav && nav.viewControllers.count > 1) return;
        UIBarButtonItem *item = [[UIBarButtonItem alloc]
            initWithImage:FuSymbol(@"gift.fill", 17)
                    style:UIBarButtonItemStylePlain
                   target:[FudaiPanel shared]
                   action:@selector(spOpenFromSettings)];
        item.tintColor = FuPink();
        vc.navigationItem.rightBarButtonItem = item;
    } @catch (NSException *e) {
        NSLog(@"[Fudai] 设置页入口注入失败:%@", e);
    }
}

// 40.7.0 设置首页用 DUX 自定义导航栏,rightBarButtonItem 不渲染:
// 兜底注入右下角悬浮按钮,不依赖任何导航栏 API。
static void FudaiAddFloatingEntry(UIViewController *vc) {
    @try {
        if (!vc.isViewLoaded || !vc.view.window) return;
        if ([vc.view viewWithTag:kFudaiEntryTag]) return;
        UIButton *btn = [UIButton buttonWithType:UIButtonTypeSystem];
        btn.tag = kFudaiEntryTag;
        [btn setImage:FuSymbol(@"gift.fill", 17) forState:UIControlStateNormal];
        btn.tintColor = [UIColor whiteColor];
        btn.backgroundColor = FuPink();
        btn.layer.cornerRadius = 17.0;
        btn.layer.cornerCurve = kCACornerCurveContinuous;
        btn.translatesAutoresizingMaskIntoConstraints = NO;
        [vc.view addSubview:btn];
        [NSLayoutConstraint activateConstraints:@[
            [btn.widthAnchor constraintEqualToConstant:34],
            [btn.heightAnchor constraintEqualToConstant:34],
            [btn.trailingAnchor constraintEqualToAnchor:vc.view.safeAreaLayoutGuide.trailingAnchor constant:-16],
            [btn.bottomAnchor constraintEqualToAnchor:vc.view.safeAreaLayoutGuide.bottomAnchor constant:-20],
        ]];
        [btn addTarget:[FudaiPanel shared]
                action:@selector(spOpenFromSettings)
      forControlEvents:UIControlEventTouchUpInside];
    } @catch (NSException *e) {
        NSLog(@"[Fudai] 设置页悬浮入口注入失败:%@", e);
    }
}

%hook AWESettingPageBaseController

- (void)viewDidLoad {
    %orig;
    FudaiAddSettingEntry((UIViewController *)self);
}

%end

%hook AWEGeneralSettingViewController

- (void)viewDidLoad {
    %orig;
    FudaiAddSettingEntry((UIViewController *)self);
}

%end

%hook AWESettingsTableViewController

- (void)viewDidAppear:(BOOL)animated {
    %orig;
    FudaiAddSettingEntry((UIViewController *)self);
    FudaiAddFloatingEntry((UIViewController *)self);
}

%end

#pragma mark - 启动

// V2:面板 UI 完全不变,只把启动的引擎换成状态机版 FudaiEngine
// 正常时机(DidFinishLaunching 后 1.2s)拉起一次,再加一条 3s 兜底,
// 覆盖「插件注入晚于 App 启动通知」的场景(relaxin 下偶发)。
static void FudaiBootstrap(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        [[FudaiEngine shared] start];
        [[FudaiPanel shared] setup];
    });
}

static void FudaiInit(void) {
    @autoreleasepool {
        NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier];
        if (![bundleID isEqualToString:@"com.ss.iphone.ugc.Aweme"]) return;

        [[FudaiConfig shared] reload];
        FuLog(@"注入成功:抖音 %@ (%@) · 插件 v%@", bundleID, FUDAI_BUILD, FUDAI_VER);

        FudaiBootstrap();

        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidFinishLaunchingNotification
                                                          object:nil
                                                           queue:nil
                                                      usingBlock:^(NSNotification *note) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.2 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                [[FudaiEngine shared] start];
                [[FudaiPanel shared] setup];
            });
        }];
    }
}

%ctor {
    FudaiInit();
}
