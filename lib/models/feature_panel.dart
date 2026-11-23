/// 桌面端功能区（与 shell 区域并列）相关的共享枚举。
library;

/// 功能区一次只能显示其中一个功能。
enum FeaturePanel { agent, sftp }

/// 功能区相对 shell 区域的停靠边。
enum FeaturePanelPosition { right, bottom }
