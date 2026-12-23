# 代理开关（macOS 菜单栏应用）

一个很小的 macOS 菜单栏工具：在屏幕右上角放一个图标，**左键单击**立即开启 / 关闭
本机系统 HTTP/HTTPS 代理（`127.0.0.1:1080`），**右键单击**显示详细菜单。

## 已安装位置

`/Applications/代理开关.app`

- 开启时代理配置：所有已启用的网络服务（Wi‑Fi、Thunderbolt Bridge 等）
  的 HTTP 与 HTTPS 代理 → `127.0.0.1:1080`
- 直连例外：`localhost`、`127.0.0.1`、`::1`、`*.local` 及内网网段
- 菜单栏固定显示单个图标，悬停查看状态和提示。开启时 `network`（绿色）、其他代理时 `network`（橙色）、关闭时 `network.slash`
- 左键单击直接切换；右键菜单有「开启 / 关闭」「登录时自动启动」「打开代理控制台」「退出」
- 菜单里另有「Codex 自动走代理」开关（默认开启）：监听 ChatGPT / Codex 桌面 App 的启动，
  如果它没有带 `--proxy-server` 参数，就自动退出并用
  `--proxy-server=http://127.0.0.1:1080 --proxy-bypass-list=localhost;127.0.0.1;::1`
  重新启动。这样即使**系统代理关闭**，ChatGPT 的 Electron 界面也能走 1080。
  这条只针对桌面 App；Codex CLI / 原生运行时走 `~/.codex/.env` 里的 HTTP_PROXY 等变量。
  - 新版 ChatGPT 退出可能要 6 秒以上（实测可到十几秒），所以会等旧进程真正退出（最多 30 秒）后再启动；
    旧进程没退干净就启动的话，macOS 会把新请求合并到旧实例，`--proxy-server` 参数会丢失。
  - 启动后会复查新进程确实带着 `--proxy-server`。为避免“检测到没代理 → 重启 → 又没代理”的
    死循环，2 分钟内最多自动重启 4 次；超过后暂停并记日志
    `~/Library/Logs/ProxyToggle.log`，可在菜单里把开关关掉再打开来重试。
  - 新版 ChatGPT 的账号 / 额度 / 工作区信息走 Node 的 websocket（`durable` host），
    不认 Chromium 的 `--proxy-server`。自动重启时会同时注入
    `HTTP_PROXY` / `HTTPS_PROXY` / `ALL_PROXY` / `NO_PROXY` 和 `NODE_USE_ENV_PROXY=1`，
    让这一层也走 `127.0.0.1:1080`；否则会出现“对话能打开，但个人信息和额度加载不出来”。
  - 新版 ChatGPT 在退出时可能自己弹出「Quit ChatGPT?」确认框（例如有未发送的 Git 评审意见）。
    本工具不会强制结束它：等 30 秒仍未退出就放弃本次重启，并在 5 分钟内不再对同一实例重试，
    避免反复弹框。点确认退出后重新打开 ChatGPT，就会自动带着代理参数启动。

> 注意：桌面 App 的 Electron 网络栈不读 `~/.codex/.env`，它只认系统代理或 Chromium 的
> `--proxy-server` 参数。菜单栏 App 需要保持运行（已设置「登录时自动启动」），
> 自动重启 Codex 的功能才会生效。

## 命令行用法（同一份二进制）

```bash
APP="/Applications/代理开关.app/Contents/MacOS/ProxyToggle"
"$APP" --status   # on / off / other
"$APP" --on       # 开启系统代理
"$APP" --off      # 关闭系统代理
"$APP" --toggle   # 切换
"$APP" --login-on # 开启本 App 登录时自动启动
"$APP" --login-off
"$APP" --login-status
```

不带参数启动时就是菜单栏 App。

## 重新构建

```bash
./build.sh                    # 装到 /Applications/代理开关.app
APP_DIR=~/Applications/代理开关.app ./build.sh
```

依赖 Xcode / Swift 工具链（macOS 13+），只使用系统自带的 `networksetup` 与 `scutil`，
不联网、不收集任何信息。第一次打开后，在右键菜单里可以勾选「登录时自动启动」。
