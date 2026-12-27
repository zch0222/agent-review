# local-gate：本地评审关卡 `/gate`

这是 [agent-review-local-lite.md](../agent-review-local-lite.md) 的可安装实现，包含：

- 一个负责编排的 skill；
- 四个子代理：审查员、安全审查员、复核员、校验员；
- 一个只读 git 的辅助脚本。

支持 Claude Code、Codex、Kimi Code（kcode）、ZCode、DeepSeek Harness。全部手动触发，不用任何钩子，也不改动你的仓库：整个流程不做 git 写操作，也不要求你先提交。

## 流程

```text
/gate [意图]   完整审查：验证 → 审查员（+ 安全审查员，可跳过）→ 复核员 → 报告
               有要修的问题 → 第 1 轮修复交接单（修复方案在前，问题在后）
你             在另一个单独的会话里按交接单修复：先审方案，再改代码（只改工作区，不提交）
/gate          修复校验：验证 → 校验员（先审方案，再逐条校验）
               打地鼠 → 下一轮交接单先换方案，你确认后再修
               没修完 → 下一轮交接单 → 你接着修 → 再运行 /gate …… 直到通过
               第 3 轮还没通过 → 停下，由你裁决怎么继续
你             通过之后自己决定要不要提交
```

## 先审方案，避免打地鼠

打地鼠：报出来的那个例子修好了，产生它的原因还在，换个输入、换个位置，或者到了下一轮，又冒出来。所以每个环节都先审"怎么修"，再看具体问题：

| 环节 | 先审什么 | 发现打地鼠时 |
|---|---|---|
| 审查员（改动是 bug 修复时） | 这次改动修的是根因还是现象 | 排在最前面报出来，附建议方案，再由复核员证伪 |
| 复核员 | 每条建议修法，按根因归组 | 换成新方案写进交接单，并说明原来的建议为什么不行 |
| 修复会话 | 交接单里的方案 | 不改代码，先向你建议新方案，等你确认 |
| 校验员 | 实际的修法，用交接单之外的同类情况去试 | 列出的问题都修好了也不算通过，下一轮先换方案 |

- 有证据才算打地鼠；只有迹象的标"有风险"，由你决定。小改动就能根治的直接算合理，不会要求重构。六条判断标准在 [plan-check.md](skills/gate/templates/plan-check.md)，三个角色共用，要调整就改这一处，再重新安装。
- 同一根因修了两次还没好，下一轮必须换方案。
- 从第 3 轮起，每次没通过都先停下来：`/gate` 判断是任务不合理、修法方向不对、审查过严，还是只差收尾，由你选怎么继续。
- 不增加角色，也不增加模型调用。

## 目录

```text
local-gate/
├── install.sh / install.bat          # 安装脚本（macOS/Linux/Git Bash；Windows cmd/PowerShell）
├── skills/gate/                      # 安装后的 skill 目录就是它的副本
│   ├── SKILL.md                      # 编排：定范围 → 判档 → 验证 → 审查 → 预检 → 复核 → 交接单 → 修复校验循环
│   ├── agents/openai.yaml            # Codex 专用：只允许显式调用
│   ├── roles/                        # 四个角色的提示（子代理定义由它们生成）
│   ├── templates/                    # 修复方案的判断标准、项目规则示例、报告模板、修复交接单模板、接力文档格式
│   └── scripts/gate-helper.sh        # 确定性步骤：定范围、工作区快照和修复差异、每轮存档、规则预检、记录通过、状态、导出、接力目录
└── subagents/                        # 各工具子代理文件的文件头；安装时拼上 roles/*.md 的正文
```

## 安装

Windows（cmd 或 PowerShell）：

```powershell
.\local-gate\install.bat
```

```powershell
.\local-gate\install.bat --target claude codex
```

macOS / Linux / Git Bash：

```sh
sh local-gate/install.sh
```

```sh
sh local-gate/install.sh --target claude,codex
```

- 不带参数时，只装到配置目录已经存在的工具；`--target all` 会把五个工具都装上。
- 其他选项：`--uninstall` 卸载，`--dry-run` 只显示要做的操作，`--force` 覆盖不是本脚本装的同名文件。
- 重复运行就是更新。脚本只会覆盖或删除带安装标记的文件。

## 装到哪里、怎么触发

| `--target` | 工具 | skill | 子代理 | 手动触发 |
|---|---|---|---|---|
| `claude` | Claude Code | `~/.claude/skills/gate` | `~/.claude/agents/gate-*.md` | `/gate` |
| `codex` | Codex | `~/.agents/skills/gate`（共用） | `~/.codex/agents/gate-*.toml` | `$gate` |
| `kcode` | Kimi Code | `~/.agents/skills/gate`（共用） | `~/.kimi-code/agents/gate-*.md` | `/skill:gate` |
| `zcode` | ZCode | `~/.agents/skills/gate`（共用） | `~/.zcode/agents/gate-*.md` | `/gate` |
| `deepseek` | DeepSeek Harness | `~/.agents/skills/gate`（共用） | 不需要，用自带的 `subagent` 工具 | `/gate` |

- **为什么共用一份**：Codex、Kimi Code、ZCode、DeepSeek Harness 都会读 `~/.agents/skills`。各装一份的话，同一个工具里会出现两个 `gate`。卸载其中一个工具时，只要还有别的工具在用，共用的那份就会保留。
- **副作用**：其他也读 `~/.agents/skills` 的工具（比如 Cline、Warp）也能看到这个 skill，但它只能手动触发。
- **可用环境变量改目录**：`CLAUDE_CONFIG_DIR`、`CODEX_HOME`、`KIMI_CODE_HOME`、`ZCODE_STORAGE_DIR`、`DSH_HOME`。
- **安装时会写入实际路径**：SKILL.md 里的 `{{SKILL_DIR}}` 和 `{{SH}}` 会换成真实路径。在 Windows 上，`{{SH}}` 指向 Git 自带的 `bin/sh.exe`，所以从 PowerShell 调用辅助脚本也能正常运行。

## 使用

1. 写代码。提交不提交都可以：默认范围是上次通过之后的提交，加上工作区里还没提交的改动（包括未跟踪的新文件）。
2. 在工具里手动运行 `/gate`（Codex 用 `$gate`，Kimi Code 用 `/skill:gate`），后面可以跟一句改动意图。也可以指定某个提交或 `A..B` 范围，这时只审提交里的内容。加 `--skip-security` 跳过安全审查，或者在流程中途说一声。
3. 第一次在某个仓库运行时，会生成 `~/.agent-review/profiles/<仓库目录名>.yml`。请把里面的 `checks` 改成这个项目真实的命令。这份规则各工具共用。
4. 结论是"待修复"时，`/gate` 给出第 1 轮修复交接单。开一个新的、单独的会话（哪个工具都行），把交接单交给它修复：它先审方案，觉得有打地鼠的风险就停下来建议新方案，等你确认；只改工作区，不要提交。
5. 修完后回到 `/gate` 的会话说一声，或者在任何工具里再运行一次 `/gate`：校验员先审实际的修法，再对照交接单逐条校验，并检查修复差异有没有引入新问题。没通过就给出下一轮交接单，回到第 4 步，直到通过；换了方案，或者到了第 3 轮，会先问你。
6. 通过之后由你决定要不要提交。提交之后再运行一次 `/gate`：它认出提交的内容就是通过的那份，只补记录，不调用模型。推送前运行 `/gate status` 确认。

审查记录放在 `<仓库>/.git/agent-review/` 下，不会被提交：

- `reports/`、`last.json`、`backlog.md`、`log.jsonl`：每次的报告、上次的结论、Pre-existing 问题、每次一行的统计；
- `passed`：通过的提交；`passed-states/`：通过时还没提交的内容（最多留 10 份），提交之后据此认出来；
- `handoff.md`：当前这一轮的修复交接单，修复会话只在末尾的"方案变更"里补充；`reviewed/`：交接单写出时的工作区快照；`fix.diff`：最近一次修复校验的修复差异；`current/`：最近一次运行开始时的工作区快照；
- `rounds/`：这次修复循环里每一轮的交接单和修复差异，校验员据此看同一处是不是修了又修；下一次完整审查写出新的交接单时清空。

## 跨工具接力

想让不同工具担任不同角色时（比如 Codex 审查、Claude Code 复核），给 `/gate` 一个接力目录。每一步的结果写成文档放进这个目录，下一个工具从文档接着做。

```text
# 1. 在 Codex 里只跑审查员：生成 task.md 和 reviewer.md
$gate --role reviewer --dir D:\gate-relay\fix-paging 修复分页越界

# 2. 在 Claude Code 里只跑复核员：读 reviewer.md，写出 refuter.md
/gate --role refuter --dir D:\gate-relay\fix-paging

# 3. 在任意工具里完成：验证、报告、交接单和记录；已有文档的步骤不再调用模型
/gate --dir D:\gate-relay\fix-paging

# 4. 待修复时：在另一个会话里按交接单修复，再在任意工具里校验（带不带 --dir 都行），直到通过
/gate --dir D:\gate-relay\fix-paging
```

- 第 2 步可以省略：第 3 步发现还没复核，会在当前工具里补上。在一个工具里只给 `--dir`、不给 `--role`，就是照常跑完整流程，同时把每一步的文档留在目录里。
- 角色：`reviewer`（审查员）、`security-reviewer`（安全审查员）、`refuter`（复核员）。复核员要等需要的审查文档齐了才跑；T3 或涉及安全的改动还要先跑安全审查员，除非你跳过（`--skip-security`，task.md 里记为 `security: skipped`）。校验员不单独接力：修复校验在哪个工具里运行，校验员就在哪个工具里跑，每一轮的报告会同步到目录里的 `report.md`。
- 每次运行结束都会告诉你下一步运行什么；`/gate status --dir <目录>` 随时查看各文档的状态。
- 一个目录对应一个审查范围：第一次运行时生成任务单 `task.md`，把范围固定成完整提交号；范围包含未提交的改动时，还会记下这份内容的指纹。之后在哪个工具里运行都按它审。审查完成之前工作区变了，就不能再接着跑角色，需要换一个目录；新的范围也换一个目录。
- 文档写好后由辅助脚本封存（`relay-seal`），记下它对应的范围和依据的文档。上游文档变了，下游文档会标成 `stale`，会直接重跑；已经完成的角色要重跑时会先问你。
- 也可以手写某个角色的文档，比如整理别的工具给出的审查结果：目录里要先有 `task.md`，按 `skills/gate/templates/relay-doc.md` 的格式写好，再在仓库里运行 `sh <skill 目录>/scripts/gate-helper.sh relay-seal <目录> <角色>` 封存（Windows 上用 Git 的 `sh.exe`）。
- 接力目录最好放在仓库外。范围包含未提交的改动时必须放在仓库外（或者被 git 忽略），否则目录里的文件也会被当成未提交的改动。审的是已提交的范围、目录又放在仓库里时，每轮封存的 `report.md` 同样会被算成改动，`/gate` 会把只改了它的情况当成"还没修"。工具的沙箱不允许写这个目录时，会请求授权。
- 在不同电脑之间接力时，要自己同步这个目录，并确保对方仓库里有这些提交（需要时由你 fetch）；包含未提交改动的范围只能在同一个工作区里接力。审查记录（`passed`、`last.json` 等）和之后的修复校验都在完成流程的那台电脑上。

## 已验证与未验证

- **已验证**：
  - 辅助脚本在临时仓库里跑过 183 项检查，dash、bash、busybox sh 各一遍，另外把 awk 换成 mawk、把 awk/sed/sort 等换成 busybox 版本各跑一遍。覆盖：已提交和未提交的范围（含未跟踪文件、带中文和空格的路径、从子目录运行）、规则预检、交接单之后的多轮修复差异（修改、新增、删除、期间有新提交）、旧格式的记录、按提交和按未提交内容记录通过、提交或 amend 之后自动认出通过的内容、部分提交、变基后只重跑验证、接力目录（工作区指纹、跳过安全审查、过期检测、报告随修复校验更新）；也确认了脚本不往对象库写东西、不改 index；
  - 加了每轮存档之后，又跑过 85 项检查，dash、bash、bash --posix、busybox sh 分别配 mawk 和 busybox awk。覆盖：多轮修复的存档、几轮都改到的文件、交接单写出后被改过、同一轮里重写交接单、旧版本留下的记录、记录没更新就存档时的保护；并用同一套步骤对比了新旧脚本，原有的输出没有变化；
  - 两个安装脚本都在临时 HOME 里装过、卸过，覆盖自动检测、`all`、部分卸载、`--dry-run`、保护别人的同名文件、`--force`、退出码；这次加了修复方案审查之后，`install.sh` 在临时 HOME 里把五个工具重新装卸过一遍；
  - 生成的 TOML 和 YAML 都用解析器检查过；
  - 加修复方案审查之前的版本实际用过 8 次任务，共 29 轮修复校验，包括跨工具接力。有运行记录的是 Codex、Claude Code、ZCode，以及手动接力的 Antigravity 和 Devin。
- **未验证**：
  - 这次改动之后，辅助脚本还没有在 Windows（Git 的 sh.exe）和 macOS 上跑过，`install.bat` 也没有重新跑过；
  - 修复方案审查的提示还没有在真实工具里跑过，打地鼠判得准不准，要看接下来几次使用；
  - Kimi Code 和 DeepSeek Harness 里还没有运行记录。
- **kcode**：按 Kimi Code 处理，配置目录是 `~/.kimi-code`。
- **"只能手动触发"的写法**：
  - Claude Code、Kimi Code、DeepSeek Harness 用 `disable-model-invocation: true`；
  - Codex 用 `agents/openai.yaml` 里的 `allow_implicit_invocation: false`；
  - ZCode 的程序里没找到这个字段，SKILL.md 的描述里也写明了不要自动调用。
- **子代理的写法**来自各工具的文档或安装包，各工具实际怎么调用子代理（尤其是 Codex 的 `spawn_agent` 和 ZCode）还需要在真实环境里确认。
- **Codex 子代理**会继承主会话的沙箱和审批设置；"只读 git"靠提示约束。
