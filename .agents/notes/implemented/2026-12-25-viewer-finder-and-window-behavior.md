# Finder 打开顺序、非激活窗口输入与初始平铺

Status: implemented

## 问题

外部打开图片只传入文件 URL。全局排序会让翻页顺序偏离 Finder。原有指针跟踪限于主输入窗口，导航缩略图淡出后失去唤回区域。自动隐藏标题栏还会影响 OmniWM 在窗口创建时对浮动和平铺的判断。

## 决定

- [外部打开入口](../../../PicViewMac/App/AppDelegate.swift)按文件夹读取 [Finder 已保存的排序](../../../PicViewMac/Folder/FinderOrder.swift)。看图和网格通过同一个 [FolderSession](../../../PicViewMac/Folder/FolderSession.swift) 使用该顺序，局部调整只影响当前会话。打开其他文件时重新判断。访问检查通过后才在后台读取元数据，异步返回时核对目录和请求代次。
- [根视图](../../../PicViewMac/Viewer/ViewerRootView.swift)在窗口未激活时仍跟踪指针，保留所属窗口检查。工具坞按钮、画布、导航缩略图及标题栏侧栏按钮接受首次点击。系统红绿灯仍由 AppKit 管理。
- [导航缩略图](../../../PicViewMac/Viewer/NavigatorView.swift)独占预览上的鼠标序列。框外按下先定位，再按画布实际限制后的矩形计算抓取偏移。放大后移回右下角或平移主图可唤回预览。停留或按住时保持显示，离开后沿用 1.5 秒空闲间隔。隐藏区域只检测悬停。
- [窗口控制器](../../../PicViewMac/Window/ViewerWindowController.swift)在 OmniWM 运行、窗口为普通层级且采用记忆尺寸时，让首次显示的窗口暂时透明。[原生红绿灯](../../../PicViewMac/Window/ViewerWindow.swift)在这个阶段保持可见属性和完整不透明度。收到首次实际位置或尺寸变化后，先恢复标题栏策略，再显示窗口。未被接管时最多等待约 200 毫秒。

## 考虑过的替代方案

仅取消弹出动画仍会露出居中窗口。独立的原生窗口对照中，隐藏红绿灯和把按钮透明度设为零均得到 floating，窗口整体透明且原生按钮保持可见时得到 tiling。始终显示标题栏也能平铺，但会改变用户选择和画布布局。

## 影响与代价

Finder 的 .DS_Store 格式可能变化。只解析父目录下不超过 8 MiB 的普通文件中与文件夹名称匹配的记录。分栏视图读取 Finder 的共享排列设置。2026-12-26 补充，文件夹没有可用记录时，先按 Finder 默认视图读取共享排序，再回退到应用默认顺序。分栏视图通常不为每个目录保存独立记录，直接回退会在应用和 Finder 升降序相反时颠倒翻页。应用不要求辅助功能权限，也不直接读取 Finder 窗口内容。手动图标位置、分组和未落盘的排序无法保证一致。经系统打开的其他来源也走同一入口。

OmniWM 的识别时机可能随版本变化。排除平铺的普通窗口可能多等待一次超时。没有改动窗口管理器规则。窗口交互与文件版本校验的其他取舍见[看图可靠性计划](../../../docs/plans/2026-12-12-viewer-reliability.md)。

## 验证依据

2026-12-25，相关回归选中 237 项，补测排序与打开路径 19 项，最后针对窗口接管及标题栏复测 65 项，均通过，各轮有重叠。测试入口包括 [FinderAndWindowTests](../../../PicViewMacTests/FinderAndWindowTests.swift) 与 [NavigatorInteractionTests](../../../PicViewMacTests/NavigatorInteractionTests.swift)。

通过系统打开同一张测试图片，初始尺寸 1190 × 870，自动隐藏标题栏。OmniWM 对旧版报告 floating，对新版报告 tiling。新版首个居中画面透明，显示时已进入平铺动画。另用 770 × 550 窗口复查为 tiling。Release 签名及 Metal 管线检查通过。首次点击与拖动使用 AppKit 合成事件，未以实体鼠标逐项检查。

### 2026-12-26 分栏视图顺序复核

在没有独立排序记录的目录中，Finder 使用分栏视图按名称升序，应用保存的顺序为降序。旧版把首张列为第 41 张，导致只能向左翻到 Finder 的第二张。左右按钮的命令绑定正确。修复后，用诊断工具读取 Finder 实际列表并排除预览区域重复项，41 张图片的顺序与生产排序代码逐项一致。关闭循环浏览时，首张只提供右侧下一张。

运行 `swift test --filter 'FinderAndWindowTests|FloatingNavigationTests|FolderBrowserSortingTests'`，28 项通过。覆盖缺少文件夹记录、共享排序、局部设置优先级及翻页按钮边界。此对照只验证当时的文件夹与视图，不能保证未保存的临时排序始终同步。
