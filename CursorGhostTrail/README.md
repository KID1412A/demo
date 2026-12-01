# CursorGhostTrail

CursorGhostTrail 是一个 macOS 菜单栏小工具，在鼠标移动路径后绘制半透明的鼠标指针拖尾。

## 功能

- 鼠标移动和拖拽时显示指针拖尾。
- 支持多屏、全屏空间和鼠标点击穿透。
- “拖尾设置”窗口集中调整：
  - 拖尾个数：3～32 个。
  - 拖尾亮度：50%～1000%，数值越高拖尾越明显。
  - 拖尾颜色：使用 macOS 原生颜色选择器。
- 设置会保存到当前用户偏好中。
- 支持菜单栏切换拖尾和配置登录时启动。

## 安装

双击 [CursorGhostTrail.dmg](./CursorGhostTrail.dmg)，将 `CursorGhostTrail.app` 拖到 `Applications` 文件夹，然后从应用程序中启动。

首次使用时，如果 macOS 请求辅助功能或输入监控权限，请在“系统设置 → 隐私与安全性”中允许该 App，以便读取全局鼠标移动事件。

## 使用

启动后，点击菜单栏中的鼠标拖尾图标：

- “关闭拖尾 / 开启拖尾”：切换效果。
- “拖尾设置…”：打开个数、亮度和颜色设置窗口。
- “登录时启动”：按需设置是否随系统登录启动。
- “退出”：退出程序。

拖尾数量较多时，程序会延长有效轨迹的保留时间，使拖尾沿路径展开，而不是集中在鼠标附近。

## 从源码构建

要求：

- macOS 13 或更高版本。
- Apple Silicon（构建目标为 `arm64`）。
- `/Applications/Xcode.app` 中的 Xcode 命令行工具。

在项目目录执行：

```bash
./build.sh
```

构建产物位于 `build/CursorGhostTrail.app`。脚本会校验 `Info.plist`、编译 Swift 源码、复制 App 图标并进行 ad hoc 签名。

## 目录说明

| 文件 | 作用 |
| --- | --- |
| `CursorGhostTrail.swift` | App、菜单、设置窗口和拖尾绘制逻辑 |
| `Info.plist` | App 元数据和图标声明 |
| `AppIcon-source.png` | 拖尾 Logo 原图 |
| `AppIcon.icns` | macOS 多尺寸 App 图标 |
| `build.sh` | 本地构建脚本 |
| `CursorGhostTrail.dmg` | 拖拽安装包 |
