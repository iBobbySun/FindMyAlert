#ifndef FMA_CONSTANTS_H
#define FMA_CONSTANTS_H

// Single source of truth for paths, identifiers, Darwin notification names, track types, and
// default notification copy shared across FindMyAlert (Swift), FindMyAlertDaemon (ObjC), and
// FindMyAlertRootHelper (ObjC).

#define FMA_STATE_DIR @"/var/mobile/Library/Preferences/FindMyAlert"
#define FMA_CONFIG_PATH @"/var/mobile/Library/Preferences/FindMyAlert/config.json"
#define FMA_EVENTS_PATH @"/var/mobile/Library/Preferences/FindMyAlert/events.jsonl"
#define FMA_RAW_LOGS_PATH @"/var/mobile/Library/Preferences/FindMyAlert/raw.jsonl"
#define FMA_CAPTURE_PATH @"/var/mobile/Library/Preferences/FindMyAlert/capture.jsonl"
#define FMA_DAEMON_PID_PATH @"/var/mobile/Library/Preferences/FindMyAlert/daemon.pid"
#define FMA_DAEMON_LOCK_PATH @"/var/mobile/Library/Preferences/FindMyAlert/daemon.lock"
#define FMA_DAEMON_STATUS_PATH @"/var/mobile/Library/Preferences/FindMyAlert/daemon.status.json"
#define FMA_DAEMON_LOG_PATH @"/var/mobile/Library/Preferences/FindMyAlert/daemon.log"

#define FMA_BUNDLE_IDENTIFIER @"com.findmyalert.app"
#define FMA_DAEMON_LABEL @"com.findmyalert.daemon"
#define FMA_DAEMON_EXEC_NAME @"FindMyAlertDaemon"

#define FMA_DARWIN_CONFIG_CHANGED @"com.findmyalert.app.configChanged"
#define FMA_DARWIN_EVENT_POSTED @"com.findmyalert.app.event"
#define FMA_DARWIN_TEST_NOTIFY @"com.findmyalert.app.testNotify"
#define FMA_DARWIN_CLEAR_RAW_LOGS @"com.findmyalert.app.clearRawLogs"

#define FMA_TRACK_TYPE_DEVICE @"findMyDevice"
#define FMA_TRACK_TYPE_FRIENDS @"findMyFriends"
#define FMA_TRACK_TYPE_GENERIC @"findMyGeneric"

#define FMA_TRACK_DISPLAY_DEVICE @"查找设备"
#define FMA_TRACK_DISPLAY_FRIENDS @"查找联系人"
#define FMA_TRACK_DISPLAY_GENERIC @"查找位置"

#define FMA_DEFAULT_NOTIFICATION_TITLE @"查岗提醒"
#define FMA_DEFAULT_NOTIFICATION_SUBTITLE @""
#define FMA_DEFAULT_NOTIFICATION_BODY @"检测到「{type}」正在获取你的位置（{time}）"
#define FMA_DEFAULT_DEVICE_TITLE @"设备定位提醒"
#define FMA_DEFAULT_DEVICE_BODY @"检测到「查找」App 正在定位你的设备（{time}）"
#define FMA_DEFAULT_FRIENDS_TITLE @"联系人定位提醒"
#define FMA_DEFAULT_FRIENDS_BODY @"检测到「查找」App 正在通过联系人获取你的位置（{time}）"

// Pre-1.0.3 default copy migrated to the neutral "查找" App wording on load.
#define FMA_LEGACY_DEVICE_TITLE @"查找设备定位提醒"
#define FMA_LEGACY_DEVICE_BODY @"检测到「查找我的 iPhone」正在定位你的设备（{time}）"
#define FMA_LEGACY_FRIENDS_TITLE @"好友查岗提醒"
#define FMA_LEGACY_FRIENDS_BODY @"检测到「查找朋友」正在获取你的位置（{time}）"

#endif /* FMA_CONSTANTS_H */
