//
//  FudaiScan+V2.h
//  V2 引擎专用:房间指纹、福袋结构化条件、秒抢动作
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

@end
