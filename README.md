<p align="center">
  <img src="文档/封面.png" alt="Sweeper 扫地机器人，交完稿，给 Mac 腾点空间。" width="100%">
</p>

<p align="center">
  <strong>给设计师和多 Agent 用户的 Mac 工作区清理工具</strong><br>
  按订单归拢散落的图纸、模型和过程稿。你来确认结单，Sweeper 帮你批量整理。
</p>

<p align="center">
  <a href="#快速开始">快速开始</a> &nbsp;·&nbsp;
  <a href="#接入-mcp">接入 MCP</a> &nbsp;·&nbsp;
  <a href="使用说明.md">使用说明</a> &nbsp;·&nbsp;
  <a href="https://github.com/Jayanyixing/Sweeper/issues">反馈问题</a> &nbsp;·&nbsp;
  <a href="LICENSE">MIT</a>
</p>

## 一次整理多个已结单项目

<picture>
  <source media="(prefers-color-scheme: dark)" srcset="文档/项目清理深色.png">
  <img src="文档/项目清理浅色.png" alt="项目清理示例。海风图书馆和街角咖啡店已勾选，进行中的松林小屋与沿河步道显示锁定。" width="100%">
</picture>

图中是六个示例项目。「海风图书馆」和「街角咖啡店」已经交付，合计 **11.68 GB**。勾选这两单后，可以一次核对所有来源。带锁的「松林小屋」还在做，会留在原处。

| 你想做什么 | 在 Sweeper 里怎么做 |
| --- | --- |
| 找出最占空间的项目 | 按大小排序，组合筛选工作区、修改时间和文件类型。PSD、PSB 随项目一起显示。 |
| 同一订单散在多个目录 | 用「合并订单」核对来源并归组。合并只记录关系，文件留在原处。 |
| 留下终稿，收起过程稿 | 在「仅留终稿」里指定保留件，核对原件与依赖后隔离过程稿。 |
| 客户又要改稿 | 在「回收记录」按原路径查找，勾选多个隔离批次恢复。已有同名文件不会被覆盖。 |

> [!IMPORTANT]
> 第一次清理建议选「仅隔离」。隔离仍占用磁盘空间。**整单删除会带走原件、源文件、终稿和版本库**，确认前请核对路径与备份。应用不会自动清空系统废纸篓。

## 快速开始

**macOS 26+ · Apple Silicon · SwiftUI / AppKit**

安装带 macOS 26 或更新 SDK 的 Xcode 或命令行工具，然后从源码构建。

```sh
git clone https://github.com/Jayanyixing/Sweeper.git
cd Sweeper
./构建.command
open ./扫地机器人.app
```

打开「工作区」添加项目文件夹，按 <kbd>⌘</kbd> <kbd>R</kbd> 扫描。用 <kbd>⌘</kbd> <kbd>F</kbd> 搜索项目，在检查器中选中文件后按空格预览。完成交付后，在「清理中心」把对应项目标为「已结单」。

## 把文件夹拖给机器人

<img src="文档/巡扫回站.gif" alt="桌面机器人巡扫、回到基站充电，再次出发的动效演示" width="100%">

把文件夹拖到机器人或充电基站，直接查看文件夹大小、重复文件组和最大的 30 个文件。速查不会改变已有工作区或勾选。需要安静时，点一下基站，让它回去充电。

还可以查看[磁盘空间变化](使用说明.md#空间变化)，或核对 [Photoshop 暂存和设计软件缓存](使用说明.md#设计软件缓存)。

## 接入 MCP

**Codex · Claude Code · Antigravity** 均可登记项目产物。启用对话清理后，可以先让模型列出候选项目。

> 列出超过 500 MB 的已结单项目，按大小排序。先让我核对，不要移动文件。

在应用里确认结单后，模型才能生成整单清理计划。核对项目、路径和去向，在原对话确认一次即可批量执行。项目名、路径和文件元数据可能进入当前对话，文件内容不会由 Sweeper 自动发送给模型。

<details>
<summary><strong>检查和配置本机接入</strong></summary>

先在应用中启用要登记的工作区。接入助手需要 Python 3.11 或更新版本。在仓库目录运行下面的命令即可只读检查配置。

```sh
./Tools/接入MCP.command --check
```

需要接入时，运行 `./Tools/接入MCP.command`，再重新加载客户端并核对钩子权限。移除接入可运行 `./Tools/接入MCP.command --remove`，已有登记记录会保留。

详见[产物登记](使用说明.md#agent-产物登记)和[对话清理](使用说明.md#对话清理)。

</details>

## 开发与许可

用 Xcode 打开 [Package.swift](Package.swift) 调试。构建脚本在仓库目录生成本机签名的应用，重新构建前请先退出旧版。执行 `./测试.command` 可用临时样本运行回归测试，完整测试需要 `python3` 为 3.11 或更新版本。

[Swift 源码](Sources) · [MCP 服务](Bridge) · [测试](Tests) · [MIT 许可证](LICENSE) · [设计致谢](NOTICE.md)
