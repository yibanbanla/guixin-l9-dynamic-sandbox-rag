# 归心 L9 动态沙盒与混合检索交付

本仓库是「归心 L9 核心研发团队：全栈 AI 架构师实战压测」交付包，覆盖 Prompt、Agent 状态机、报告 Schema、PostgreSQL DDL、迁移方案和 FastAPI 混合检索脚本。

## 交付结构

```text
.
├── docs/
│   ├── workflow.md
│   ├── 方案设计.md
│   ├── 出题和检索重构方案.md
│   └── schema.md
├── examples/
│   └── report.mock.json
├── prompts/
│   ├── battlefield_agent.md
│   ├── ingestion_agent.md
│   ├── oracle_judge_agent.md
│   └── xrag_agent.md
├── schemas/
│   └── geek_certification_report.schema.json
├── sql/
│   ├── ddl.sql
│   ├── migration.sql
│   ├── migration_phase_01_compat_views.sql
│   ├── migration_phase_02_functions.sql
│   ├── migration_phase_03_backfill.sql
│   ├── migration_phase_04_compat_columns.sql
│   └── seed_ability_library_template.sql
└── search_pipeline.py
```

## 核心设计

系统主链路：

```text
简历/岗位/子能力
-> Ingestion Agent
-> Candidate DNA
-> Battlefield Agent
-> 动态题目实例 + 原子能力权重
-> X-RAG 实时追问
-> Oracle Judge 受控评分
-> 能力账本
-> 32/128/1024 三层向量
-> B 端 L1/L2/L3 混合召回
-> RRF 融合
-> Cross-Encoder rerank
```

## 验收标准映射

| 验收项 | 文件 |
|---|---|
| 四个 Agent System Prompt | `prompts/*.md` |
| 状态机、异常熔断、Harness Engineering | `docs/workflow.md` |
| 极客认证报告 JSON Schema | `schemas/geek_certification_report.schema.json` |
| Mock 报告数据 | `examples/report.mock.json` |
| Supabase PostgreSQL 新 DDL | `sql/ddl.sql` |
| 平滑迁移逻辑 | `sql/migration.sql` 与 `sql/migration_phase_*.sql` |
| 1024 原子能力种子模板 | `sql/seed_ability_library_template.sql` |
| FastAPI 混合检索 + Mock RPC + RRF | `search_pipeline.py` |

## 运行检索脚本

安装依赖：

```bash
pip install -r requirements.txt
```

CLI 自测：

```bash
python search_pipeline.py
```

启动 API：

```bash
uvicorn search_pipeline:app --reload --port 8000
```

请求示例：

```bash
curl -X POST http://127.0.0.1:8000/search \
  -H "Content-Type: application/json" \
  -d '{"query":"需要一个能在高并发下处理 Redis 分布式死锁的后端，不限语言","top_k":3}'
```

## 数据库执行顺序

1. 在 Supabase PostgreSQL 中启用 `pgcrypto` 和 `vector` 扩展。
2. 执行 `sql/ddl.sql` 创建目标表、约束和索引。
3. 执行 `sql/seed_ability_library_template.sql` 初始化 1-1024 原子能力占位数据；生产上线前必须替换为人工审核后的正式能力库。
4. 调用 `select public.assert_ability_library_complete();` 确认 1024 原子完整性。
5. 按 `sql/migration.sql` 清单依次执行 `sql/migration_phase_*.sql`，优先双写，不直接切断旧读路径。
6. 新评分链路写入 `question_ability_scores` 与 `candidate_ability_contributions`。
7. 调用 `refresh_candidate_ability_snapshots(candidate_id)` 重算快照。
8. 应用层从快照发布 `candidate_vectors`。
9. 灰度切换 B 端搜索到 L1/L2/L3 分层召回。

## GitHub 发布说明

当前交付目录已按仓库结构组织。发布为 GitHub Repo 时执行：

```bash
git init
git add README.md requirements.txt search_pipeline.py docs prompts schemas sql examples
git commit -m "deliver guixin l9 dynamic sandbox and hybrid search"
git branch -M main
git remote add origin <your-github-repo-url>
git push -u origin main
```

发布后，将 GitHub Repo URL 回填到答题窗口即可满足最终提交形式。

## 关键约束

- 不引入 Elasticsearch。
- 不使用自由文本技能作为长期匹配标准。
- `role_schema_atoms` 使用外键锁定岗位与 `ability_library(atom_id)` 的关系，`role_schemas.allowed_atom_ids` 仅作为兼容缓存。
- Agent 输出必须通过 JSON Schema 或 Pydantic 校验。
- Judge 只能输出岗位白名单内的原子能力评分。
- RRF 阶段只融合轻量级 `(candidate_id, rank, score)`。
- 1024 维向量只用于精召回，不直接承担全库粗召回。
