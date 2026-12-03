//
//  FudaiScan.h
//  视图层级武器库:窗口/顶层 VC 探测、关键词取视图、点按、口令提取、评论注入、切台
//
//  设计取向:全部走公开 UIKit 语义(递归取视图 + target-action / accessibilityActivate),
//  不依赖抖音私有 API,版本升级不会因方法签名变化而崩;找不到就返回 NO,由引擎降级。
//

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import "FudaiConfig.h"

#ifndef FudaiScan
#define FudaiScan   Fu4
#endif

/// 插件自有 UI(面板/悬浮球/横幅)的保留 tag 区间。
/// 面板开着时,自家文案(「评论口令自动发送」「口令已发送:xxx」日志等)
/// 会被扫描器当成直播间文本,进而误抽口令/误判中奖;walkFrom 会整棵跳过这个区间的子树。
extern const NSInteger FudaiUITagMin;
extern const NSInteger FudaiUITagMax;
extern BOOL FuIsOwnChrome(UIView *view);

@interface FudaiScan : NSObject

#pragma mark - 环境

/// keyWindow(iOS13+ 多 scene,遍历所有 window 取 isKeyWindow)
+ (UIWindow *)keyWindow;

/// 当前顶层控制器(穿透 presentedViewController / 导航栈 / tab)
+ (UIViewController *)topViewController;

/// 顶层 VC 的类名链(自身 → 父类,最多 4 层),用于直播间判定与日志
+ (NSString *)topViewControllerClassChain;

/// 疑似身处抖音直播间(类名链含 Live/Room,或层级里出现直播间专属视图类)
+ (BOOL)looksLikeLiveRoom;

#pragma mark - 视图检索

/// 递归匹配文本(标题/label/占位/无障碍标签)包含任一关键词的视图;limit<=0 表示不限
+ (NSArray<UIView *> *)viewsMatching:(NSArray<NSString *> *)keywords limit:(NSInteger)limit;

/// 当前窗口可见文本快照(去重,限 limit 条)
+ (NSString *)joinedTextsLimit:(NSInteger)limit;

/// 是否还有匹配关键词的可见视图
+ (BOOL)hasVisibleViewMatching:(NSArray<NSString *> *)keywords;

#pragma mark - 交互

/// 点按:优先最近的 UIControl(target-action),其次 accessibilityActivate
+ (BOOL)tap:(UIView *)view;

/// 找到并点按第一个匹配关键词的可交互视图
+ (BOOL)tapFirstMatching:(NSArray<NSString *> *)keywords;

/// 参与按钮专用:只点屏幕下半部分的候选(排除顶部悬浮条「参与人数N」)。
/// minYRatio 为屏幕高度比例(如 0.35 表示只认 y>35% 屏幕高度的按钮)。
+ (BOOL)tapJoinButtonMatching:(NSArray<NSString *> *)keywords minYRatio:(CGFloat)minYRatio;

/// 从可见文本里抽口令(形如「口令:8888」),抽不到返回 nil
+ (NSString *)extractCode;

#pragma mark - 福袋原生通道(0.7.21 逆向成果,四层兜底的④⑤级)

/// Tweak.x hook IESLiveLotteryFragment 后登记实例(setLotteryFloatingView:/componentMount 时调用)
+ (void)noteLotteryFragment:(id)fragment;

/// 方法④:KVC 直取 IESLiveLotteryFloatingView.lotteryButton(悬浮球按钮本体,真实 UIView)
+ (UIView *)lotteryFloatingButton;

/// 方法⑤:直调 Fragment.lotteryItemDidClick(IDA 实锤的真实开面板入口;
/// 老入口 lotteryItemClick 只发埋点不开面板),内部带 3s 冷却与面板在开判定
+ (BOOL)invokeFragmentLotteryItemClick;

/// 清零 lotteryItemClick 本轮直调次数(进房/新一轮调用,防 toggle 死循环)
+ (void)resetLotteryOpenAttempts;

/// 划走前收尾:福袋面板在屏(hybridLotteryPanel 存活且 view 上窗)时,
/// 在面板子树内找「关闭/收起」按钮点掉,防全屏浮层盖住下一间(看起来像"清屏")。
/// 真的发了关闭动作返回 YES,否则 NO。
+ (BOOL)closeLotteryPanelIfOpen;

/// 参与状态直读:fragment.store.currentLottery.userHasOrdered(YES=已参与,nil=未知)
+ (NSNumber *)lotteryUserHasOrdered;

/// 参与状态直读:candidateState 原始值(nil=未知;逆向参考:==3 为候选/已参与态)
+ (NSNumber *)lotteryCandidateState;
/// 当前福袋距开奖剩余秒数。优先直调 Store.getCurrentLotteryRemainTime(官方实时算,
/// 自带本地流逝校正);兜底 remainTime 快照(服务器下发时静态值,可能偏大)。
+ (NSNumber *)lotteryRemainSeconds;
/// 本福袋是否已开奖(realDrawTime 出现或 status 进入开奖态)
+ (BOOL)lotteryHasDrawn;
/// 开奖摘要(如「中奖名单 12 人」;未开奖返回 nil)
+ (NSString *)lotteryDrawSummary;
/// 开奖事件打点:Tweak.x 观察 JSB type=get_result_extra_info(开奖时刻精确出现)时调用
+ (void)noteDrawEvent;
/// 近 windowSec 秒内出现过开奖事件(权威开奖信号,快照 realDrawTime 可能滞后不置位)
+ (BOOL)drawEventRecently:(NSTimeInterval)windowSec;

/// 免费红包(粉丝团/口令红包挂件,IDA: AWEPlayInteractionLeftFansRedpacketElement)登记/清理
+ (void)noteFreeRedPacketElement:(id)element;
+ (void)forgetFreeRedPacketElement:(id)element;
/// 免费红包快照:hasElement(窗口上有挂件)/opened(已领取)/buttonText
+ (NSDictionary *)v2FreeRedPacketSnapshot;
/// 直调挂件 openRedpacket 领取(3s 冷却,每房 3 次上限,进房调 resetFreeRedPacketAttempts)
+ (BOOL)v2GrabFreeRedPacket;
+ (void)resetFreeRedPacketAttempts;
/// H5 自动点「知道了」关闭开奖结果弹窗(防弹窗挡住后续福袋参与;3s 节流)
+ (void)dismissLotteryResultPopupViaJS;
/// 开奖瞬间的强制关闭:0 节流,回调告知是否真的点到(known=YES),供引擎触发新一轮判定
+ (void)dismissLotteryResultPopupForce:(void (^)(BOOL clicked))done;

/// 0.7.25 多条件福袋:当前福袋无法自动完成的条件描述(nil=全部可自动处理或字段未就绪)。
/// 分类依据官方 description_p/内容:口令评论→自动发;关注→自动点(看 autoFollow 开关);
/// 分享/粉丝团/未知类型→无法自动完成,如实报告。
+ (NSString *)lotteryUnhandledConditionText;

/// 当前福袋条件里是否含「关注」类条件(供引擎按 autoFollow 开关自动点关注)
+ (BOOL)lotteryHasFollowCondition;

/// 精准点直播间主播区的「关注」按钮(精确文本匹配,排除「已关注」/评论/勋章文本)
+ (BOOL)tapFollowButtonForLottery;

/// 静默版:抽不到不打「未匹配」日志(供参与前每拍抓取,避免刷屏)
+ (NSString *)extractCodeQuiet:(BOOL)quiet;

/// 弹幕口令推断放行开关(默认关;引擎按配置同步。关时只认官方数据模型/面板正则口令)
+ (void)setDanmakuInferAllowed:(BOOL)allowed;
+ (BOOL)danmakuInferAllowed;

/// 从公屏弹幕的高频短语推断口令(评论福袋口令常是主播喊的一句话,
/// 如「交朋友互互互」,被大量观众重复,并出现在「等N人在说」聚合提示里)。
+ (NSString *)inferCodeFromDanmaku;

/// 把文字灌进直播间评论输入框并发送(异步;0.7.19 起主线程零阻塞)。
/// 结果经 completion 回调(主线程),ok=YES 表示输入框已清空、评论真实发出。
/// 0.7.18 实测:同步版在主线程 runMode 忙等(最长 ~3s),期间 1s tick 被
/// runloop 重入 → tick 再调注入 → 无限递归,整个 UI 永久卡死(画面能动因为
/// 渲染线程还活着)。0.7.19 全链路改 dispatch_after 轮询,主线程绝不忙等。
+ (void)injectComment:(NSString *)text completion:(void (^)(BOOL ok))completion;

/// 切到下一个直播(inertia 滚动信息流);失败返回 NO
+ (BOOL)switchToNextRoom;
+ (BOOL)tapFirstViewOfClassNameHint:(NSString *)hint;

#pragma mark - 文本提取

/// 视图自身承载的文本(label.text / button title / 输入框文本 / 无障碍标签)
+ (NSString *)textOfView:(UIView *)view;

#pragma mark - V2 引擎复用入口(原实现在本文件 .m,这里放开可见性)

/// H5 注入直接点面板参与按钮(已验证成功的 0.7.26 通道)
+ (BOOL)tapJoinButtonViaJS:(NSArray<NSString *> *)keywords;
/// 面板底部参与按钮(UI 树兜底)
+ (BOOL)tapJoinButtonAtPanelBottom;
/// 清屏画面唤醒:单击视频画面中上部,让抖音显示被隐藏的福袋浮标/评论等 UI。
/// 仅在可见文本为空且未发现福袋时调用,内部自带节流。返回是否成功发出触摸。
+ (BOOL)wakeClearedLiveUI;

/// H5 注入是否刚点中过「参与福袋」按钮(异步 JS 回调打标记,引擎据此确认参与成功,
/// 避免 Lynx 自绘面板 UI 树候选恒 0 时引擎误判失败空转几十秒)。window=5s。
+ (BOOL)joinClickedRecently;
/// 进新房时清掉参与点击标记,防快速切台时旧房间的标记让新房误判参与成功。
+ (void)resetJoinClicked;

/// 当前登记的福袋 Fragment(nil=不在福袋房间/未 hook 到)
+ (id)currentLotteryFragment;
/// 数据模型直读口令
+ (NSString *)extractCodeFromLotteryModel;
/// 是否处于福袋 H5 面板
+ (BOOL)lotteryPanelShowing;
/// 遍历窗口视图树(深度优先,block 返回 stop=YES 剪枝)
+ (void)walkFrom:(UIView *)root block:(void (^)(UIView *view, NSInteger depth, BOOL *stop))block;
/// 当前福袋的结构化条件数组(数据模型直读)
+ (NSArray *)currentLotteryConditions;
/// 登记/移除福袋 Fragment 实例(切房时移除,防止旧房间福袋残留)
+ (void)noteLotteryFragment:(id)fragment;
+ (void)forgetLotteryFragment:(id)fragment;
/// 登记/移除直播间红包 Fragment 实例(IESLiveRedEnvelopeFragment,持有挂件视图+弹窗标志)
+ (void)noteRedEnvelopeFragment:(id)fragment;
+ (void)forgetRedEnvelopeFragment:(id)fragment;
/// 登记/移除直播间红包 Store 实例(HTSRedEnvelopeStore,持有领取 API 与当前红包模型)
+ (void)noteRedEnvelopeStore:(id)store;
+ (void)forgetRedEnvelopeStore:(id)store;
+ (id)currentRedEnvelopeStore;
/// 红包网络 API 登记(IESLiveRevenuePlayRedEnvelopeAPIImpl:真正的领取 API
/// requestLuckyBoxReceiveApiWithReqType:boxIds:completion: 所在类)
+ (void)noteRedEnvelopeAPI:(id)api;
+ (NSArray *)registeredRedEnvelopeAPIs;
+ (NSArray *)registeredRedEnvelopeStores;
+ (id)currentBoundRedEnvelopeModel;
/// 红包原生领取链路运行时惰性 hook(引擎每拍调用;两个类都加载后 hook 一次)。
/// 替代 Logos %hook(HTS framework 晚于 %ctor 加载导致 Logos hook 落空)。
+ (void)ensureRedEnvelopeRuntimeHooks;
/// 手动抢观察到的 reqType/boxIds 摘要(nil=尚未观察到)
+ (NSString *)redEnvObservedSummary;
/// 原生直抢:自学习 reqType + 自建 APIImpl 实例直接发领取请求(未观察到返回 NO)
+ (BOOL)v2NativeGrabRedpack:(NSString *)boxId;
/// 当前在屏红包的 boxId(Store 模型 / 挂件视图 _redEnvelope 双来源;nil=取不到)
+ (NSString *)v2CurrentRedEnvelopeBoxId;
/// 强直播证据(VC 链/视图层确有直播特征,不依赖 Fragment 残留)。
/// 划走前复核,防止 Fragment 未注销时把普通视频流当直播间自动下滑。
+ (BOOL)strongLiveEvidence;

@end
