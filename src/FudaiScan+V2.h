//
//  FudaiScan+V2.h
//  V2 引擎专用:房间指纹、福袋结构化条件、钻石红包、秒抢动作
//
//  全部是无阻塞的主线程轻量调用;重活(评论注入/JS 注入)沿用 FudaiScan 的异步通道。
//

#import "FudaiConfig.h"
#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

@interface FudaiScan (V2)

/// 当前房间身份(顶层 VC 链 + 主信息流对象地址 + 纵向偏移)。用于切台成功校验。
+ (NSString *)v2RoomIdentity;

/// 当前福袋的结构化快照:
/// hasModel / remain / code / codeText / follow / share / fansClub / fansLevel /
/// diamondCost / unknown / drawn / ordered / conditionText
+ (NSDictionary *)v2LotterySnapshot;

/// 当前房间是否有钻石红包/人气红包。检测:①hook 命中的原生挂件 ②文本「红包」
/// +「N钻」(挂件特征,HTSLiveRedpackActivityInfo 系 Lynx 渲染,hook 不到) ③弹窗在屏。
/// 「价值N钻」是奖池奖励不是花费;popupShowing=YES 时弹窗已在屏。
+ (NSDictionary *)v2DiamondRedpackSnapshot;

/// 红包弹窗条件快照:showing / conditional(人气红包,需送人气票) / needCost(「需N钻」)
+ (NSDictionary *)v2DiamondPopupSnapshot;
/// 红包弹窗是否在屏(文本「红包」+「随机开奖」,或视图级精确「抢」大按钮兜底)
+ (BOOL)diamondGrabPanelShowing;
/// 打开红包弹窗:原生挂件按钮 → 文本定位挂件(上部小视图) → 文本入口(1.2s 节流)
+ (BOOL)v2OpenDiamondRedpack;
/// 点弹窗「抢」按钮(只认精确文本「抢」防误点弹幕;原生视图树 → H5 注入)
+ (BOOL)tapDiamondGrabButton;
/// 视图级弹窗探测:精确「抢」大按钮(30~340pt)是否在窗口(弹窗标题是图片时的兜底信号)
+ (BOOL)diamondGrabExactViewPresent;
/// 条件红包点「抢」后的确认框(「确认发送/送1枚人气票」)
+ (BOOL)tapDiamondGrabConfirm;
/// 屏上全部红包挂件(按 y,x 排序;一房多红包轮换的枚举源)
+ (NSArray *)v2RedEnvelopePendantViews;
+ (NSInteger)v2RedEnvelopePendantCount;
/// 打开第 index 个红包挂件(0 起);索引越界返回 NO
+ (BOOL)v2OpenRedpackPendant:(NSInteger)index;

/// 关闭跳过的条件红包弹窗(锚定「抢」按钮的卡片区,禁全局无障碍兜底)
+ (BOOL)closeDiamondGrabPopup;
/// 弹窗卡片区域文本(精确「抢」锚定容器,条件判定可信来源;nil=未锚定到)
+ (NSString *)v2DiamondPopupCardText;
/// 红包模型直读 dump(Store.currentShowingSmallRedEnvelope 等,boxId 探查;
/// 无 Store 实例或模型返回 nil)
+ (NSString *)v2RedEnvelopeModelDump;
/// 红包挂件视图(上部小尺寸「红包」/「价值N钻」文本视图),诊断用
+ (UIView *)diamondPendantView;

/// 红包原生元素登记(hook AWEPlayInteractionPineappleRedPacketElement 后调用)
+ (void)noteRedPacketElement:(id)element;
/// 原生红包状态快照: hasElement / status(2未开 3已开 4耗尽 5过期) / subType / buttonText
+ (NSDictionary *)v2RedpackNativeSnapshot;

/// 打开福袋面板(直调官方 Fragment → 悬浮球 → 文本入口),面板已开则直接返回
+ (BOOL)v2OpenLotteryPanel;

/// 参与当前福袋(H5 注入 → 面板底部 → 屏幕坐标,三通道兜底)
+ (BOOL)v2JoinLottery;

/// 点关注(沿用精确文本+位置过滤)
+ (BOOL)v2FollowAnchor;

/// 点分享入口(真正的分享面板仍需用户确认,方法只负责打开)
+ (BOOL)v2ShareRoom;

/// 点加入粉丝团(入口 + 二次确认),钻石花费由引擎按开关/上限预先判定
+ (BOOL)v2JoinFansClub;

/// 原生红包按钮(已 hook 登记的元素)
+ (UIView *)v2RedpackNativeButton;

@end
