# 鸭控台 · 机械鸭 iPhone 中控

首次使用 DuckUp 时，请先按 [板端指南](https://github.com/chris-embodied/DuckUp/blob/main/image/README.md) 配网，再在「设备」中选择蓝牙设备 **Duck Base**。下文的 Duck RC 安装步骤用于已有 kissqy V260 的机器。

App 使用 SwiftUI 和 CoreBluetooth，目标为 iOS 17 或更新版本。遥控页负责 HOME、走路和转向。动作页可控制头颈和嘴部，播放叫声，执行设备公布的技能和表情。观察页显示传感器状态，设备页负责连接。

## 连接方式

| 扫描结果 | 功能 | 鸭子端 |
|---|---|---|
| Duck Base | 硬件状态、摄像头、测距；可选运动控制 | 本项目的 ZERO 3W 镜像 |
| kissqy 状态 | 读取设备名、接口版本、服务健康、连续读失败、IMU、电压和温度 | 复用 V260 的 btd 和现有设备 PIN |
| Duck RC | 读取同类状态、HOME、姿态状态和技能，申请遥控权并发送基本移动指令 | 运行主仓的遥控桥，使用每台设备独立的密钥 |

现有 btd 的白名单允许读取状态，运动指令由独立遥控桥转发。桥使用 V260 的本地 `robot.health`、`robot.subscribe`、`robot.policies`、`robot.init`、`robot.enable`、`robot.move` 与 `robot.relax`。动作页通过 `robot.skills` 和 `robot.policies` 读取清单，调用 `robot.do`、`robot.head`、`robot.pose`、`robot.mouth`、`robot.sound`。舵机仍由 kissqy 的 robotd 驱动。标定、升级继续从桌面中控操作。

## 安装到自己的 iPhone

打开 `Microduck.xcodeproj`，给 Microduck 目标选择本人的开发签名 Team，根据签名需要修改 Bundle Identifier，选插到 Mac 上的 iPhone 后 Run。真机用于验证 CoreBluetooth。iPhone 模拟器可以预览界面。

## 安装后首次遥控 DuckUp

1. 按[安装指南](https://github.com/chris-embodied/DuckUp/blob/main/docs/start.md)重刷原卡或使用备用卡，在 Mac 上打开给这台鸭子生成的遥控钥匙二维码。
2. 在鸭控台「设备」中选择蓝牙设备 **Duck Base**，输入观察配对码 `000000`。此时即可查看鸭子的状态。
3. 点 **扫描遥控钥匙**，用 iPhone 对准 Mac 上的二维码。App 会核对钥匙和当前鸭子是否匹配，将它存入这部 iPhone 的钥匙串，并向鸭子验证遥控权限。
4. 点 **打开遥控**，托稳鸭子后再按 **准备站姿**。同一部手机重连时会自动使用已保存的钥匙。

无法使用相机时，把同一份 `duck-home.key` 存入 iPhone「文件」，再点 **从文件导入**。二维码和文件都含有这台鸭子的长期遥控钥匙，请只分享给要授权的人。只配置了观察功能的镜像仅显示观察入口。

## 在 ZERO 3W 安装遥控桥

适配已核对接口的 kissqy V260 / control.102。安装在使用原版 robotd 的运动模式中。ZERO 的 Python 需要 Debian 的 `python3-dbus`、`python3-gi`，BlueZ 适配器需要提供 GATT 和 BLE 广播接口。设备已装配时先托稳机身。调试期间由手机独占运动操控，结束其他桌面遥控会话。配套实体手柄的让权通过 V260 的 InputLease。

1. 从[主仓的板端遥控桥](https://github.com/chris-embodied/DuckUp/tree/main/robot/bridge)取文件。将 `robot/bridge/ble.py`、`robot/bridge/control.py`、`robot/bridge/observation.py` 及 V260 中控随包的 `ai_input_lease.py`、`ai_vision.py`、`_ai_vendor/` 传到 ZERO，安装到 `/opt/duck-iphone/`，由 root 管理文件。当前 service 使用 `radxa` 用户及 `robot` 补充组。核对 `/run/robotd.sock` 和 `/run/padd/ai-input` 存在且该服务身份可访问，缺失时先用 V260 中控安装对应的手柄服务。V260 的手柄服务对机器人组开放该租约目录。
2. 在 ZERO 上生成遥控密钥，文件权限仅允许属主读写。下列命令在配套的 `radxa` 账户执行。安装后二次操作保留已有密钥。

```sh
sudo install -d -m 0755 /etc/duck-iphone
sudo python3 - <<'PYKEY'
import os
import pwd
import secrets
account = pwd.getpwnam("radxa")
try:
    fd = os.open("/etc/duck-iphone/remote.key", os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
except FileExistsError:
    print("Using existing remote.key")
else:
    with os.fdopen(fd, "w") as stream:
        stream.write(secrets.token_hex(32) + "\n")
        stream.flush()
        os.fchown(stream.fileno(), account.pw_uid, account.pw_gid)
PYKEY
```

3. 安装 `robot/bridge/duck-iphone-ble.service` 到 `/etc/systemd/system/`，执行 `sudo systemctl daemon-reload` 和 `sudo systemctl start duck-iphone-ble`。先查看 `journalctl -u duck-iphone-ble -n 30` 中是否出现 `BLE ready`。如果报告广播实例不足，先核对这块板的 BlueZ 广播容量，保留现有中控服务便于对照。服务经实机验证后可按需要启用开机启动。
4. 用可信的本机终端读取 `sudo cat /etc/duck-iphone/remote.key`，把 64 位密钥输入 App 的 Duck RC 连接框。密钥不经蓝牙发送。每次重连使用新的挑战，所有请求和响应用 HMAC 验证，移动请求含递增序号。遥控桥采用消息认证，状态数据本身是明文。
5. 在设备页先确认读到状态。准备 HOME 并等反馈到位，再点「开始遥控」。用最小幅度试前进、侧移和转向。松开、切页、断开蓝牙和退后台时，查验移动指令是否停止，卸力时以实物或舵机反馈为准。手机保持前台且收到有效通信时可连续遥控；遥控桥连续 4 秒收不到本次会话的有效消息会释放控制权。

前后和侧移满杆为 ±0.30 m/s，转向为 ±1.50 rad/s，与 V260 网页遥控一致。方向按钮发送该轴满杆值，摇杆可按比例输入。旧桥按已有上限运行并显示提示。松开移动控件会发送零速度并保留控制权，收到新一帧请求与生效速度均为零后显示主控回报。退出遥控会释放控制权。右上角的「卸力」单独请求关闭扭矩，并等待总线反馈。桥接层 0.55 秒未收到有效移动续报就尝试送零速度并释放控制权。连接桥接本身只是读取状态，HOME 和启用为单独操作。所有参数仍经过 robotd 自身的限位和保护。

## 观察页

Duck RC 保留同一蓝牙会话。切到后台会清除按住的遥控输入，回到前台后先读新状态。鸭端仍会在遥控租约过期后让权。用户主动断开或结束 App 后，再次使用按设备页的连接流程操作。

只有打开观察页才请求扩展观测。鸭端复用 V260 的 robot.state、mediad 和 tofd；iPhone 默认用同一 Wi-Fi 直连 mediad 的 8443 信令端口，通过 V260 的 WebRTC 播放器接收原始视频流。实际解码后显示分辨率。地址可在画面下方修改。视频停帧或连接失败后显示蓝牙缩略图，也可手动重试视频。蓝牙同步帧最长边 96 像素，配对逻辑仅用于该模式；播放 Wi-Fi 视频时显示独立采样的实时 ToF。取图、编码、测距均在独立于遥控指令的工作线程完成。离开页面后鸭端约 4 秒停止请求新图。数据不写入历史记录。蓝牙协议使用原有消息认证，未另行加密摄像头内容。

开发实机装有三维素材时，三维模型使用实测关节角、IMU 重力方向和里程计相对航向。模型中的嘴部固定，界面单列嘴部实测角。每张图片携带 mediad 捕获时间，转换为与 ToF 相同的主板单调时钟，取已收到的最近分区帧。仅在相差不超过 250 ms 时显示为配对；其余情况展示独立的新鲜测距。灰格无有效回波，颜色越深距离越近。蓝牙预览适合检查传感器，实时画质和帧率以实测链路为准。

## 本地检查

以下命令从鸭控台仓库根目录运行，板端测试需要在相邻目录检出主仓 DuckUp。

```sh
python3 -B -m unittest discover -s ../DuckUp/robot/bridge-tests -v
swiftc apps/ios/App/Wire.swift apps/ios/tests/OwnerKeyTests.swift -o /tmp/duck-owner-key-tests && /tmp/duck-owner-key-tests
```
