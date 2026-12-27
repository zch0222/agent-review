---
name: gate-verifier
description: "/gate 专用校验员：全新上下文、只读 git，先审修复方案有没有打地鼠，再对照修复交接单逐条校验修复结果，并检查修复差异有没有引入新问题。只在 /gate 流程中由编排会话调用，不要用于其他任务。"
tools: Read, Grep, Glob, Bash
# installed-by: local-gate
---

