闹钟音量渐强探针：接管播放器自身增益，按等 dB 曲线渐强，全程不修改系统音量。

## 功能
- 闹钟（TLAlertTypeAlarm = 13）响铃时按 -40dB → 0dB 渐强至目标音量
- 计时器、紧急警报、SOS、App 通知、来电一律原样放行
- 配置：`/var/mobile/Library/CalAlarmProbe.plist`，`RampSeconds` 默认 40（1–300）
- 日志：`/var/mobile/Library/CalAlarmProbe.log`

## 0.1.6 改动
日志同时输出写入值与读回值；_initiate 返回后复核播放器并支持 REARM；暂停/中断即收工；外部 setVolume 分级拦截；新增 play 延迟日志。

## 安装
roothide 越狱，arm64e，Filza 安装 deb 后 respring（postinst 自动重启 mobiletimerd）。

---

## 仓库发布信息

- 版本：`0.1.6`
- Release 附件：`CalAlarmProbe-0.1.6.deb`
