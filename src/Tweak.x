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

// 直播间红包 Store 登记 + 领取链路观察(12-03 IDA 实锤:HTSRedEnvelopeStore,129 方法):
//   requestReceiveWithBoxIds:result:count:reqType: —— 原生领取网络 API(Lynx「抢」最终调它)
//   handleReceivedRedEnvelope:isByHand:message: —— 红包推送到达入口(模型类名在这里暴露)
// 打点目的:用户手动抢一次红包,日志即可拿到真实 boxIds/count/reqType 与红包模型类名,
// 下一步就能绕过 Lynx 触摸直接调 API 抢(合成触摸对 Lynx 热区不可靠,10:44 实测连点 8 次无效)。
%hook HTSRedEnvelopeStore

- (void)componentMount {
    %orig;
    [FudaiScan noteRedEnvelopeStore:(id)self];
}

- (void)componentUnmount {
    [FudaiScan forgetRedEnvelopeStore:(id)self];
    %orig;
}

- (void)requestReceiveWithBoxIds:(id)boxIds result:(id)result
                           count:(long long)count reqType:(long long)reqType {
    FuLog(@"[领取请求] boxIds=%@ count=%lld reqType=%lld result=%@",
          boxIds, count, reqType, result);
    %orig;
}

// 领取结果处理(IDA: p_dealWithRedEnvelopResult:now:nativeTimeInterval: 0x22689988)。
// 手动/自动抢的结果都从这里过——拿到 result 结构就能给引擎做「抢到了/没抢到」反馈。
- (void)p_dealWithRedEnvelopResult:(id)result now:(id)now
                 nativeTimeInterval:(long long)ti {
    FuLog(@"[领取结果] result=%@ now=%@ ti=%lld", result, now, ti);
    %orig;
}

- (void)handleReceivedRedEnvelope:(id)envelope isByHand:(BOOL)byHand message:(id)message {
    FuLog(@"[红包到达] 模型=%@ isByHand=%d envelope=%@",
          NSStringFromClass([envelope class]), byHand, envelope);
    %orig;
}

%end

// 红包网络 API(12-03 IDA 缓存实锤:IESLiveRevenuePlayRedEnvelopeAPIImpl,5 方法)。
// 15:36 实测用户手动抢一次,[领取请求](Store.requestReceiveWithBoxIds)零输出
// → Lynx「抢」走的不是 Store,而是这里的 requestLuckyBoxReceiveApiWithReqType:
// boxIds:completion:(LuckyBox 命名与挂件系统一致)。打点拿真实 reqType/boxIds,
// 登记实例为原生直抢铺路。
%hook IESLiveRevenuePlayRedEnvelopeAPIImpl

- (void)fetchAllRedEnvelopesWithRoomId:(id)roomId {
    [FudaiScan noteRedEnvelopeAPI:(id)self];
    FuLog(@"[红包API] fetchAll roomId=%@", roomId);
    %orig;
}

- (void)requestLuckyboxShortTouchApiWithRoomId:(id)roomId {
    [FudaiScan noteRedEnvelopeAPI:(id)self];
    %orig;
}

- (void)requestLuckyBoxReceiveApiWithReqType:(long long)reqType boxIds:(id)boxIds
                                  completion:(id)completion {
    [FudaiScan noteRedEnvelopeAPI:(id)self];
    FuLog(@"[领取API] reqType=%lld boxIds=%@", reqType, boxIds);
    %orig;
}

%end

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
