# Nota Plugins

<p align="center">
  <img src="https://raw.githubusercontent.com/Nota-MD/Nota/main/src-tauri/icons/nota.svg" width="82" alt="Nota">
</p>

<p align="center">Nota 官方 Lua 拓展仓库。</p>

<p align="center">
  <a href="README.md">English</a> ·
  <a href="https://github.com/Nota-MD/Nota/releases">Nota 版本下载</a> ·
  <a href="https://nota-md.github.io/docs/">在线文档</a>
</p>

官方拓展不随 Nota 安装包分发。每个拓展只能获得 `plugin.toml` 中明确声明的能力。

<table>
  <tr>
    <td width="50%"><img src="docs/images/ai-assistant.png" alt="Nota 中的 AI 助手拓展"></td>
    <td width="50%"><img src="docs/images/writing-stats.png" alt="Nota 中的写作统计拓展"></td>
  </tr>
  <tr>
    <td align="center">AI 助手</td>
    <td align="center">写作统计</td>
  </tr>
</table>

Nota 那四个内置插件的**源码与发布仓库**（2026-10-09 从主仓库 `plugins/` 整个搬出来，
独立 git）。分工照工作区里另外两套的体例（`Folio-plugin/`、`Vellum-extensions/`）：

| 仓库 | 职责 |
|---|---|
| `Nota`（编辑器） | 宿主程序、Lua 运行时与 `nota.*` API（`src-tauri/src/lua/`）、装卸 / 信任 / 包格式、前端的面板 DSL（`src/ui/panel-nodes.ts`）、以及插件作者文档（`docs/11`–`13`） |
| `Nota-plugins`（本仓库） | 官方插件的**源码**（`plugins/`）、打包工具、插件自己的**无头测试**、开发那两个要外部程序的插件时用的假服务 |

⚠️ **主仓库里没有一份副本**：改插件只在本仓库改。宿主怎么找到它们，见下。

## 宿主从哪儿读这些插件

| 场合 | 落点 |
|---|---|
| 开发态（`cargo build` 出来的 debug 二进制） | 环境变量 **`NOTA_PLUGINS_DIR`**；没设时扫**本仓库的 `plugins/`**（相对主仓库就是同级目录 `../Nota-plugins/plugins`）；再没有才退回老的 `<主仓库>/plugins`（那条留着只是为了老检出还能跑） |
| 发布安装包（当前） | **不随附插件**：主仓库 `bundle.resources = {}`。用户在「设置 → 拓展 → 从文件安装…」安装 `.nota-plugin` |

⚠️ **当前产品口径是“官方插件，不随包”**：开发态自动发现同级仓库是为了开发方便，
**不是**发布包会带插件。若以后改回随包，必须同批修改两仓 README、主仓库
`docs/11`、`tauri.conf.json` 和安装包验收。

⚠️ **开发态改 Lua 不用重编**：扫的是源码目录，存盘即生效（重启应用，或把那一页关掉再打开）。
⚠️ 但**改 `plugin.toml` 的能力 / 菜单 / 面板声明要重启应用**——那份清单是启动时读的。

## 内容

- `plugins/<id>/` —— 一个插件一个目录：
  - `plugin.toml`：清单（id / 版本 / **能力** / `[[settings]]` 声明的设置格 / `langs`）
  - `main.lua`：入口；其余 `.lua` 按功能拆（`require` 这几个字是宿主的沙箱版，只在插件自己目录里找）
  - `lang/<tag>.toml`：译文；**键是代码里的英语原文**（与宿主前端同一条规矩）
  - `design/`：写作统计那几张设计稿（改版式时要连着改的那份）
- `tools/pack-plugin.py` —— 把一个插件目录打成 `.nota-plugin`（可签名）
- `tools/stats-state-test.lua` —— 写作统计的**无头状态机测试**（桩掉 `nota`，时钟由测试推）
- `tools/ai-stream-test.lua` —— AI 插件流式那一条路的无头测试
- `tools/backlinks-test.lua` —— 反向链接解析与目标解析测试
- `tools/cjk-spacing-test.lua` —— 中英文间距规则、保护区间与设置测试
- `tools/git-panel-test.lua` —— Git 插件的**面板与选择状态**无头测试（2026-10-09 加：
  那张 `attempt to get length of a nil value (global 'picked')` 的截图就是它的来由）
- `tools/undeclared-globals.lua` —— 静态扫"没声明就赋值"的名字（＝ 想写全局）
- `tools/stub-openai.py` / `tools/stub-slidev.py` —— 开发那两个插件时用的假服务
- `tools/check.sh` —— 本仓库自己的闸（行数 ＋ 上述无头测试 ＋ 没声明就赋值的名字）
- `compatibility.json` / `tools/check-compatibility.sh` —— 宿主 API、每个插件要求的最低
  API 与插件版本的发布契约
- `.github/workflows/verify.yml` —— push / PR 自动跑兼容契约与全部插件自检

## 当前插件

| 插件 | id | 版本 | 说明 |
|---|---|---|---|
| AI 助手 | `nota.ai` | 0.1.8 | 润色 / 续写 / 总结 / 翻译；自己的 API 密钥 |
| 反向链接 | `nota.backlinks` | 0.1.0 | 查看当前文档的入链、出链与未解析链接 |
| 中英文间距 | `nota.cjk-spacing` | 0.1.0 | 按设置统一或移除中文、日文与英文之间的空格 |
| Git 版本控制 | `nota.git` | 0.1.1 | 改动、差异、提交；走系统 `git` |
| 知识图谱 | `nota.graph` | 0.1.0 | 用交互式关系图查看笔记及 `[[wiki]]`、相对 Markdown 链接（[说明](plugins/graph/README.md)） |
| Slidev 演示 | `nota.slidev` | 0.1.3 | 把当前文档当幻灯片放出来 |
| 写作统计 | `nota.stats` | 0.7.0 | 像运动手表那样记录写作速度与长期活跃度；导出带作者身份、自定义文案、可选日期和官网二维码的国际主义风格分享图 |
| Vim 键位 | `nota-md.vim` | 0.1.0 | 普通/插入/可视模式、移动与操作符、寄存器、宏、搜索、Ex 命令、JSON 配置档和 vimrc 风格映射 |

## 怎么跑

⚠️ 这台机器上 `lua` 不在宿主里，在容器 `tauri-dev` 里（与主仓库同一套工装）：

```sh
# 闸（行数 + 无头测试 + 没声明就赋值的名字）
bash tools/check.sh

# 单跑写作统计那一份（ALL PASS（208 条断言））
podman exec -u 1000 -w "$PWD" tauri-dev lua tools/stats-state-test.lua

# 打包一个插件（输出 <插件目录>/dist/<id>-<版本>.nota-plugin）
python3 tools/pack-plugin.py plugins/git
```

## 下载与更新

官方拓展包从 [Releases](https://github.com/Nota-MD/Nota-plugins/releases) 下载。

机器可读的版本与下载地址同时发布在 [`latest.json`](latest.json)；使用方可忽略其中不认识的字段。
每个 GitHub Release 都会附带 `latest.json`。已安装拓展在清单的 `[update] manifest`
中声明 `https://github.com/Nota-MD/Nota-plugins/releases/latest/download/latest.json`
后即可检查更新。版本字符串可以带 beta，但 GitHub Release 需要作为 latest 发布，
这样固定地址才会指向新版本。

GitHub Release 标签采用 `release-20270101` 这样的滚动日期快照。拓展自身仍使用
独立的语义版本。详见 [`docs/RELEASES.md`](docs/RELEASES.md)：每次只上传版本发生
变化的拓展，`latest.json` 中未变化的条目继续指向旧 Release 的包。

## 规矩（照主仓库同一套，别松）

1. ⚠️ **变量名一律 ASCII**：Lua 的标识符不许有非 ASCII 字符，写了是**语法错误**，
   症状是整份插件加载失败、面板与菜单一起消失（`main.lua` 与 `cards.lua` 头上都记着）。
2. ⚠️ **界面文案写英语原文**，译文进 `lang/<tag>.toml`；键就是那句原文。
3. ⚠️ **每个文件 ≤ 1000 行**（目标 300–800）：`bash tools/check.sh` 报，`main.lua`
   现在 902 行——往它里面加东西之前先想怎么拆。
4. ⚠️ **只许用 `nota.*` API**：宿主的能力白名单在 `plugin.toml` 的 `capabilities` 里，
   没申请的能力调不动（文档在主仓库 `docs/11`–`13`）。
5. ⚠️ **别把宿主的东西搬进来**：面板长什么样归宿主（`kind = "..."` 那几个块），
   插件只说"要什么"。
6. ⚠️ **拓展 API 版本使用 `vMAJOR.MINOR`**，例如 `v2.6`。次版本只做向后兼容的新增，
   主版本允许不兼容变更。宿主只接受主版本相同、且请求次版本不高于宿主支持次版本的
   拓展。
   `plugin.toml` 里的 `api` 是**该插件要求的最低宿主 API**，不是“复制宿主最新版本”；
   所以 `v2.3`、`v2.5`、`v2.6` 可以同时存在。`compatibility.json.plugin_api` 与
   `latest.json` 中每个插件的 `api` 必须原样复制清单值，宿主当前版本单独记录。
