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

/// 当前房间是否有钻石红包/钻石福袋。「价值N钻」是主播发的奖池奖励(免费直抢),
/// 不是花费;cost 仅作日志展示。nativeStatus: 2未开 3已开 4耗尽 5过期
+ (NSDictionary *)v2DiamondRedpackSnapshot;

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

/// 抢钻石红包(两阶段,引擎每拍调,靠状态自然推进):
/// 弹窗在屏 → 精确点「抢」(原生视图树精确匹配 → H5 注入);
/// 弹窗未开 → 点原生挂件按钮开弹窗(1.2s 节流) → 文本入口兜底。
/// 「价值N钻」是奖池奖励,免费直抢,无需任何条件。
+ (BOOL)v2GrabDiamondRedpack;
/// 原生红包按钮(已 hook 登记的元素)
+ (UIView *)v2RedpackNativeButton;

@end
