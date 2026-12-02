//
//  FudaiEngine.h
//  V2 状态机引擎 —— 房间生命周期驱动,非直播间静默
//
//  对外 API 与老插件完全一致(面板 UI 不改),内部换成显式状态机:
//    Idle(静默监控) → RoomScan(无福袋划走) → BagAnalyze(条件解析)
//    → Participating(口令/关注/分享/粉丝团/秒抢) → DrawWait(开奖监控)
//
//  每一处「划走」都做二次校验(房间指纹变化),失败重试,绝不出现
//  0.7.27 那种「打了划走日志但原地不动」。
//

#import "FudaiConfig.h"

@interface FudaiEngine : NSObject

+ (instancetype)shared;

- (void)start;
@property (nonatomic, readonly) BOOL running;
@property (nonatomic, readonly) NSString *stageName;   // 面板诊断用

@property (copy, nonatomic) void (^onStateChange)(void);
- (void)notifyConfigChanged;
- (void)probeNow;
- (NSString *)diagnosticText;
- (NSString *)engineLine;
- (NSString *)stateSummary;
- (void)resetToday;

@end
