---
name: gate
description: "本地评审关卡，只在用户手动运行时使用，不要自动调用。全程不做 git 写操作，也不要求先提交：审查已提交和未提交的改动，复核后写出修复交接单，由用户在另一个单独的会话里修复，再由校验员校验，没通过就接着修，直到通过。每个环节都先审修复方案，避免打地鼠式的修补。参数可以是 status、某个提交或 A..B 范围，后面可以跟一句改动意图；加 --skip-security 跳过安全审查。加 --dir <目录> 时每一步的结果写成文档、已有的文档直接接着用；再加 --role 只跑一个角色，用来在不同工具之间手动接力。"
disable-model-invocation: true
argument-hint: "[--skip-security] [--dir <目录> [--role reviewer|security-reviewer|refuter]] [status | <提交> | <A..B>] [改动意图]"
---

# /gate：本地评审关卡

- 本 skill 目录：`{{SKILL_DIR}}`
- 辅助脚本：`"{{SH}}" "{{SKILL_DIR}}/scripts/gate-helper.sh" <子命令>`。在 PowerShell 里要在前面加 `&`。脚本不改仓库（只用只读 git 命令），输出 `KEY=VALUE` 行。
- 如果上面显示的还是 `{{SKILL_DIR}}` 这样的占位符（没有用安装脚本），就把它换成本 SKILL.md 所在的目录，`{{SH}}` 换成 `sh`。

## 流程

```text
/gate [范围] [意图]   完整审查：定范围 → 判档 → 验证 → 审查（+ 安全审查，可跳过）→ 预检 → 复核 → 报告
                      改动是 bug 修复：审查员先审修法有没有打地鼠，再找别的问题
                      有要修的问题：复核员审过建议修法，写第 1 轮修复交接单（方案在前，问题在后），到此为止
（用户：在另一个单独的会话里按交接单修复；先审方案，有打地鼠的风险就停下来换方案；只改工作区，不提交）
/gate                 修复校验：验证 → 校验员（先审方案，再逐条校验）→ 通过就结束
                      打地鼠：下一轮交接单先换方案，用户确认之后再修
                      没修完：写下一轮交接单，用户接着修，再运行 /gate …… 直到通过
                      第 3 轮还没通过：停下，由用户裁决怎么继续
（用户：通过之后自己决定要不要提交）
```

只有四个角色：审查员 `gate-reviewer`、安全审查员 `gate-security-reviewer`、复核员 `gate-refuter`、校验员 `gate-verifier`。你负责编排，不改代码。

## 先审方案，再看问题

打地鼠：报出来的那个例子修好了，产生它的原因还在，换个输入、换个位置，或者到了下一轮，又冒出来。所以每个环节都先审"怎么修"，再看具体问题：

| 环节 | 先审什么 | 打地鼠时 |
|---|---|---|
| 审查员（改动是 bug 修复时） | 这次改动的修法 | 报成 `[Important][方案]`，排在其他候选前面 |
| 复核员 | 每条建议修法 | 换成新方案，写进交接单 |
| 修复会话 | 交接单里的方案 | 不改代码，先向用户建议新方案 |
| 校验员 | 实际的修法 | 列出的问题都修好了也不算通过，下一轮交接单先换方案 |

- 判断标准只有一份：`{{SKILL_DIR}}/templates/plan-check.md`。结论有三种：合理、打地鼠（有证据）、有风险（只有迹象，由用户决定）。
- 启动审查员、复核员、校验员时，都把这份文件的路径传给它；它读不到这个路径时，把全文放进任务说明。
- 报告和交接单里，方案也写在问题前面。

## 铁律

1. 全程不做 git 写操作，只用只读命令：diff、show、log、blame、rev-parse、rev-list、merge-base、patch-id、cat-file、ls-files、archive、status，以及不带 `-w` 的 hash-object。不做 commit、push、pull、fetch、merge、rebase、reset、checkout、switch、stash、tag、add、rm、mv、restore、clean、cherry-pick、revert，也不创建、删除或改名分支。需要这些操作才能继续时，停下来告诉用户。
2. 不要求提交：审查范围可以包含未提交的改动，修复也留在工作区里校验。不要为了让流程继续而要求用户提交，也不要替用户提交。
3. 你不改代码：修复由用户在另一个单独的会话里完成，交接单里同样写明只改工作区、不做 git 操作。
4. 启动每个子代理时，都把第 1 条写进它的任务说明。
5. 不调用其他 skill；需要独立审查或校验时只启动子代理。
6. 只在用户明确运行本 skill 时执行。
7. 模型调用：完整审查 T0 为 0；T1 起为审查 1，加安全审查 1（需要且没被跳过时），加复核最多 1。之后每轮修复校验最多 1 次（校验员），每一轮都由用户修完之后触发；从第 3 轮起，没通过就停下来由用户裁决。审方案不另外启动角色。接力模式按任务计：接力目录里已封存的角色文档算作已经调用过；文档已经 `done` 的角色要重跑，先问用户。

## 参数

- 不带参数：默认范围是上次通过之后的提交，加上工作区里还没提交的改动（包括未跟踪的新文件）。上次结论是"待修复"时，改为修复校验。
- `status`：只看状态，见"status 模式"。
- 提交号，或 `分支~n` 之类：只审这一个提交（只看提交里的内容）。
- `A..B`：审这个范围。
- `--skip-security`：跳过安全审查员，即使按规则需要。用户在流程中途说"跳过安全审查"也一样。报告里写明"安全审查：用户跳过"。
- `--dir <目录>`：接力模式，见"接力模式"。每一步的结果写成文档放进这个目录，目录里已有的文档直接拿来用。
- `--role <角色>`：只跑一个角色，必须同时给 `--dir`（没给就先问用户要目录）。角色是 `reviewer`（审查员）、`security-reviewer`（安全审查员）、`refuter`（复核员）。校验员不单独跑：修复校验每一轮都很小，在哪个工具里运行本 skill，校验员就在哪个工具里跑。
- 其余文字是这次改动的意图。没有意图就先问用户要一句话；接力目录里已有任务时用任务单里的意图；修复校验沿用上次报告里的意图。

## 步骤

带 `--dir` 时，第 1、2 步换成"接力模式"里的"读取接力目录"，其余步骤的差别也见那一节。

### 1. 定范围

运行 `range`（指定了提交或范围就加在后面），按 `MODE` 处理：

| MODE | 含义 | 做法 |
|---|---|---|
| `full` | 完整审查 | 继续第 2 步 |
| `fix_check` | 上次结论是"待修复"，工作区或新提交里已经有了改动 | 按"修复校验"处理 |
| `fix_pending` | 上次结论是"待修复"，但代码和交接单写出时一样 | `PLAN` 是 `replan` 或 `stop` 时，先照第 9 步请用户决定。然后把交接单（`HANDOFF`）的全文和路径给用户：在另一个单独的会话里按它修复，改完再运行本 skill；结束 |
| `verify_only` | 同步远端后提交号变了，但内容都审过，也没有未提交的改动 | 只跑第 3 步验证；通过就运行 `mark-pass PASS_FROM TARGET`，结束 |
| `already_passed` | 现在的内容（包括未提交的改动）已经通过 | 告诉用户，结束 |

同时记下 `BASE`、`TARGET`、`PASS_FROM`、`WORKTREE`、`UNTRACKED_LIST`、`COMMITS`、`FILES`、`LINES`、`READ_FROM`、`STATE_DIR`、`PROFILE`、`PROFILE_EXISTS`。输出里有 `PROMOTED` 时，说明之前通过的未提交改动已经被用户提交，脚本补上了通过记录。

- 审查范围：`WORKTREE=no` 时是 `git diff BASE TARGET`。`WORKTREE=yes` 时 `TARGET` 是 `WORKTREE`，范围包含未提交的改动：用 `git diff BASE` 和工作区比，`UNTRACKED_LIST` 里的未跟踪文件整份都算新增。
- `READ_FROM=worktree` 时直接读工作区文件，否则用 `git show TARGET:<路径>`。
- `PROFILE_EXISTS=no`：运行 `profile-init` 生成项目规则，和用户一起把 `checks` 改成这个项目真实的命令后再继续。
- `LINES` 扣掉 `skip_paths` 和生成文件后，仍然超过 `split_over_lines` 时：能分段就分段审，每个提交一段（`<提交>^ <提交>`），未提交的改动单独一段（`HEAD WORKTREE`）；只有一段就超过的，提醒用户拆分。用户坚持就继续，并把人工档位提一级。
- `UNTRACKED_LIST` 里明显有不该审的文件（构建产物、依赖目录）时，提醒用户检查 `.gitignore`，审查时按 `skip_paths` 跳过它们。

### 2. 判档

按项目规则的 `tiers` 判档：命中 T3 路径就是 T3；命中 T2 路径至少是 T2；所有文件都匹配 `T0_only_if_all_match` 才是 T0；其余是 T1。你可以因为语义风险升档（例如改了所有用户都会走到的默认值），要写明理由；不能降档。

同时决定要不要安全审查：T3，或者改动涉及输入处理、权限、密钥、依赖时需要。用户要求跳过时不跑（见参数），报告里写明。

### 3. 验证

- `READ_FROM=worktree` 就在仓库根目录跑，未提交的改动也在验证范围内。否则先运行 `export TARGET <临时目录>` 导出代码，在那里跑（需要先装依赖）。临时目录要放在仓库外，否则会被当成未提交的改动。
- 按档位执行 `checks`：T0 跑 `fast`；T1 跑 `fast`、`build`、`test_related`（`{files}` 换成改动的文件）；T2/T3 跑 `fast`、`build`、`test_full`。T2/T3 的行为变更还要实际运行或复现一次，T3 再加失败路径。
- 每条命令和原始输出都写进报告，不要转述；输出太长就保留开头和结尾。
- 有命令失败：结论是 `verify_failed`，跳到第 8 步写报告，然后结束。用户修好之后再运行本 skill，会重新完整审查。

### 4. 审查（T0 跳过）

按"启动独立角色"启动审查员 `gate-reviewer`。需要安全审查且用户没有跳过时，同时启动安全审查员 `gate-security-reviewer`，两个并行。只传给它们这些内容：

- 铁律第 1 条；
- 读改动的方式：`git diff BASE TARGET`；`WORKTREE=yes` 时是 `git diff BASE`，再加上 `UNTRACKED_LIST`；
- 读代码的方式（工作区，或 `git show TARGET:<路径>`）；
- 改动意图；
- 项目规则文件的路径；
- `plan-check.md` 的路径（只传给审查员）。

不要把你自己的推理，也不要把写代码时的对话传给它们。改动是不是 bug 修复，由审查员自己判断。

### 5. 规则预检

把审查员和安全审查员报的每条 Pre-existing 的位置交给 `in-changed BASE TARGET <文件:行> ...`（`TARGET` 是 `WORKTREE` 时照写）。结果是 `changed` 的，改成 Important 候选。

### 6. 复核

把全部候选（Important、Nit、Pre-existing，包括安全审查员报的）和 `plan-check.md` 的路径一次交给复核员 `gate-refuter`；一条候选都没有就跳过。复核员会核对级别，把标低的升为 Important，并对每条 Important 给出 CONFIRMED / REFUTED / UNSURE；再把 CONFIRMED 按根因归组，审过每一组的建议修法，写出修复方案。

### 7. 修复交接

- 有 CONFIRMED 时，按 `{{SKILL_DIR}}/templates/handoff.md` 写第 1 轮修复交接单，存到 `report-path` 给出的 `HANDOFF`，报告里也附上全文。
- "修复方案"照复核员的 `[方案 A]`、`[方案 B]` 写，每个问题注明属于哪一组。复核员换掉的建议修法不要再写进交接单，只在"方案审查"里说明它为什么不行。
- 复核结果里没有修复方案时（比如旧版本写的接力文档），由你按 `plan-check.md` 归组并审过建议修法，再写交接单。
- 不要自己修，也不要启动子代理去修：修复交给用户在另一个单独的会话里完成。
- 你认为某条 CONFIRMED 不成立，或者不认同某个方案时，不要自己驳回或改掉：写明反证，交给用户决定。

### 8. 报告与记录

- 运行 `report-path <档位>` 拿到报告路径和其他记录文件的路径，按 `{{SKILL_DIR}}/templates/report.md` 写报告，首行是结论。
- 结论只有四种：`pass`（没有 CONFIRMED，也没有 UNSURE）、`needs_fix`（有 CONFIRMED）、`needs_decision`（只剩 UNSURE，或需要用户裁决）、`verify_failed`。
- 覆盖写 `LAST_JSON`，每个键单独一行：

  ```json
  {
    "result": "needs_fix",
    "mode": "full",
    "round": 1,
    "plan": "ok",
    "tier": "T2",
    "base": "<BASE>",
    "target": "<TARGET，可能是 WORKTREE>",
    "pass_from": "<PASS_FROM>",
    "report": "<报告路径>",
    "handoff": "<HANDOFF；没有交接单就写空字符串>",
    "relay": "<接力目录；不是接力模式就写空字符串>",
    "time": "<NOW>"
  }
  ```

  `round`：结论是 `needs_fix` 时写交接单的轮次（完整审查之后是 1），其他结论写刚做完的轮次（完整审查是 0）。

  `plan`：结论是 `needs_fix` 时写下面三种之一，其他结论写空字符串。
  - `ok`：交接单里的方案可以直接照着修。
  - `replan`：已经写好的修法被判为打地鼠，交接单换了方案，等用户确认。只是复核员换掉了审查员的建议修法时，仍然写 `ok`。
  - `stop`：第 3 轮起没通过，等用户裁决。

- 结论是 `needs_fix` 时，先写好交接单和 `last.json`，再运行 `save-state`：它记下这次审查时的工作区，修复校验拿它和修好之后的工作区对比；同时按 `last.json` 里的轮次存档这份交接单。输出 `WARNING` 说没有存档时，按提示改好再运行一次。
- 结论是 `pass` 时运行 `mark-pass PASS_FROM TARGET`。`TARGET` 是 `WORKTREE` 时照写：脚本会记下这份未提交的内容，等用户提交之后自动认出来。
- 没有升级的 Pre-existing 追加到 `BACKLOG`。
- 在 `LOG` 里追加一行 JSON，字段：`time`、`tier`、`mode`、`round`、`result`、`llm_calls`、`security`（`yes` / `no` / `skipped`）、`plan`（和 `last.json` 一样）、`important`、`upgraded`、`refuted`、`unsure`、`dismissed`。

### 9. 人工确认与交给用户

按档位请用户确认（T0 跳过）：T1 读报告；T2 看审查员建议的最多 3 处；T3 关键部分逐行读，并确认回滚办法。

- 先请用户把方案定下来，再交出交接单：
  - `plan` 是 `replan`：对比着说明原来怎么修、为什么是打地鼠、新方案怎么改、改动有多大、哪些行为会变。用户可以按新方案修（建议这样），可以自己给方案，也可以维持原来的修法、接受风险。
  - 有方案标着"有风险"：说明是什么迹象、建议怎么改，由用户决定换不换。
  - `plan` 是 `stop`：照"第 3 轮还没通过"处理。
  - 用户决定之后，更新报告和交接单，把 `plan` 改成 `ok`，再运行一次 `save-state`。用户接受的风险写进这组方案的"方案审查"，并记入 `BACKLOG`；没有别的要修时，按 `pass` 处理。
- 用户对 UNSURE 或有异议的问题做出裁决后，按裁决更新报告、`last.json` 和结论：改成 `pass` 时运行 `mark-pass PASS_FROM TARGET`；要修的写进交接单，改成 `needs_fix`，运行 `save-state`。
- 用户驳回某条发现时，问要不要把它写进项目规则的 `do_not_report`。
- 结论是 `needs_fix` 时，把交接单全文和路径交给用户，并告诉用户：开一个新的、单独的会话（哪个工具都可以），把交接单交给它修复；它会先审方案，觉得有打地鼠的风险时会停下来建议新方案，等用户确认；修复只改工作区，不提交；修完回到这里说一声，或者在任何装了本 skill 的会话里再运行一次本 skill，就会进入修复校验。
- 结论是 `pass` 时告诉用户：提交与否由用户决定，本流程不做 git 操作；提交之后再运行一次本 skill，会认出这份通过的内容，只补记录，不调用模型。

## 修复校验（MODE=fix_check）

用户按交接单修完之后运行本 skill，或者回到原来的会话说修好了（这时从第 1 步重新开始，`range` 会给出 `fix_check`）。每一轮：

1. 从 `range` 的输出里取：
   - `ROUND`（第几轮修复）、`LAST_TIER`（档位沿用它）、`LAST_REPORT`（意图和前几轮的结果取自这里）、`RELAY`。
   - `HANDOFF`（这一轮的交接单）。`HANDOFF_CHANGED=yes` 说明写出之后被改过，和存档 `HANDOFF_SAVED` 比较：只补了末尾的"方案变更"就照常继续；别的内容也变了就问用户，是用户自己改的以现在的为准，不是就以存档为准。
   - `FIX_DIFF`（修复差异文件：从交接单写出时的工作区到现在的工作区，包含未提交的改动和期间的新提交）、`FIX_FILES`、`FIX_LINES`。修复差异明显超出交接单涉及的范围时，提醒用户里面可能混进了别的改动。
   - `OLD_FILES`、`OLD_REF`（修复之前的代码）：`OLD_FILES` 目录里有的文件从那里读，没有的用 `git show OLD_REF:<路径>`。
   - `ROUNDS_DIR`：前几轮的交接单 `r<轮次>-handoff.md` 和修复差异 `r<轮次>-fix.diff`。旧版本留下的记录没有存档，缺的从 `LAST_REPORT` 和同目录里更早的报告取。
   - `REPEAT_FILES`：这一轮和前几轮的修复都改过的文件，后面是哪几轮。
   - 接力目录放在仓库里时，封存报告也会被算成改动。`FIX_DIFF` 里只有接力目录的文件，说明代码还没改，按 `fix_pending` 处理，不启动校验员；`REPEAT_FILES` 里的这些文件也不算。
2. 照跑第 3 步验证，在工作区跑。有命令失败时，这一轮不通过，失败的命令和输出写进下一轮交接单；校验员照常启动。
3. 启动校验员 `gate-verifier`，只传：铁律第 1 条；交接单的路径和全文；`FIX_DIFF` 的路径；读代码的方式（工作区），以及修复之前的代码怎么读；改动意图；项目规则文件和 `plan-check.md` 的路径；第 2 轮起还有前几轮交接单和修复差异的路径、前几轮已经解决的问题、`REPEAT_FILES`。不要把你自己的推理传给它。
4. 定结论，先看方案，再看逐条结果：

   | 方案 | 逐条校验和验证 | 结论 |
   |---|---|---|
   | 有打地鼠 | 不管结果怎样 | `needs_fix`，`plan` 写 `replan`：下一轮交接单先换方案 |
   | 没有打地鼠 | 有没修完的、有新问题，或者验证失败 | `needs_fix`，`plan` 写 `ok` |
   | 没有打地鼠，但有风险或 UNSURE | 其余都已解决，验证也通过 | `needs_decision`：请用户裁决 |
   | 都合理 | 每一条都已解决，没有新问题和 UNSURE，验证也通过 | `pass` |

   - 按模板写第 `ROUND+1` 轮交接单，只列没修完的问题、新问题和失败的验证命令。换了方案的那一组，写明原来的修法为什么不行；同一根因以前修过的，写明前几次为什么没修住。
   - 用户裁决之后：算解决的按 `pass` 处理；要修的写进下一轮交接单，按 `needs_fix` 处理。
   - 换过方案、`FIX_LINES` 又超过 `split_over_lines` 时，`pass` 之前告诉用户：校验员只看修复差异，建议对整个范围重新完整审查一次。用户同意时，结论写 `needs_decision`，不运行 `mark-pass`；再运行一次本 skill 就会重新完整审查。
5. `ROUND` 是 3 或更大、又没通过时，照"第 3 轮还没通过"处理。
6. 按第 8 步写报告和记录：模式写 `fix_check` 和轮次，`base`、`pass_from` 沿用 `range` 的输出；`pass` 时运行 `mark-pass PASS_FROM TARGET`，`needs_fix` 时运行 `save-state`。校验员报的 Pre-existing 追加到 `BACKLOG`。`RELAY` 不为空时，报告写完后再运行 `relay-seal <RELAY> report <报告路径>`，并在 `last.json` 里保留 `relay`。`LOG` 那行的字段换成：`time`、`tier`、`mode`、`round`、`result`、`plan`、`llm_calls`、`resolved`、`unresolved`、`new`、`unsure`。
7. 按第 9 步收尾：`needs_fix` 就把新一轮交接单交给用户，请用户在单独的会话里接着修（还用原来那个修复会话，或者新开一个都行；换了方案时建议新开一个，免得沿用原来的思路），修完再运行本 skill；`pass` 时 T2/T3 请用户看一眼修复差异，T3 再确认回滚办法。

没通过就进入下一轮，直到通过。用户想先停下时，结论保持 `needs_fix`，之后随时运行本 skill 接着校验。想放弃这次修复、重新完整审查时，给出明确的提交或范围运行本 skill。

### 第 3 轮还没通过

从第 3 轮起，每次没通过都先停下来由用户裁决，不要直接让用户接着修：

1. 照常写报告、下一轮交接单和记录，`plan` 写 `stop`。
2. 对照 `ROUNDS_DIR` 和 `LOG` 里各轮的结果，判断是哪一种情况，连同依据和建议写进报告的"收敛情况"：
   - 任务或范围不合理：一次改得太多，或者要求互相矛盾。建议拆分，或者缩小范围。
   - 修法方向不对：一直在同一处打补丁。建议换方案。
   - 审查过严：只差补测试、极端输入、兼容从未提交过的中间版本，或者超出这次的意图。建议降为 Nit 或驳回，记入 `BACKLOG`。
   - 只差收尾：问题一轮比一轮少，剩下的很明确。建议再修一轮。
3. 请用户选，然后按第 9 步更新报告、交接单和记录。选完之后没有要修的问题时，按 `pass` 处理。

## status 模式

运行 `status`，用中文简要告诉用户：上次结论（`LAST_RESULT`；待修复时还有第几轮 `LAST_ROUND`、交接单 `HANDOFF`，以及 `LAST_PLAN`：`replan` 是换了方案等用户确认，`stop` 是第 3 轮起没通过、等用户裁决）、最新提交是否已通过（`HEAD_PASSED`）、有没有未提交的改动以及它们是否已通过（`WORKTREE_CLEAN`、`WORKTREE_PASSED`）、下次运行会做什么（`NEXT_MODE`）、还有几个提交没审（`UNREVIEWED_COMMITS`）。不启动子代理，不跑验证。

带 `--dir` 时改为运行 `relay <目录>`，告诉用户范围、档位、各文档的状态和下一步（见"下一步"表）。

## 接力模式（--dir）

用来在不同工具或会话之间手动接力完整审查，比如在 Codex 里只跑审查员，再到 Claude Code 里复核并完成报告。每一步的结果写成文档放进用户给的接力目录，下一步从文档接着做。一个接力目录只对应一个审查范围，新的范围换一个目录。之后的修复校验不用另外的目录：记录在 `.git/agent-review/` 里，在这台电脑、这个工作区的任何工具里运行本 skill 都可以，每一轮的报告会同步到目录里的 `report.md`。

| 文件 | 内容 | 由谁写 |
|---|---|---|
| `task.md` | 任务单：范围、档位、安全审查（`yes` 需要 / `no` 不需要 / `skipped` 需要但用户跳过）、意图。范围包含未提交的改动时 `target` 是 `WORKTREE`，`state` 是这份内容的指纹 | `relay-init` 生成，你补上意图 |
| `reviewer.md`、`security-reviewer.md`、`refuter.md` | 角色的完整结果 | 跑这个角色的会话，格式见 `{{SKILL_DIR}}/templates/relay-doc.md` |
| `report.md` | 最新报告的副本：完成流程时写入，之后每轮修复校验更新 | 完成流程或修复校验的会话 |

角色文档写好后运行 `relay-seal <目录> <角色>` 封存，报告副本用 `relay-seal <目录> report <报告路径>`。脚本会补上范围和它依据的文档，并检查结果是否完整；报错时按提示改好再封存。没封存的文档不算数。

### 读取接力目录

运行 `relay <目录>`（新建任务时把提交或范围加在后面），按 `TASK` 处理：

- `missing`：还没有任务。按第 1 步处理 `MODE`、`PROFILE_EXISTS` 和分段：只有 `full` 继续（`fix_check`、`fix_pending` 说明上次的修复还没校验完：告诉用户先运行本 skill 校验，或者给出明确的范围）；要分段审时，告诉用户每段用一个接力目录。照第 2 步判档并决定安全审查，然后运行 `relay-init <目录> <档位> <yes|no|skip> [提交 | A..B]`（`skip`：需要安全审查但用户要跳过），再把 task.md 里的 `TODO-INTENT` 换成意图、`TODO-TIER-REASON` 换成判档理由。范围包含未提交的改动时，接力目录必须在工作区外（或者被 git 忽略），否则 `relay-init` 会报错。
- `incomplete`：补全 task.md 里的 `tier`、`security`、意图或判档理由。
- `ready`：范围、档位和意图都以 task.md 为准，不再判档；参数里的意图和它不同时告诉用户。需要升档时改 task.md 的 `tier`、`security` 行，只能升。用户要跳过安全审查时，把 `security` 改成 `skipped`（安全审查文档已经 `done` 时不用改，照常使用）。

其余输出（`BASE`、`TARGET`、`WORKTREE`、`READ_FROM`、`PROFILE` 等）和 `range` 的含义相同。`STATE` 只在任务包含未提交的改动时出现：`same` 表示工作区和创建任务时一样；`changed` 表示变了，不能再跑角色或完成流程。`DOC_<角色>` 是各文档的状态：`done` 可以直接用；`missing` 还没有；`stale` 是它依据的文档后来变了，要重跑；`invalid` 时把 `_NOTE` 里的原因告诉用户，问是重跑还是由用户修好文档。`CANDIDATES` 是审查文档里的候选总数，`NEXT` 是下一步，`WARNING` 要转告用户。

### 只跑一个角色（--role）

1. 读取接力目录。`STATE=changed` 时角色文档已经不能封存：按"下一步"表里 `changed` 那一行告诉用户，然后结束。`NEXT` 是 `fix` 或 `done` 时审查已经完成：告诉用户，问是否还要重跑这个角色。这个角色的文档是 `done` 或 `invalid` 时先问用户是否重跑，重跑后依赖它的文档会变成 `stale`；是 `stale` 就直接重跑。
2. 只启动这一个角色：
   - 审查员、安全审查员：T0 任务先问用户是否照跑。按第 4 步启动。`SECURITY=skipped` 时用户仍然可以要求跑安全审查员，文档封存后照常使用。
   - 复核员：审查员文档要是 `done`；`SECURITY=yes` 时安全审查员文档也要是 `done`，缺了就告诉用户：先跑安全审查员，或者加 `--skip-security` 跳过（你把 task.md 的 `security` 改成 `skipped`）。`CANDIDATES=0` 时不用复核，告诉用户直接完成流程。否则按第 5、6 步：取出所有 `done` 的审查文档里的全部候选，预检之后一次交给复核员。
3. 按模板写文档，然后封存。
4. 告诉用户：文档路径、一行结果摘要、下一步。

只跑一个角色时不跑验证、不改代码，也不写 `.git/agent-review/` 里的记录。

下一步：

| `NEXT` | 告诉用户 |
|---|---|
| `reviewer`、`security-reviewer`、`refuter` | 运行 `--role <这个角色> --dir <目录>` |
| `finish` | 运行 `--dir <目录>`：验证、报告、交接单和记录 |
| `fix` | 审查已经完成，结论是待修复：在另一个单独的会话里按交接单修复，然后运行本 skill 校验（带不带 `--dir` 都可以） |
| `done` | 已经完成，结论在目录里的 report.md |
| `changed` | 工作区在创建任务之后变了：换一个新的接力目录重新开始，或者把工作区改回创建任务时的样子 |
| `init` | 目录里还没有任务：用 `--role reviewer --dir <目录>` 开始，或者用 `--dir <目录>` 跑完整流程 |
| `task` | 先补全 task.md |
| `none` | 没有需要审查的内容，原因见 `MODE` |

命令可以在任何装了本 skill 的工具里运行：Claude Code、ZCode、DeepSeek Harness 用 `/gate`，Codex 用 `$gate`，Kimi Code 用 `/skill:gate`。

### 完成流程（只给 --dir）

读取接力目录后按 `NEXT`：`fix` 就按"修复校验"处理（运行 `range`，和不带 `--dir` 一样）；`changed` 就告诉用户，然后结束；其余照常走第 3–9 步，差别是：

- 审查、安全审查、复核：文档是 `done` 就直接用它的结果，不再启动角色（T0 任务里有审查文档时，它的候选也照常复核）；缺的、`stale` 的照常启动，结果写成文档并封存。`SECURITY` 不是 `yes` 时，没有安全审查文档也可以完成。
- 预检：复核文档已经是 `done` 时跳过，预检结果在复核文档里。
- 报告：模型调用次数把目录里的文档算进去，并写明每个角色由哪个工具执行。写完报告就封存副本；人工裁决改了结论后再封存一次。`last.json` 的 `relay` 写接力目录（`RELAY_DIR`），`LOG` 那行再加 `relay` 和 `by`（各角色由哪个工具执行，例如 `{"reviewer": "Codex", "refuter": "Claude Code"}`）。
- `NEXT=done`：目录里已经有最新的报告。告诉用户结论，问要不要重新完成。

### 独立性

角色优先按"启动独立角色"在全新上下文的子代理里执行，文档里记 `independence: normal`。没有子代理能力时由主会话自己执行：本会话是只为这个角色新开的（没有这次改动的编码对话，也没有自己执行过别的角色）时记 `normal`；否则记 `degraded`，报告里注明"独立性降级"。

## 启动独立角色

角色提示在 `{{SKILL_DIR}}/roles/`：`reviewer.md`、`security-reviewer.md`、`refuter.md`、`verifier.md`。

| 环境 | 启动方式 |
|---|---|
| Claude Code | Agent 工具，`subagent_type` 用 `gate-reviewer`、`gate-security-reviewer`、`gate-refuter`、`gate-verifier` |
| Codex | 用 `spawn_agent` 启动自定义 agent `gate-reviewer` 等（定义在 `~/.codex/agents/`），`wait_agent` 取结果后 `close_agent` |
| Kimi Code | Agent 工具，选自定义 agent `gate-reviewer` 等 |
| ZCode | 子代理工具，选自定义 agent `gate-reviewer` 等 |
| DeepSeek Harness | `subagent` 工具（全新上下文），把对应 `roles/*.md` 的全文放在任务说明开头；不要用 `subagent_fork` |
| 其他，或找不到上面的 agent | 用任何全新上下文的子代理，同样把 `roles/*.md` 的全文放进任务说明 |

- 不要用会继承当前对话的 fork 类子代理。
- 完全没有子代理能力时，自己按角色提示依次执行，并在报告里注明"独立性降级"（接力模式见"独立性"）。
- 子代理的最后一条消息就是它的完整结果；只拿到"已完成"之类的话时，要求它把完整结果发回来。
